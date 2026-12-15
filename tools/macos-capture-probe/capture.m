// 采集端：分别用 ScreenCaptureKit 截图、ScreenCaptureKit 流、老 CoreGraphics API 各截一帧，
// 统计数据目标色像素。
//
// 三种引擎必须分开看，因为它们的实现路径不同：
//   sck       SCScreenshotManager，单帧截图接口，行为可能不 representative
//   stream    SCStream + SCStreamOutput，连续流，会议软件走的是这一条
//   legacy    CGWindowListCreateImage / CGDisplayCreateImage，老 API，SDK 已标 obsoleted
//
// 判定：victim 窗口铺满主屏纯洋红。某引擎截到的画面里洋红像素接近 0，说明它排除了该窗口。

#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreImage/CoreImage.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <IOSurface/IOSurface.h>
#import <dlfcn.h>

#pragma mark - 像素统计

static NSUInteger countPixelsNearColor(CGImageRef image, uint8_t targetR, uint8_t targetG,
                                       uint8_t targetB, int tolerance)
{
    size_t width = CGImageGetWidth(image);
    size_t height = CGImageGetHeight(image);
    if (width == 0 || height == 0) {
        return 0;
    }

    // 统一重绘成 RGBA8，避免直接按原图格式读像素时踩到 BGRA / 预乘 / 色彩空间的差异。
    uint8_t *buffer = calloc(width * height * 4, 1);
    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(
        buffer, width, height, 8, width * 4, colorSpace,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGContextDrawImage(context, CGRectMake(0, 0, width, height), image);

    NSUInteger matched = 0;
    for (size_t i = 0; i < width * height; i++) {
        uint8_t r = buffer[i * 4 + 0];
        uint8_t g = buffer[i * 4 + 1];
        uint8_t b = buffer[i * 4 + 2];
        if (abs((int)r - (int)targetR) <= tolerance &&
            abs((int)g - (int)targetG) <= tolerance &&
            abs((int)b - (int)targetB) <= tolerance) {
            matched++;
        }
    }

    CGContextRelease(context);
    CGColorSpaceRelease(colorSpace);
    free(buffer);
    return matched;
}

static void reportImage(const char *tag, CGImageRef image, uint8_t r, uint8_t g, uint8_t b,
                        int tolerance)
{
    size_t width = CGImageGetWidth(image);
    size_t height = CGImageGetHeight(image);
    NSUInteger matched = countPixelsNearColor(image, r, g, b, tolerance);
    double ratio = (double)matched / (double)(width * height);
    fprintf(stdout, "[%s] frame=%zux%zu matched=%lu ratio=%.4f verdict=%s\n", tag, width, height,
            (unsigned long)matched, ratio, ratio > 0.05 ? "VISIBLE" : "HIDDEN");
}

static void waitWithRunLoop(dispatch_semaphore_t semaphore, NSTimeInterval timeout)
{
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    while ([deadline timeIntervalSinceNow] > 0) {
        if (dispatch_semaphore_wait(semaphore, DISPATCH_TIME_NOW) == 0) {
            return;
        }
        // 阻塞在信号量上会让投递到主队列的回调永远等不到，run loop 转起来才能收到
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                 beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    }
}

static void saveImage(CGImageRef image, NSString *path)
{
    if (path == nil) {
        return;
    }
    // 之前用相对路径存图时目录不存在，writeToFile 静默失败，所以这里补建目录并回报结果
    NSString *directory = [path stringByDeletingLastPathComponent];
    if (directory.length > 0) {
        [[NSFileManager defaultManager] createDirectoryAtPath:directory
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:nil];
    }
    NSBitmapImageRep *bitmap = [[NSBitmapImageRep alloc] initWithCGImage:image];
    NSData *png = [bitmap representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    BOOL ok = [png writeToFile:path atomically:YES];
    fprintf(stdout, "[save] %s -> %s\n", [path UTF8String], ok ? "ok" : "FAILED");
}

#pragma mark - 窗口列表

// ScreenCaptureKit 视角：可共享窗口列表里有哪些窗口（只枚举非系统进程，避免刷屏）
static void listShareableWindows(NSString *ownerFilter)
{
    dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
    [SCShareableContent
        getShareableContentExcludingDesktopWindows:NO
                              onScreenWindowsOnly:NO
                                completionHandler:^(SCShareableContent *content, NSError *error) {
        if (error != nil) {
            fprintf(stdout, "[list-sck] failed: %s\n", [[error localizedDescription] UTF8String]);
            dispatch_semaphore_signal(semaphore);
            return;
        }
        fprintf(stdout, "[list-sck] displays=%lu windows=%lu\n",
                (unsigned long)[content.displays count], (unsigned long)[content.windows count]);
        for (SCWindow *window in content.windows) {
            NSString *appName = [[window owningApplication] applicationName] ?: @"";
            if (appName.length == 0) {
                continue;
            }
            if (ownerFilter != nil &&
                [appName rangeOfString:ownerFilter options:NSCaseInsensitiveSearch].location ==
                    NSNotFound) {
                continue;
            }
            fprintf(stdout, "[list-sck] wnd=%u onScreen=%d app=%s title='%s'\n",
                    (unsigned int)window.windowID, window.isOnScreen ? 1 : 0,
                    [appName UTF8String], [[window title] UTF8String] ?: "");
        }
        dispatch_semaphore_signal(semaphore);
    }];
    waitWithRunLoop(semaphore, 10);
}

// CoreGraphics 视角：连 sharingState 和几何一起看。bounds 是为了把截图按窗口区域裁出来对比。
static void listCGWindows(NSString *ownerFilter)
{
    CFArrayRef windows = CGWindowListCopyWindowInfo(kCGWindowListOptionAll, kCGNullWindowID);
    if (windows == NULL) {
        fprintf(stdout, "[list-cg] unavailable\n");
        return;
    }
    for (NSDictionary *info in (__bridge NSArray *)windows) {
        int layer = [info[(id)kCGWindowLayer] intValue];
        if (layer < 20) {
            continue;
        }
        NSString *ownerName = info[(id)kCGWindowOwnerName] ?: @"";
        if (ownerFilter != nil &&
            [ownerName rangeOfString:ownerFilter options:NSCaseInsensitiveSearch].location ==
                NSNotFound) {
            continue;
        }
        NSDictionary *bounds = info[(id)kCGWindowBounds];
        fprintf(stdout,
                "[list-cg] wnd=%d owner=%s pid=%d layer=%d alpha=%.2f onScreen=%d sharing=%d "
                "bounds=%.0f,%.0f,%.0f,%.0f name='%s'\n",
                [info[(id)kCGWindowNumber] intValue],
                [ownerName UTF8String],
                [info[(id)kCGWindowOwnerPID] intValue], layer,
                [info[(id)kCGWindowAlpha] floatValue],
                [info[(id)kCGWindowIsOnscreen] intValue],
                [info[(id)kCGWindowSharingState] intValue],
                [bounds[@"X"] doubleValue], [bounds[@"Y"] doubleValue],
                [bounds[@"Width"] doubleValue], [bounds[@"Height"] doubleValue],
                [info[(id)kCGWindowName] UTF8String] ?: "");
    }
    CFRelease(windows);
}

#pragma mark - 采集源选择

// 整屏采集用 display 过滤；窗口采集用 DesktopIndependentWindow，
// 对应会议软件"共享某个窗口"的模式。后者是 Electron 文档警告里提到的那条路径。
static SCContentFilter *makeFilter(SCShareableContent *content, BOOL windowSource,
                                   NSString *ownerName)
{
    if (!windowSource) {
        SCDisplay *display = [content.displays firstObject];
        if (display == nil) {
            return nil;
        }
        return [[SCContentFilter alloc] initWithDisplay:display excludingWindows:@[]];
    }

    for (SCWindow *window in content.windows) {
        NSString *appName = [[window owningApplication] applicationName] ?: @"";
        if (ownerName != nil && [appName rangeOfString:ownerName].location == NSNotFound) {
            continue;
        }
        if (@available(macOS 13.0, *)) {
            fprintf(stdout, "[filter] window source: wnd=%u app=%s size=%.0fx%.0f\n",
                    (unsigned int)window.windowID, [appName UTF8String], window.frame.size.width,
                    window.frame.size.height);
            return [[SCContentFilter alloc] initWithDesktopIndependentWindow:window];
        }
    }
    fprintf(stdout, "[filter] no window matched owner=%s\n", [ownerName UTF8String] ?: "-");
    return nil;
}

#pragma mark - ScreenCaptureKit 单帧截图

static int captureWithSCK(NSString *outputPath, uint8_t r, uint8_t g, uint8_t b,
                          int tolerance, BOOL windowSource, NSString *ownerName)
{
    __block int exitCode = 1;
    dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);

    [SCShareableContent
        getShareableContentExcludingDesktopWindows:NO
                              onScreenWindowsOnly:YES
                                completionHandler:^(SCShareableContent *content, NSError *error) {
        if (error != nil || [content.displays count] == 0) {
            fprintf(stdout, "[sck] no display available: %s\n",
                    error ? [[error localizedDescription] UTF8String] : "empty display list");
            dispatch_semaphore_signal(semaphore);
            return;
        }

        SCDisplay *display = [content.displays firstObject];
        SCContentFilter *filter = makeFilter(content, windowSource, ownerName);
        if (filter == nil) {
            dispatch_semaphore_signal(semaphore);
            return;
        }
        SCStreamConfiguration *configuration = [[SCStreamConfiguration alloc] init];
        configuration.width = windowSource ? (size_t)filter.contentRect.size.width : display.width;
        configuration.height = windowSource ? (size_t)filter.contentRect.size.height : display.height;
        configuration.showsCursor = NO;
        configuration.capturesAudio = NO;

        if (@available(macOS 14.0, *)) {
            [SCScreenshotManager captureImageWithFilter:filter
                                         configuration:configuration
                                     completionHandler:^(CGImageRef image, NSError *error) {
                if (error != nil || image == NULL) {
                    fprintf(stdout, "[sck] capture failed: %s\n",
                            error ? [[error localizedDescription] UTF8String] : "null image");
                    dispatch_semaphore_signal(semaphore);
                    return;
                }
                reportImage("sck", image, r, g, b, tolerance);
                saveImage(image, outputPath);
                exitCode = 0;
                dispatch_semaphore_signal(semaphore);
            }];
        } else {
            fprintf(stdout, "[sck] SCScreenshotManager requires macOS 14.0 or later\n");
            dispatch_semaphore_signal(semaphore);
        }
    }];

    waitWithRunLoop(semaphore, 20);
    return exitCode;
}

#pragma mark - ScreenCaptureKit 连续流

// 会议软件的屏幕共享走的是 SCStream，不是 SCScreenshotManager。
// 两者在 sharingType 上可能表现不同，所以必须单独验一条。
@interface StreamFrameGrabber : NSObject <SCStreamOutput, SCStreamDelegate>
@property (nonatomic, strong) dispatch_semaphore_t semaphore;
@property (nonatomic) CGImageRef capturedImage;
@property (nonatomic, strong) NSError *stopError;
@end

@implementation StreamFrameGrabber

- (instancetype)init
{
    self = [super init];
    if (self) {
        _semaphore = dispatch_semaphore_create(0);
    }
    return self;
}

- (void)stream:(SCStream *)stream
    didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
                   ofType:(SCStreamOutputType)type
{
    if (type != SCStreamOutputTypeScreen || self.capturedImage != NULL) {
        return;
    }
    CVPixelBufferRef pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (pixelBuffer == NULL) {
        return;
    }
    CIImage *ciImage = [CIImage imageWithCVPixelBuffer:pixelBuffer];
    CIContext *context = [CIContext contextWithOptions:nil];
    self.capturedImage = [context createCGImage:ciImage fromRect:ciImage.extent];
    if (self.capturedImage != NULL) {
        dispatch_semaphore_signal(self.semaphore);
    }
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error
{
    self.stopError = error;
    dispatch_semaphore_signal(self.semaphore);
}

@end

static int captureWithStream(NSString *outputPath, uint8_t r, uint8_t g, uint8_t b,
                            int tolerance, BOOL windowSource, NSString *ownerName)
{
    __block StreamFrameGrabber *grabber = nil;
    __block SCStream *stream = nil;
    __block BOOL failed = NO;
    __block NSString *failure = nil;

    // 所有 ScreenCaptureKit 调用都放主线程，主线程靠 run loop 空转等待。
    // 之前用 dispatch_semaphore_wait 阻塞主线程，SCStream 的启动回调和首帧回调
    // 都进不来，所以永远是 no frame。
    dispatch_async(dispatch_get_main_queue(), ^{
        [SCShareableContent
            getShareableContentExcludingDesktopWindows:NO
                                  onScreenWindowsOnly:YES
                                    completionHandler:^(SCShareableContent *content, NSError *error) {
            if (error != nil || [content.displays count] == 0) {
                failure = error ? [error localizedDescription] : @"empty display list";
                failed = YES;
                return;
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                SCDisplay *display = [content.displays firstObject];
                SCContentFilter *filter = makeFilter(content, windowSource, ownerName);
                if (filter == nil) {
                    failure = @"no matching window";
                    failed = YES;
                    return;
                }
                SCStreamConfiguration *configuration = [[SCStreamConfiguration alloc] init];
                configuration.width =
                    windowSource ? (size_t)filter.contentRect.size.width : display.width;
                configuration.height =
                    windowSource ? (size_t)filter.contentRect.size.height : display.height;
                configuration.minimumFrameInterval = CMTimeMake(1, 10);
                configuration.pixelFormat = kCVPixelFormatType_32BGRA;
                configuration.showsCursor = NO;

                grabber = [[StreamFrameGrabber alloc] init];
                dispatch_queue_t queue =
                    dispatch_queue_create("probe.stream", DISPATCH_QUEUE_SERIAL);
                stream = [[SCStream alloc] initWithFilter:filter
                                           configuration:configuration
                                                delegate:grabber];
                NSError *addError = nil;
                [stream addStreamOutput:grabber
                                   type:SCStreamOutputTypeScreen
                     sampleHandlerQueue:queue
                                  error:&addError];
                if (addError != nil) {
                    failure = [addError localizedDescription];
                    failed = YES;
                    return;
                }
                [stream startCaptureWithCompletionHandler:^(NSError *startError) {
                    if (startError != nil) {
                        failure = [startError localizedDescription];
                        failed = YES;
                    } else {
                        fprintf(stdout, "[stream] capture started\n");
                    }
                }];
            });
        }];
    });

    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:12];
    while (!failed && grabber.capturedImage == NULL && [deadline timeIntervalSinceNow] > 0) {
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                 beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    }

    int exitCode = 1;
    if (grabber.capturedImage != NULL) {
        reportImage("stream", grabber.capturedImage, r, g, b, tolerance);
        saveImage(grabber.capturedImage, outputPath);
        exitCode = 0;
    } else if (failed) {
        fprintf(stdout, "[stream] failed: %s\n", [failure UTF8String] ?: "unknown");
    } else if (grabber.stopError != nil) {
        fprintf(stdout, "[stream] stopped: %s\n",
                [[grabber.stopError localizedDescription] UTF8String]);
    } else {
        fprintf(stdout, "[stream] no frame within 12s\n");
    }

    [stream stopCaptureWithCompletionHandler:nil];
    // 让 stop 的清理有机会在退出前跑完
    [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                             beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.3]];
    return exitCode;
}

#pragma mark - CGDisplayStream 连续流

// 会议软件的整屏共享还有一条老路径：CGDisplayStream。
// 它在 macOS 15 SDK 里已被标为废弃，腾讯会议与 WeMeeting 内置的 Zoom SDK 仍在用，
// 因此必须单独验证它对 NSWindowSharingNone 的响应。
typedef void (^DisplayStreamFrameHandler)(int32_t status, uint64_t displayTime,
                                          IOSurfaceRef surface, void *updateRef);
typedef void *(*DisplayStreamCreateWithQueueFn)(CGDirectDisplayID display, size_t width,
                                                size_t height, int32_t pixelFormat,
                                                dispatch_queue_t queue,
                                                DisplayStreamFrameHandler handler);
typedef int (*DisplayStreamStartFn)(void *stream);
typedef int (*DisplayStreamStopFn)(void *stream);

static int captureWithCGDisplayStream(NSString *outputPath, uint8_t r, uint8_t g, uint8_t b,
                                      int tolerance)
{
    void *cg = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY);
    if (cg == NULL) {
        fprintf(stdout, "[cgstream] CoreGraphics dlopen failed: %s\n", dlerror());
        return 1;
    }

    DisplayStreamCreateWithQueueFn create =
        (DisplayStreamCreateWithQueueFn)dlsym(cg, "CGDisplayStreamCreateWithDispatchQueue");
    DisplayStreamStartFn start = (DisplayStreamStartFn)dlsym(cg, "CGDisplayStreamStart");
    DisplayStreamStopFn stop = (DisplayStreamStopFn)dlsym(cg, "CGDisplayStreamStop");
    fprintf(stdout, "[cgstream] create=%p start=%p stop=%p\n", (void *)create, (void *)start,
            (void *)stop);
    if (create == NULL || start == NULL) {
        fprintf(stdout, "[cgstream] symbols missing, this path is gone on this system\n");
        return 1;
    }

    CGDirectDisplayID display = CGMainDisplayID();
    size_t width = CGDisplayPixelsWide(display);
    size_t height = CGDisplayPixelsHigh(display);

    __block CGImageRef captured = NULL;
    dispatch_semaphore_t frameSemaphore = dispatch_semaphore_create(0);
    dispatch_queue_t queue = dispatch_queue_create("probe.cgstream", DISPATCH_QUEUE_SERIAL);

    void *stream = create(display, width, height, 'BGRA', queue,
                          ^(int32_t status, uint64_t displayTime, IOSurfaceRef surface,
                            void *updateRef) {
                              if (status != 0 || surface == NULL || captured != NULL) {
                                  return;
                              }
                              CIImage *ciImage = [CIImage imageWithIOSurface:surface];
                              if (ciImage == nil) {
                                  return;
                              }
                              CIContext *context = [CIContext contextWithOptions:nil];
                              captured = [context createCGImage:ciImage fromRect:ciImage.extent];
                              if (captured != NULL) {
                                  dispatch_semaphore_signal(frameSemaphore);
                              }
                          });

    if (stream == NULL) {
        fprintf(stdout, "[cgstream] CGDisplayStreamCreateWithDispatchQueue returned NULL\n");
        return 1;
    }

    int startResult = start(stream);
    fprintf(stdout, "[cgstream] start -> %d\n", startResult);

    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:8];
    while (captured == NULL && [deadline timeIntervalSinceNow] > 0) {
        if (dispatch_semaphore_wait(frameSemaphore, DISPATCH_TIME_NOW) == 0) {
            break;
        }
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                 beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    }

    int exitCode = 1;
    if (captured != NULL) {
        reportImage("cgstream", captured, r, g, b, tolerance);
        saveImage(captured, outputPath);
        exitCode = 0;
    } else {
        fprintf(stdout, "[cgstream] no frame within 8s\n");
    }

    if (stop != NULL) {
        stop(stream);
    }
    CFRelease((CFTypeRef)stream);
    return exitCode;
}

#pragma mark - 老 CoreGraphics 采集

// CGWindowListCreateImage 与 CGDisplayCreateImage 在 macOS 15 SDK 里被标成 obsoleted，
// 编译期直接报错，所以只能运行时 dlsym。能不能拿到符号本身就是一条结论。
typedef CGImageRef (*WindowListCreateImageFn)(CGRect, CGWindowListOption, CGWindowID,
                                              CGWindowImageOption);
typedef CGImageRef (*DisplayCreateImageFn)(CGDirectDisplayID);

static int captureWithLegacy(NSString *outputPath, uint8_t r, uint8_t g, uint8_t b, int tolerance)
{
    void *cg = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY);
    if (cg == NULL) {
        fprintf(stdout, "[legacy] CoreGraphics dlopen failed: %s\n", dlerror());
        return 1;
    }

    WindowListCreateImageFn windowImage =
        (WindowListCreateImageFn)dlsym(cg, "CGWindowListCreateImage");
    DisplayCreateImageFn displayImage = (DisplayCreateImageFn)dlsym(cg, "CGDisplayCreateImage");
    fprintf(stdout, "[legacy] CGWindowListCreateImage=%p CGDisplayCreateImage=%p\n",
            (void *)windowImage, (void *)displayImage);

    int exitCode = 0;
    if (windowImage != NULL) {
        CGImageRef image = windowImage(CGRectInfinite, kCGWindowListOptionOnScreenOnly,
                                       kCGNullWindowID, kCGWindowImageDefault);
        if (image != NULL) {
            reportImage("legacy-windowlist", image, r, g, b, tolerance);
            CGImageRelease(image);
        } else {
            fprintf(stdout, "[legacy-windowlist] null image\n");
            exitCode = 1;
        }
    } else {
        exitCode = 1;
    }

    if (displayImage != NULL) {
        CGImageRef image = displayImage(CGMainDisplayID());
        if (image != NULL) {
            reportImage("legacy-display", image, r, g, b, tolerance);
            saveImage(image, outputPath);
            CGImageRelease(image);
        } else {
            fprintf(stdout, "[legacy-display] null image (permission or unsupported)\n");
            exitCode = 1;
        }
    } else {
        exitCode = 1;
    }

    return exitCode;
}

#pragma mark - 老 CoreGraphics 按窗口列表采集

// CGWindowListCreateImageFromArray 与 CGWindowListCreateImage 在同一个 CoreGraphics 头文件里，
// 内部都走 WindowServer 的窗口合成路径，区别只是后者可由调用方传一份窗口 ID 数组。
// 华为 TUP 与 Huawei RTC 两个后端都用这个入口，所以单独验一条：
// 把当前屏幕上的所有窗口 ID 交给它，看 sharing=0 的窗口会不会被排除。
typedef CGImageRef (*WindowListCreateImageFromArrayFn)(CGRect, CFArrayRef, CGWindowImageOption);

static int captureWithLegacyArray(NSString *outputPath, uint8_t r, uint8_t g, uint8_t b,
                                  int tolerance)
{
    void *cg = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY);
    if (cg == NULL) {
        fprintf(stdout, "[legacy-array] CoreGraphics dlopen failed: %s\n", dlerror());
        return 1;
    }

    WindowListCreateImageFromArrayFn fromArray =
        (WindowListCreateImageFromArrayFn)dlsym(cg, "CGWindowListCreateImageFromArray");
    fprintf(stdout, "[legacy-array] CGWindowListCreateImageFromArray=%p\n", (void *)fromArray);
    if (fromArray == NULL) {
        fprintf(stdout, "[legacy-array] symbol missing\n");
        return 1;
    }

    CFArrayRef windowInfo = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly,
                                                       kCGNullWindowID);
    if (windowInfo == NULL) {
        fprintf(stdout, "[legacy-array] CGWindowListCopyWindowInfo failed\n");
        return 1;
    }
    // 这个 API 的 CFArray 直接存 CGWindowID 整数值，不是 NSNumber 对象指针。
    // 之前用 NSNumber 数组传进去，取到的元素是指针而不是窗口号，结果一直 null image。
    CFMutableArrayRef windowIDs = CFArrayCreateMutable(NULL, 0, NULL);
    for (NSDictionary *entry in (__bridge NSArray *)windowInfo) {
        int windowID = [entry[(id)kCGWindowNumber] intValue];
        if (windowID > 0) {
            CFArrayAppendValue(windowIDs, (const void *)(uintptr_t)windowID);
        }
    }
    CFRelease(windowInfo);
    fprintf(stdout, "[legacy-array] window count=%ld\n", (long)CFArrayGetCount(windowIDs));

    CGImageRef image = fromArray(CGRectInfinite, windowIDs, kCGWindowImageDefault);
    if (image == NULL) {
        fprintf(stdout, "[legacy-array] null image\n");
        return 1;
    }

    CFRelease(windowIDs);
    reportImage("legacy-array", image, r, g, b, tolerance);
    saveImage(image, outputPath);
    CGImageRelease(image);
    return 0;
}

#pragma mark - 参数

static uint8_t hexByte(NSString *hex, NSUInteger offset)
{
    unsigned int value = 0;
    if ([hex length] >= offset + 2) {
        [[NSScanner scannerWithString:[hex substringWithRange:NSMakeRange(offset, 2)]]
            scanHexInt:&value];
    }
    return (uint8_t)value;
}

int main(int argc, const char *argv[])
{
    @autoreleasepool {
        NSString *expect = @"FF00FF";
        NSString *engine = @"both";
        NSString *outputPath = nil;
        NSString *ownerFilter = nil;
        BOOL listOnly = NO;
        BOOL windowSource = NO;
        int tolerance = 40;

        for (int i = 1; i < argc; i++) {
            NSString *arg = [NSString stringWithUTF8String:argv[i]];
            if ([arg hasPrefix:@"--expect="]) {
                expect = [[arg substringFromIndex:9] uppercaseString];
            } else if ([arg hasPrefix:@"--engine="]) {
                engine = [arg substringFromIndex:9];
            } else if ([arg hasPrefix:@"--out="]) {
                outputPath = [arg substringFromIndex:6];
            } else if ([arg hasPrefix:@"--tolerance="]) {
                tolerance = [[arg substringFromIndex:12] intValue];
            } else if ([arg hasPrefix:@"--owner="]) {
                ownerFilter = [arg substringFromIndex:8];
            } else if ([arg hasPrefix:@"--source="]) {
                windowSource = [[arg substringFromIndex:9] isEqualToString:@"window"];
            } else if ([arg isEqualToString:@"--list"]) {
                listOnly = YES;
            }
        }

        if (listOnly) {
            listShareableWindows(ownerFilter);
            listCGWindows(ownerFilter);
            return 0;
        }
        uint8_t r = hexByte(expect, 0);
        uint8_t g = hexByte(expect, 2);
        uint8_t b = hexByte(expect, 4);
        int result = 0;

        if ([engine isEqualToString:@"sck"] || [engine isEqualToString:@"both"]) {
            result |= captureWithSCK(outputPath, r, g, b, tolerance, windowSource, ownerFilter);
        }
        if ([engine isEqualToString:@"stream"] || [engine isEqualToString:@"both"]) {
            result |= captureWithStream(outputPath, r, g, b, tolerance, windowSource,
                                        ownerFilter);
        }
        // 窗口级模式下只有 SCK 的两条引擎能指定采集源；
        // CGDisplayStream 与老 CoreGraphics 都是显示器级 API，跳过避免输出误导
        if (!windowSource && ([engine isEqualToString:@"cgstream"] ||
                              [engine isEqualToString:@"both"])) {
            result |= captureWithCGDisplayStream(outputPath, r, g, b, tolerance);
        }
        if (!windowSource && ([engine isEqualToString:@"legacy-array"] ||
                              [engine isEqualToString:@"both"])) {
            result |= captureWithLegacyArray(outputPath, r, g, b, tolerance);
        }
        if (!windowSource && ([engine isEqualToString:@"legacy"] ||
                              [engine isEqualToString:@"both"])) {
            result |= captureWithLegacy(outputPath, r, g, b, tolerance);
        }
        return result;
    }
}
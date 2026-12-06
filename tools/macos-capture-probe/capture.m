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

static void saveImage(CGImageRef image, NSString *path)
{
    if (path == nil) {
        return;
    }
    NSBitmapImageRep *bitmap = [[NSBitmapImageRep alloc] initWithCGImage:image];
    NSData *png = [bitmap representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    [png writeToFile:path atomically:YES];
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
    dispatch_semaphore_wait(semaphore, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC));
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

#pragma mark - ScreenCaptureKit 单帧截图

static int captureWithSCK(NSString *outputPath, uint8_t r, uint8_t g, uint8_t b, int tolerance)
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
        SCContentFilter *filter =
            [[SCContentFilter alloc] initWithDisplay:display excludingWindows:@[]];
        SCStreamConfiguration *configuration = [[SCStreamConfiguration alloc] init];
        configuration.width = display.width;
        configuration.height = display.height;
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

    dispatch_semaphore_wait(semaphore, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC));
    return exitCode;
}

#pragma mark - ScreenCaptureKit 连续流

// 会议软件的屏幕共享走的是 SCStream，不是 SCScreenshotManager。
// 两者在 sharingType 上可能表现不同，所以必须单独验一条。
@interface StreamFrameGrabber : NSObject <SCStreamOutput>
@property (nonatomic, strong) dispatch_semaphore_t semaphore;
@property (nonatomic) CGImageRef capturedImage;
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

@end

static int captureWithStream(NSString *outputPath, uint8_t r, uint8_t g, uint8_t b, int tolerance)
{
    __block int exitCode = 1;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);

    [SCShareableContent
        getShareableContentExcludingDesktopWindows:NO
                              onScreenWindowsOnly:YES
                                completionHandler:^(SCShareableContent *content, NSError *error) {
        if (error != nil || [content.displays count] == 0) {
            fprintf(stdout, "[stream] no display available: %s\n",
                    error ? [[error localizedDescription] UTF8String] : "empty display list");
            dispatch_semaphore_signal(done);
            return;
        }

        SCDisplay *display = [content.displays firstObject];
        SCContentFilter *filter =
            [[SCContentFilter alloc] initWithDisplay:display excludingWindows:@[]];
        SCStreamConfiguration *configuration = [[SCStreamConfiguration alloc] init];
        configuration.width = display.width;
        configuration.height = display.height;
        configuration.minimumFrameInterval = CMTimeMake(1, 5);
        configuration.pixelFormat = kCVPixelFormatType_32BGRA;
        configuration.showsCursor = NO;

        StreamFrameGrabber *grabber = [[StreamFrameGrabber alloc] init];
        dispatch_queue_t queue = dispatch_queue_create("probe.stream", DISPATCH_QUEUE_SERIAL);
        SCStream *stream = [[SCStream alloc] initWithFilter:filter
                                              configuration:configuration
                                                   delegate:nil];
        NSError *addError = nil;
        [stream addStreamOutput:grabber
                           type:SCStreamOutputTypeScreen
             sampleHandlerQueue:queue
                          error:&addError];
        if (addError != nil) {
            fprintf(stdout, "[stream] addStreamOutput failed: %s\n",
                    [[addError localizedDescription] UTF8String]);
            dispatch_semaphore_signal(done);
            return;
        }

        [stream startCaptureWithCompletionHandler:^(NSError *startError) {
            if (startError != nil) {
                fprintf(stdout, "[stream] startCapture failed: %s\n",
                        [[startError localizedDescription] UTF8String]);
                dispatch_semaphore_signal(done);
            }
        }];

        if (dispatch_semaphore_wait(grabber.semaphore,
                                    dispatch_time(DISPATCH_TIME_NOW, 6 * NSEC_PER_SEC)) == 0) {
            reportImage("stream", grabber.capturedImage, r, g, b, tolerance);
            saveImage(grabber.capturedImage, outputPath);
            exitCode = 0;
        } else {
            fprintf(stdout, "[stream] no frame within 6s (permission or unsupported)\n");
        }

        [stream stopCaptureWithCompletionHandler:nil];
        dispatch_semaphore_signal(done);
    }];

    dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC));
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
            result |= captureWithSCK(outputPath, r, g, b, tolerance);
        }
        if ([engine isEqualToString:@"stream"] || [engine isEqualToString:@"both"]) {
            result |= captureWithStream(outputPath, r, g, b, tolerance);
        }
        if ([engine isEqualToString:@"legacy"] || [engine isEqualToString:@"both"]) {
            result |= captureWithLegacy(outputPath, r, g, b, tolerance);
        }
        return result;
    }
}
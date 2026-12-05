// 采集端：分别用 ScreenCaptureKit 与老 CoreGraphics API 截同一帧，统计目标色像素。
//
// 判定逻辑：victim 窗口铺满主屏纯洋红。如果某种采集方式截到的画面里洋红像素接近 0，
// 说明该方式把窗口排除了；如果仍然是满屏级别，说明该方式能看到窗口内容。
//
// 这个对比就是整个验证的核心：同一个受保护窗口，在 SCK 和老 API 下可能得到完全相反的结论。
// 历史上有人只用 screencapture（老 API）验证，就断言"内容保护有效"，结果在 SCK 采集方那里失效。

#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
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
    fprintf(stdout, "[save] %s\n", [path UTF8String]);
}

#pragma mark - 窗口列表

// ScreenCaptureKit 视角：可共享窗口列表里有哪些窗口
static void listShareableWindows(void)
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
            fprintf(stdout, "[list-sck] wnd=%u onScreen=%d app=%s bundle=%s title='%s'\n",
                    (unsigned int)window.windowID, window.isOnScreen ? 1 : 0,
                    [[[window owningApplication] applicationName] UTF8String] ?: "-",
                    [[[window owningApplication] bundleIdentifier] UTF8String] ?: "-",
                    [[window title] UTF8String] ?: "");
        }
        dispatch_semaphore_signal(semaphore);
    }];
    dispatch_semaphore_wait(semaphore, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC));
}

// CoreGraphics 视角：连 sharingState 一起看，这是"窗口有没有声明自己不共享"的唯一公开来源
static void listCGWindows(void)
{
    CFArrayRef windows = CGWindowListCopyWindowInfo(kCGWindowListOptionAll, kCGNullWindowID);
    if (windows == NULL) {
        fprintf(stdout, "[list-cg] unavailable\n");
        return;
    }
    fprintf(stdout, "[list-cg] count=%ld\n", (long)CFArrayGetCount(windows));
    for (NSDictionary *info in (__bridge NSArray *)windows) {
        int layer = [info[(id)kCGWindowLayer] intValue];
        if (layer < 20) {
            continue;
        }
        fprintf(stdout,
                "[list-cg] wnd=%d owner=%s name='%s' layer=%d alpha=%.2f onScreen=%d sharing=%d\n",
                [info[(id)kCGWindowNumber] intValue],
                [info[(id)kCGWindowOwnerName] UTF8String] ?: "-",
                [info[(id)kCGWindowName] UTF8String] ?: "",
                layer, [info[(id)kCGWindowAlpha] floatValue],
                [info[(id)kCGWindowIsOnscreen] intValue],
                [info[(id)kCGWindowSharingState] intValue]);
    }
    CFRelease(windows);
}

#pragma mark - ScreenCaptureKit 采集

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
            } else if ([arg isEqualToString:@"--list"]) {
                listOnly = YES;
            }
        }

        listShareableWindows();
        listCGWindows();
        if (listOnly) {
            return 0;
        }

        uint8_t r = hexByte(expect, 0);
        uint8_t g = hexByte(expect, 2);
        uint8_t b = hexByte(expect, 4);
        int result = 0;

        if ([engine isEqualToString:@"sck"] || [engine isEqualToString:@"both"]) {
            result |= captureWithSCK(outputPath, r, g, b, tolerance);
        }
        if ([engine isEqualToString:@"legacy"] || [engine isEqualToString:@"both"]) {
            result |= captureWithLegacy(outputPath, r, g, b, tolerance);
        }
        return result;
    }
}

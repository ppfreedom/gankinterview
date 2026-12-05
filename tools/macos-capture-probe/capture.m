// SCK 采集端：截一帧主显示器，统计目标色像素，并列出可共享窗口。
//
// 判定逻辑很简单：victim 窗口铺满全屏纯洋红，如果截图里洋红像素仍然是满屏级别，
// 说明窗口进入了捕获帧；如果接近 0，说明它被排除在捕获之外。
//
// 用 SCScreenshotManager 而不是 SCStream：两者都走 SCContentFilter，
// 截图接口少一层帧回调，验证"是否被过滤"这个命题足够，出问题再换 SCStream 复核。

#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>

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

static void listWindows(void)
{
    dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
    [SCShareableContent getShareableContentExcludingDesktopWindows:NO
                                           onScreenWindowsOnly:NO
                                             completionHandler:^(SCShareableContent *content,
                                                                 NSError *error) {
        if (error != nil) {
            fprintf(stdout, "[list] getShareableContent failed: %s\n",
                    [[error localizedDescription] UTF8String]);
            dispatch_semaphore_signal(semaphore);
            return;
        }
        fprintf(stdout, "[list] displays=%lu windows=%lu\n",
                (unsigned long)[content.displays count], (unsigned long)[content.windows count]);
        for (SCWindow *window in content.windows) {
            fprintf(stdout, "[list] wnd=%u onScreen=%d app=%s bundle=%s title='%s'\n",
                    (unsigned int)window.windowID, window.isOnScreen ? 1 : 0,
                    [[[window owningApplication] applicationName] UTF8String] ?: "-",
                    [[[window owningApplication] bundleIdentifier] UTF8String] ?: "-",
                    [[window title] UTF8String] ?: "");
        }
        dispatch_semaphore_signal(semaphore);
    }];
    dispatch_semaphore_wait(semaphore, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC));
}

static int captureOnce(NSString *outputPath, uint8_t targetR, uint8_t targetG, uint8_t targetB,
                       int tolerance)
{
    __block int exitCode = 1;
    dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);

    [SCShareableContent getShareableContentExcludingDesktopWindows:NO
                                           onScreenWindowsOnly:YES
                                             completionHandler:^(SCShareableContent *content,
                                                                 NSError *error) {
        if (error != nil || [content.displays count] == 0) {
            fprintf(stdout, "[capture] no display available: %s\n",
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
                    fprintf(stdout, "[capture] capture failed: %s\n",
                            error ? [[error localizedDescription] UTF8String] : "null image");
                    dispatch_semaphore_signal(semaphore);
                    return;
                }

                size_t width = CGImageGetWidth(image);
                size_t height = CGImageGetHeight(image);
                NSUInteger matched = countPixelsNearColor(image, targetR, targetG, targetB,
                                                          tolerance);
                double ratio = (double)matched / (double)(width * height);

                fprintf(stdout, "[capture] frame=%zux%zu target=%02X%02X%02X tol=%d\n", width,
                        height, targetR, targetG, targetB, tolerance);
                fprintf(stdout, "[capture] matched=%lu ratio=%.4f\n", (unsigned long)matched,
                        ratio);
                // 阈值取 5%：窗口铺满全屏时正常会接近 100%，被排除时应当是 0。
                fprintf(stdout, "[capture] verdict=%s\n",
                        ratio > 0.05 ? "VISIBLE" : "HIDDEN");

                if (outputPath != nil) {
                    NSBitmapImageRep *bitmap = [[NSBitmapImageRep alloc] initWithCGImage:image];
                    NSData *png = [bitmap representationUsingType:NSBitmapImageFileTypePNG
                                                       properties:@{}];
                    [png writeToFile:outputPath atomically:YES];
                    fprintf(stdout, "[capture] saved %s\n", [outputPath UTF8String]);
                }

                exitCode = 0;
                dispatch_semaphore_signal(semaphore);
            }];
        } else {
            fprintf(stdout, "[capture] SCScreenshotManager requires macOS 14.0 or later\n");
            dispatch_semaphore_signal(semaphore);
        }
    }];

    dispatch_semaphore_wait(semaphore, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC));
    return exitCode;
}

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
        NSString *outputPath = nil;
        BOOL listOnly = NO;
        int tolerance = 40;

        for (int i = 1; i < argc; i++) {
            NSString *arg = [NSString stringWithUTF8String:argv[i]];
            if ([arg hasPrefix:@"--expect="]) {
                expect = [[arg substringFromIndex:9] uppercaseString];
            } else if ([arg hasPrefix:@"--out="]) {
                outputPath = [arg substringFromIndex:6];
            } else if ([arg hasPrefix:@"--tolerance="]) {
                tolerance = [[arg substringFromIndex:12] intValue];
            } else if ([arg isEqualToString:@"--list"]) {
                listOnly = YES;
            }
        }

        if (listOnly) {
            listWindows();
            return 0;
        }

        listWindows();
        return captureOnce(outputPath, hexByte(expect, 0), hexByte(expect, 2), hexByte(expect, 4),
                           tolerance);
    }
}

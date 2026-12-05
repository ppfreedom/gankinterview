// 被保护窗口的最小复现。
//
// 目的只有一个：在一个可控窗口上切换四种保护方式，让 capture 去截屏判定。
// 窗口铺满主屏并保持在最上层，保证截屏时不会被别的窗口盖住而误判成"隐身成功"。
//
// 私有 API 的签名在不同 macOS 版本上有过变化，因此全部走 dlsym + 宽松函数指针，
// 拿不到符号或调用失败都只打印结果、不中断，避免把"机制不存在"误报成"程序崩溃"。

#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#import <dlfcn.h>

static NSString *const kModeNone = @"none";
static NSString *const kModeSharing = @"sharing";
static NSString *const kModeExclude = @"exclude";
static NSString *const kModeBoth = @"both";
static NSString *const kModeOffscreen = @"offscreen";

typedef int (*MainConnectionIDFn)(void);
typedef int (*NewRegionWithRectFn)(const CGRect *rect, void **outRegion);
typedef int (*SetWindowCaptureExcludeShapeFn)(int connectionID, uint32_t windowID, void *region);

// 2026-12-05 在 macOS 15.8.2 与 26.7.2 上实测：CGSRegionCreateWithRect 系列已不存在，
// CGSNewRegionWithRect 仍在。名字换成新命名会让整个调用链在第一步就空指针，
// 所以这里只依赖实测存在的旧命名。

// 候选符号名：不同系统版本上历史实现位置不同，逐个尝试。
static const char *kSetExcludeShapeSymbols[] = {
    "CGSSetWindowCaptureExcludeShape",
    "SLSSetWindowCaptureExcludeShape",
    NULL,
};

@interface MagentaView : NSView
@end

@implementation MagentaView

- (void)drawRect:(NSRect)dirtyRect
{
    [[NSColor magentaColor] setFill];
    NSRectFill(dirtyRect);

    NSDictionary *attributes = @{
        NSFontAttributeName : [NSFont boldSystemFontOfSize:72],
        NSForegroundColorAttributeName : [NSColor whiteColor],
    };
    NSString *label = @"PROTECTED WINDOW";
    NSSize size = [label sizeWithAttributes:attributes];
    [label drawAtPoint:NSMakePoint((NSWidth(self.bounds) - size.width) / 2,
                                   (NSHeight(self.bounds) - size.height) / 2)
        withAttributes:attributes];
}

@end

static void *openSkyLight(void)
{
    const char *paths[] = {
        "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
        "/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/SkyLight",
        NULL,
    };
    for (int i = 0; paths[i] != NULL; i++) {
        void *handle = dlopen(paths[i], RTLD_LAZY);
        if (handle != NULL) {
            fprintf(stdout, "[victim] SkyLight loaded from %s\n", paths[i]);
            return handle;
        }
    }
    fprintf(stdout, "[victim] SkyLight dlopen failed: %s\n", dlerror());
    return NULL;
}

/// 给窗口设置捕获排除区域。返回 0 表示至少一个候选符号调用成功。
static int applyCaptureExclusion(CGWindowID windowID)
{
    void *handle = openSkyLight();
    if (handle == NULL) {
        return -1;
    }

    MainConnectionIDFn mainConnectionID = (MainConnectionIDFn)dlsym(handle, "CGSMainConnectionID");
    NewRegionWithRectFn newRegion = (NewRegionWithRectFn)dlsym(handle, "CGSNewRegionWithRect");
    if (mainConnectionID == NULL || newRegion == NULL) {
        fprintf(stdout, "[victim] CGSMainConnectionID or CGSNewRegionWithRect not found\n");
        return -2;
    }

    CGRect screenBounds = [[NSScreen mainScreen] frame];
    void *region = NULL;
    int regionResult = newRegion(&screenBounds, &region);
    fprintf(stdout, "[victim] CGSNewRegionWithRect -> %d region=%p\n", regionResult, region);
    if (region == NULL) {
        return -3;
    }

    int connectionID = mainConnectionID();
    int applied = -4;
    for (int i = 0; kSetExcludeShapeSymbols[i] != NULL; i++) {
        SetWindowCaptureExcludeShapeFn setShape =
            (SetWindowCaptureExcludeShapeFn)dlsym(handle, kSetExcludeShapeSymbols[i]);
        if (setShape == NULL) {
            fprintf(stdout, "[victim] %s not found\n", kSetExcludeShapeSymbols[i]);
            continue;
        }
        int result = setShape(connectionID, (uint32_t)windowID, region);
        fprintf(stdout, "[victim] %s(conn=%d, wnd=%u) -> %d\n",
                kSetExcludeShapeSymbols[i], connectionID, (uint32_t)windowID, result);
        applied = result;
        if (result == 0) {
            break;
        }
    }
    return applied;
}

static NSString *modeFromArguments(int argc, const char *argv[], BOOL *transparent)
{
    NSString *mode = kModeNone;
    for (int i = 1; i < argc; i++) {
        NSString *arg = [NSString stringWithUTF8String:argv[i]];
        if ([arg hasPrefix:@"--mode="]) {
            mode = [arg substringFromIndex:7];
        } else if ([arg isEqualToString:@"--transparent"]) {
            *transparent = YES;
        }
    }
    return mode;
}

int main(int argc, const char *argv[])
{
    @autoreleasepool {
        BOOL transparent = NO;
        NSString *mode = modeFromArguments(argc, argv, &transparent);

        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];

        NSRect frame = [[NSScreen mainScreen] frame];
        NSWindow *window = [[NSWindow alloc]
            initWithContentRect:frame
                      styleMask:NSWindowStyleMaskBorderless
                        backing:NSBackingStoreBuffered
                          defer:NO];
        [window setContentView:[[MagentaView alloc] initWithFrame:frame]];
        [window setOpaque:!transparent];
        [window setBackgroundColor:transparent ? [NSColor clearColor] : [NSColor magentaColor]];
        if (transparent) {
            [window setAlphaValue:0.85];
        }
        [window setLevel:NSScreenSaverWindowLevel];
        [window setCollectionBehavior:NSWindowCollectionBehaviorCanJoinAllSpaces |
                                      NSWindowCollectionBehaviorFullScreenAuxiliary |
                                      NSWindowCollectionBehaviorStationary];
        [window makeKeyAndOrderFront:nil];
        [NSApp activateIgnoringOtherApps:YES];

        CGWindowID windowID = (CGWindowID)[window windowNumber];

        if ([mode isEqualToString:kModeSharing] || [mode isEqualToString:kModeBoth]) {
            // NSWindowSharingNone 就是 Electron setContentProtection(true) 的底层实现。
            [window setSharingType:NSWindowSharingNone];
            fprintf(stdout, "[victim] setSharingType:NSWindowSharingNone applied\n");
        }

        if ([mode isEqualToString:kModeExclude] || [mode isEqualToString:kModeBoth]) {
            applyCaptureExclusion(windowID);
        }

        if ([mode isEqualToString:kModeOffscreen]) {
            // 移到所有显示器右侧，窗口仍然存在但不在任何 display 的可见区域内。
            CGFloat maxRight = 0;
            for (NSScreen *screen in [NSScreen screens]) {
                maxRight = MAX(maxRight, NSMaxX([screen frame]));
            }
            [window setFrameOrigin:NSMakePoint(maxRight + 2000, frame.origin.y)];
            fprintf(stdout, "[victim] moved offscreen to x=%.0f\n", maxRight + 2000);
        }

        fprintf(stdout, "[victim] mode=%s transparent=%s windowID=%u\n",
                [mode UTF8String], transparent ? "yes" : "no", (uint32_t)windowID);
        fprintf(stdout, "[victim] ready, press Ctrl-C to quit\n");
        fflush(stdout);

        [NSApp run];
    }
    return 0;
}

# macOS 窗口捕获过滤验证工具

回答两个问题：

1. **同一个窗口，`setContentProtection(true)` 之后，老 CoreGraphics API 和 ScreenCaptureKit 分别看到什么？**
2. **窗口的 `sharingState=0` 是否只是一条命令就能枚举出来的标记？**

这两个问题决定了"内容保护"到底还算不算隐身手段。

## 一键运行

```bash
xattr -dr com.apple.quarantine .
chmod +x victim capture run-matrix.sh
./run-matrix.sh
```

脚本会依次跑 7 个窗口状态，每种状态同时用 SCK 和老 API 截一次，输出形如：

```
[sck]                frame=2560x1440 matched=3686400 ratio=1.0000 verdict=VISIBLE
[legacy-windowlist]  frame=2560x1440 matched=0       ratio=0.0000 verdict=HIDDEN
```

同一次运行里两种采集方式结论相反，就证明了老 API 的有效性不能推广到 SCK。

## 前置：授权屏幕录制

第一次运行会弹"想要录制屏幕"，点允许。没弹窗或者直接报错的话：

系统设置 → 隐私与安全性 → 屏幕录制 → 勾选终端（Terminal / iTerm）→ **完全退出终端再重开**（关窗口不算退出）。

授权对已经在运行的终端不生效，这一步最容易踩坑。

## 七个用例

| 用例 | 窗口状态 |
|---|---|
| `none` | 无保护，基线，必须 VISIBLE |
| `sharing` | `setContentProtection(true)`，等价 `NSWindowSharingNone` |
| `exclude` | 私有 API `CGSSetWindowCaptureExcludeShape` + `CGSNewRegionWithRect` |
| `both` | 两者叠加 |
| `offscreen` | 窗口移到所有显示器右侧 |
| `transparent-none` | 透明窗口，无保护 |
| `transparent-exclude` | 透明窗口 + 私有 API |

## 输出里要看的东西

**每个用例的 verdict 行。** `sck` 开头的是 ScreenCaptureKit 的结果，`legacy-*` 开头的是老 API 的结果。

**`[list-cg]` 段的 sharing 字段。** 这是 `kCGWindowSharingState`，`0` 表示窗口声明自己不共享。任何进程都能用 `CGWindowListCopyWindowInfo` 读到它，不需要任何权限。如果 `sharing` 模式下这一行是 `sharing=0`，而 `none` 模式下是 `sharing=1`，就说明这个保护手段同时留下了可枚举的标记。

**`[list-sck]` 段里 victim 的窗口还在不在。** SCK 的可共享窗口列表和"能不能被截到"是两件事，分开记。

**截图。** 存在 `shots/`，可以人眼确认窗口区域是黑块、桌面透出、还是原样。

## 对照实验：真实会议软件

跑完脚本后，用会议软件（华为云会议 / QuickTime / 腾讯会议）共享一次整屏，看 victim 窗口在不在对方画面里。这一步比 `capture` 更接近真实采集方，但需要另一台设备看画面。

## 二进制说明

- universal（arm64 + x86_64），ad-hoc 签名
- `victim` 使用私有符号 `CGSSetWindowCaptureExcludeShape` 与 `CGSNewRegionWithRect`
- 老 API 通过 `dlsym` 调用，因为 macOS 15 SDK 已把它们标记为 `obsoleted`，无法直接编译
- 符号可用性只在 macOS 15.8.2 与 26.7.2 上确认过

## 验证自家产品

同一套工具可以直接用来检查 gankinterview 自己的窗口。

产品启动后，先看窗口状态：

```bash
# 打包版进程名是 GankInterview，npm run dev 下是 Electron
./capture --list --owner=GankInterview
./capture --list --owner=Electron
```

每个窗口会打印一行：

```
[list-cg] wnd=34 owner=GankInterview pid=1234 layer=1001 alpha=1.00 onScreen=1 sharing=0 bounds=0,25,1470,900 name=''
```

关注三列：`sharing`（0 表示该窗口声明自己不共享）、`bounds`（裁图用）、`layer`。

再截一帧：

```bash
./capture --engine=both --out=shots/product.png
```

打开 PNG，按 `bounds` 把窗口区域裁出来，对比三种引擎的结果。

注意产品主窗是透明的，SCK 截出来可能只有很淡的界面元素，肉眼判断不一定准。这种情况下以 `sharing` 和 `[list-sck]` 是否列出该窗口为准，截图只作为辅助。

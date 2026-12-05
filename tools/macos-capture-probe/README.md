# macOS 窗口捕获过滤验证工具

两个小程序，用来验证一个窗口能否在屏幕共享时被排除出捕获帧。

- `victim`：铺满主屏的纯洋红窗口，`--mode` 选择保护方式
- `capture`：截一帧主屏，统计洋红像素占比，输出判定

判定不需要人看：输出 `verdict=VISIBLE` 表示窗口出现在捕获帧里，`verdict=HIDDEN` 表示被过滤掉了。

## 操作步骤

### 1. 下载与解压

从 Actions 页面对应 run 的 Artifacts 下载 `capture-probe.zip`，解压到一个空目录。

浏览器下载会带上隔离属性，先去掉，否则系统会拦：

```bash
cd <解压出来的目录>
xattr -dr com.apple.quarantine .
chmod +x victim capture
```

### 2. 授权屏幕录制

先跑一次基线，触发授权弹窗：

```bash
./victim --mode=none &
sleep 3
./capture --expect=FF00FF
```

第一次运行会弹"想要录制屏幕"。点允许。

如果没弹窗或直接报错，去 **系统设置 → 隐私与安全性 → 屏幕录制**，把终端（Terminal 或 iTerm）
勾上，然后**完全退出终端再重开**（不是关窗口，是退出 App）。权限对运行中的终端不生效。

重跑上面的命令，应该输出：

```
[capture] matched=<大数字> ratio=0.9xxx
[capture] verdict=VISIBLE
```

基线必须是 VISIBLE，否则说明 capture 没截到屏，后面所有结果都不作数。

### 3. 跑实验矩阵

每换一个模式，先把上一个 victim 结束掉（Ctrl-C 或 `kill %1`）。

| # | 命令 | 预期 |
|---|---|---|
| 1 | `./victim --mode=none` | VISIBLE（基线） |
| 2 | `./victim --mode=sharing` | 15.4 以下 HIDDEN，15.4 以上 VISIBLE |
| 3 | `./victim --mode=exclude` | 待测，核心命题 |
| 4 | `./victim --mode=both` | 待测，验证叠加是否互相干扰 |
| 5 | `./victim --mode=offscreen` | HIDDEN |
| 6 | `./victim --mode=none --transparent` | VISIBLE |
| 7 | `./victim --mode=exclude --transparent` | 待测，验证透明窗口渲染回归 |

每次跑完截图会留在 `/tmp/exclude.png` 之类的位置，方便事后核对。

### 4. 记录

把每一项的 `matched`、`ratio`、`verdict` 记下来，连同 `sw_vers` 的输出一起发回来。

还要注意 capture 打印的窗口列表，确认两件事：

1. `--mode=exclude` 时，victim 的 windowID 是否仍出现在列表里
2. `--mode=offscreen` 时，窗口是否还在列表里，`isOnScreen` 是 0 还是 1

## 可选：用真实会议软件复核

跑完第 3、4 项后，再用会议软件共享一次整屏，用眼睛看窗口在不在对方画面里。
这一步比 capture 更接近真实采集方，但需要两台设备或一台设备加一个观看端。

## 说明

- 二进制是 universal（arm64 + x86_64），ad-hoc 签名，不含加固运行时
- `victim` 使用两个私有符号：`CGSSetWindowCaptureExcludeShape` 和 `CGSNewRegionWithRect`
- 私有符号在 macOS 15.8.2 与 26.7.2 上已确认存在，其它版本未验证

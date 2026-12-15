#!/bin/bash
# 窗口级共享可见性检查。
#
# 与 run-matrix.sh 的区别：这里把 victim 窗口直接当作采集源，
# 对应会议软件里"共享某个窗口"的模式，走 SCContentFilter 的窗口过滤器。
# 只有 SCK 的两条引擎支持指定采集源，CGDisplayStream 与老 CoreGraphics 会跳过。
#
# 前置：终端已授权屏幕录制。
# 用法：./run-window-matrix.sh

set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
cd "$HERE" || exit 1

mkdir -p shots/window
rm -f shots/window/*.png

run_case() {
  local label="$1"
  shift
  echo "=============================================================="
  echo "case: $label   args: $*"
  echo "=============================================================="

  ./victim "$@" >"shots/window/victim_${label}.log" 2>&1 &
  local pid=$!
  sleep 2

  ./capture --source=window --owner=victim --engine=both --expect=FF00FF \
    --out="shots/window/${label}.png" 2>&1 \
    | tee "shots/window/capture_${label}.log" \
    | grep -E '^\[(sck|stream|filter)\]'

  echo "--- victim 侧自报 ---"
  grep -E 'mode=|sharing|exclude|region|SkyLight|offscreen' \
    "shots/window/victim_${label}.log" | head -6

  kill "$pid" 2>/dev/null
  wait "$pid" 2>/dev/null
  sleep 1
}

run_case none
run_case sharing --mode=sharing
run_case exclude --mode=exclude
run_case both --mode=both
run_case offscreen --mode=offscreen

echo "=============================================================="
echo "汇总"
echo "=============================================================="
for f in shots/window/capture_*.log; do
  [ -f "$f" ] || continue
  name=$(basename "$f" .log | sed 's/^capture_//')
  line=$(grep -E 'verdict=' "$f" | sed -E 's/frame=[0-9]+x[0-9]+ //' | tr '\n' ' ')
  printf '%-16s %s\n' "$name" "$line"
done

echo
echo "截图与日志保存在 ./shots/window/"
echo "重点：sharing 用例的 verdict 是 HIDDEN 还是 VISIBLE。"

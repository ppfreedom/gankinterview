#!/bin/bash
# 一次跑完所有模式，同时用三种采集引擎截同一帧，输出可直接对比的判定行。
#
# 前置：已从终端授权屏幕录制（系统设置 → 隐私与安全性 → 屏幕录制 → 勾选终端 → 退出终端重开）。
# 用法：./run-matrix.sh
# 结果：每个模式一张表，截图存到 ./shots/。

set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
cd "$HERE" || exit 1

mkdir -p shots
rm -f shots/*.png

run_case() {
  local label="$1"
  shift
  echo "=============================================================="
  echo "case: $label   args: $*"
  echo "=============================================================="

  ./victim "$@" >"shots/victim_${label}.log" 2>&1 &
  local pid=$!
  sleep 2

  ./capture --engine=both --expect=FF00FF --out="shots/${label}.png" 2>&1 \
    | tee "shots/capture_${label}.log" \
    | grep -E '^\[(sck|stream|cgstream|legacy-array|legacy-windowlist|legacy-display|list-cg|list-sck)\]'

  echo "--- victim 侧自报 ---"
  grep -E 'mode=|sharing|exclude|region|offscreen|SkyLight' "shots/victim_${label}.log" | head -8

  kill "$pid" 2>/dev/null
  wait "$pid" 2>/dev/null
  sleep 1
}

run_case none
run_case sharing --mode=sharing
run_case exclude --mode=exclude
run_case both --mode=both
run_case offscreen --mode=offscreen
run_case transparent-none --transparent
run_case transparent-exclude --mode=exclude --transparent

echo "=============================================================="
echo "汇总"
echo "=============================================================="
for f in shots/capture_*.log; do
  [ -f "$f" ] || continue
  name=$(basename "$f" .log | sed 's/^capture_//')
  line=$(grep -E 'verdict=' "$f" | sed -E 's/frame=[0-9]+x[0-9]+ //' | tr '\n' ' ')
  printf '%-22s %s\n' "$name" "$line"
done

echo
echo "截图与日志保存在 ./shots/"
echo "把上面这段汇总、shots/victim_exclude.log、以及 sw_vers 输出一起发回来。"
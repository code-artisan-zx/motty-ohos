#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# motty-ohos · 把 Go 中继（cmd/motty-relay）编成 OHOS native child process
#              用的 c-shared .so。
#
#   sh tools/build-relay-cshared.sh
#
# 产物：hap/entry/libs/arm64-v8a/libmotty_relay.so
#       （由 OH_Ability_StartNativeChildProcess("libmotty_relay.so:Main") 启动）
#
# 关键点（全部来自同类项目已验证的参数）：
#  - Go 官方没有 GOOS=ohos → 用 GOOS=linux GOARCH=arm64 + OHOS clang + sysroot。
#  - 必须带 `ohos_ncp` build tag（入口 Main + cgo 导出）。
#  - 必须带 Go 运行时补丁 overlay（见 tools/go_ohos_overlay.py）：musl 上 dlopen
#    的 Go 库会撞 initial-exec TLS 与 argc/argv 两堵墙，不打补丁连 dlopen 都过不去。
#  - NCP 入口文件（ohos_ncp.go / ohos_ncp_shim.c）由 overlay 虚拟注入 work/cmd/motty-relay，
#    不在上游源码树里留副本。
#
# 前置：已 `sh tools/sync-upstream.sh <tag>`（work/ 存在），且补丁 0001 已实现
#       runRelay(args []string)。未实现时编译会报 runRelay undefined —— 这是预期的「待实现」。
# ---------------------------------------------------------------------------
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$ROOT/work/cmd/motty-relay"

NDK="${OHOS_NDK_HOME:-${DEVECO_SDK_HOME:+$DEVECO_SDK_HOME/default/openharmony/native}}"
: "${NDK:?请设置 OHOS_NDK_HOME 或 DEVECO_SDK_HOME}"
CC="$NDK/llvm/bin/aarch64-unknown-linux-ohos-clang"
SYSROOT="$NDK/sysroot"
OUT="$ROOT/hap/entry/libs/arm64-v8a/libmotty_relay.so"

[ -x "$CC" ] || { echo "找不到可执行的 OHOS clang: $CC" >&2; exit 1; }
[ -d "$SRC" ] || { echo "找不到源码目录: $SRC（先跑 tools/sync-upstream.sh）" >&2; exit 1; }
if ! grep -q "func runRelay(" "$SRC/main.go" 2>/dev/null; then
  echo "错误: $SRC/main.go 还没有 runRelay([]string) —— 补丁 0001-relay-ncp-entry 尚未落地。" >&2
  echo "      先按 patches/REGISTRY.md 的 0001 改好并 gen-patch.sh 回写。" >&2
  exit 1
fi

export GOOS=linux
export GOARCH=arm64
export CGO_ENABLED=1
export CC
export CGO_CFLAGS="--sysroot=$SYSROOT -I$SYSROOT/usr/include"
export CGO_LDFLAGS="--sysroot=$SYSROOT -L$SYSROOT/usr/lib/aarch64-linux-ohos"
export GOFLAGS="${GOFLAGS:-} -mod=mod"
export TMPDIR="${MOTTY_GO_TMPDIR:-${TMPDIR:-/tmp}}"
mkdir -p "$TMPDIR"

OVERLAY_DIR="${MOTTY_GO_OVERLAY_DIR:-$ROOT/.tmp/go-ohos-overlay}/relay"
python3 "$ROOT/tools/go_ohos_overlay.py" \
  --out "$OVERLAY_DIR" \
  --inject-driver "$SRC" >/dev/null
OVERLAY="$OVERLAY_DIR/overlay.json"
[ -f "$OVERLAY" ] || { echo "overlay 生成失败: $OVERLAY" >&2; exit 1; }

mkdir -p "$(dirname "$OUT")"
(
  cd "$ROOT/work"
  go build -tags ohos_ncp -buildmode=c-shared \
    -overlay "$OVERLAY" \
    -ldflags "-s -w" \
    -o "$OUT" \
    ./cmd/motty-relay
)

echo
echo "=== 产物 ==="
ls -l "$OUT"
echo
echo "=== 关键符号（应可见 Main 与 mottyRelayMain）==="
"$NDK/llvm/bin/llvm-nm" -D "$OUT" 2>/dev/null | grep -E ' (Main|mottyRelayMain)$' || true

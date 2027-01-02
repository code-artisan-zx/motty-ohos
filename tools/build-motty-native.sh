#!/bin/sh
# ---------------------------------------------------------------------------
# motty 原生 Viva 版（不经 ArkWeb）：Go c-shared (work/cmd/motty) + HAP
#
#   sh tools/build-motty-native.sh [go|hap|all]
#
# 产物：
#   native/entry/libs/arm64-v8a/libvivaohos.so
#   native/entry/build/default/outputs/default/entry-default-signed.hap
#
# 前置：
#   - work/（上游 motty + 补丁）与 viva/（带 OHOS 后端的 Viva）
#   - . ./env-ohos.sh 或已设置 OHOS_NDK_HOME / DEVECO_SDK_HOME
#   - native/build-profile.json5 有签名配置（devecocli signature generate）
# ---------------------------------------------------------------------------
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
STEP=${1:-all}
OUT="$ROOT/native/entry/libs/arm64-v8a/libvivaohos.so"

if [ -z "${OHOS_NDK_HOME:-}" ]; then
  if [ -n "${DEVECO_SDK_HOME:-}" ]; then
    OHOS_NDK_HOME="$DEVECO_SDK_HOME/default/openharmony/native"
  else
    for cand in "$HOME"/usr/local/commandline-tools/*/sdk/default/openharmony/native; do
      [ -x "$cand/llvm/bin/aarch64-unknown-linux-ohos-clang" ] && OHOS_NDK_HOME="$cand" && break
    done
  fi
fi
: "${OHOS_NDK_HOME:?找不到 OHOS NDK，请设置 OHOS_NDK_HOME 或 DEVECO_SDK_HOME}"
CC="$OHOS_NDK_HOME/llvm/bin/aarch64-unknown-linux-ohos-clang"
SYS="$OHOS_NDK_HOME/sysroot"

build_go() {
  echo "=== 构建 motty 原生 Viva（c-shared）==="
  export PATH="$HOME/.harmonybrew/bin:$PATH"
  export GOOS=linux GOARCH=arm64 CGO_ENABLED=1 CC
  export CGO_CFLAGS="--sysroot=$SYS -I$SYS/usr/include -O2"
  export CGO_LDFLAGS="--sysroot=$SYS -L$SYS/usr/lib/aarch64-linux-ohos -lnative_drawing -lpasteboard -ludmf -lvulkan"
  export GOFLAGS="${GOFLAGS:-} -mod=mod"
  mkdir -p "$ROOT/.tmp/go-ohos-overlay"
  python3 "$ROOT/tools/go_ohos_overlay.py" --out "$ROOT/.tmp/go-ohos-overlay" \
    --inject-native "$ROOT/work/cmd/motty" >/dev/null
  mkdir -p "$(dirname "$OUT")"
  (cd "$ROOT/work" && go build -buildmode=c-shared -tags ohos \
    -overlay "$ROOT/.tmp/go-ohos-overlay/overlay.json" \
    -ldflags "-s -w" -o "$OUT" ./cmd/motty)
  ls -l "$OUT"
}

build_hap() {
  echo "=== 构建原生 motty HAP ==="
  [ -f "$ROOT/native/build-profile.json5" ] || {
    echo "缺少 native/build-profile.json5（先复制 example 并 devecocli signature generate）" >&2; exit 1; }
  CLT="${MOTTY_CLT:-$HOME/usr/local/commandline-tools/current}"
  # hvigor 的 libs 打包缓存有时不察觉 entry/libs/*.so 已更新，先清构建目录。
  rm -rf "$ROOT/native/entry/build" "$ROOT/native/entry/.cxx"
  (cd "$ROOT/native" && DEVECO_SDK_HOME="${DEVECO_SDK_HOME:-$CLT/sdk}" \
    "$CLT/hvigor/bin/hvigorw" --mode module -p product=default --no-daemon assembleHap)
  ls -l "$ROOT/native/entry/build/default/outputs/default/"*.hap
}

case "$STEP" in
  go)  build_go ;;
  hap) build_hap ;;
  all) build_go; build_hap ;;
  *)   echo "用法: sh tools/build-motty-native.sh [go|hap|all]" >&2; exit 2 ;;
esac

#!/bin/sh
# ---------------------------------------------------------------------------
# motty-ohos · 一键构建入口
#
#   sh build.sh relay      # Go 中继 → hap/entry/libs/arm64-v8a/libmotty_relay.so
#   sh build.sh web        # WASM 工作台构建（在 work/ 里用上游脚本）+ 打包 rawfile/webui.zip
#   sh build.sh hap        # hvigor 构建 HAP（含 CMake NAPI 桥）
#   sh build.sh sign       # 给未签名 HAP 签名
#   sh build.sh install    # hdc 安装 + 启动
#   sh build.sh all        # relay + web + hap + sign
#
# 前置：sh tools/sync-upstream.sh <tag> 已跑过（work/ 存在），且 . ./env-ohos.sh 可用。
# ---------------------------------------------------------------------------
set -e
R=$(cd "$(dirname "$0")" && pwd)
cd "$R"

[ -f "$R/env-ohos.sh" ] && . "$R/env-ohos.sh" >/dev/null 2>&1 || true

STEP=${1:-all}

do_relay() {
  echo "=== 构建 Go 中继（NCP c-shared）==="
  bash "$R/tools/build-relay-cshared.sh"
}

do_web() {
  echo "=== 构建 WASM 工作台 + 打包 rawfile/webui.zip ==="
  [ -d "$R/work" ] || { echo "缺 work/（先跑 tools/sync-upstream.sh）"; exit 1; }
  (cd "$R/work" && sh tools/build-web.sh)
  # 只打运行时真正需要的文件：full.html / wasm_exec.js / lockup-dark.png / wasm
  # 及其 .br（relay 的 serveWasm 在客户端支持 br 时发 .br，19MB vs 103MB；
  # 不重复带 .gz 以免 HAP 翻倍）。plain wasm 作为不支持 br 时的回退。
  STAGE="$R/.tmp/web-stage"
  rm -rf "$STAGE"; mkdir -p "$STAGE"
  for f in full.html wasm_exec.js lockup-dark.png motty-full.wasm motty-full.wasm.br; do
    [ -f "$R/work/build/web/$f" ] && cp "$R/work/build/web/$f" "$STAGE/$f"
  done
  python3 "$R/tools/pack-webui.py" "$STAGE" \
    "$R/hap/entry/src/main/resources/rawfile/webui.zip"
  echo "‼ 换了 webui.zip 必须同步 bump hap/entry/src/main/ets/common/backend.ets 的 WEB_VERSION，"
  echo "  否则应用看到旧版本目录已存在会跳过解包，一直用设备上旧的 WASM（表现为改动完全没生效）。"
}

do_hap() {
  echo "=== 构建 HAP ==="
  [ -f "$R/hap/build-profile.json5" ] || {
    echo "缺少 hap/build-profile.json5 —— 复制 build-profile.example.json5（可先不配签名出未签名包）"; exit 1; }
  (cd "$R/hap" && "${MOTTY_HVIGORW:-hvigorw}" --mode module -p product=default --no-daemon assembleHap)
  OUT="$R/hap/entry/build/default/outputs/default"
  echo "产物："; ls -l "$OUT" 2>/dev/null || true
}

do_sign() {
  echo "=== 签名 HAP ==="
  OUT="$R/hap/entry/build/default/outputs/default"
  IN="$OUT/entry-default-unsigned.hap"
  OUTS="$OUT/entry-default-signed.hap"
  [ -f "$IN" ] || { echo "找不到 $IN（先 sh build.sh hap）"; exit 1; }
  bash "$R/tools/sign-hap.sh" "$IN" "$OUTS"
}

do_install() {
  echo "=== 安装并启动 ==="
  OUT="$R/hap/entry/build/default/outputs/default/entry-default-signed.hap"
  [ -f "$OUT" ] || OUT="$R/hap/entry/build/default/outputs/default/entry-default-unsigned.hap"
  [ -f "$OUT" ] || { echo "找不到 HAP（先 sh build.sh hap）"; exit 1; }
  command -v hdc >/dev/null 2>&1 || { echo "找不到 hdc"; exit 1; }
  hdc install -r "$OUT"
  hdc shell aa start -a EntryAbility -b com.motty.ohos || true
}

case "$STEP" in
  relay) do_relay ;;
  web) do_web ;;
  hap) do_hap ;;
  sign) do_sign ;;
  install) do_install ;;
  all) do_relay; do_web; do_hap; do_sign ;;
  *) echo "用法: sh build.sh [relay|web|hap|sign|install|all]"; exit 1 ;;
esac

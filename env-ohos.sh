#!/bin/sh
# ---------------------------------------------------------------------------
# motty-ohos · 构建环境（source 用，不要直接执行）
#
#   . ./env-ohos.sh
#
# 提供：
#   1. OHOS NDK/SDK 路径（OHOS_NDK_HOME / SYSROOT / clang），供 Go cgo 交叉编译用。
#   2. 交叉编译环境变量（CC/CGO_CFLAGS/CGO_LDFLAGS）。
#   3. 抹掉本机绝对路径（-ffile-prefix-map），避免 .so 泄露 /storage/Users/…。
#
# 按实际安装位置覆盖：
#   export OHOS_NDK_HOME=.../openharmony/native
# 或让 DEVECO_SDK_HOME 指向 SDK 根（脚本会推 default/openharmony/native）。
# ---------------------------------------------------------------------------

MOTTY_OHOS_ROOT=$(cd "$(dirname "$0")" && pwd)
export MOTTY_OHOS_ROOT

# OHOS NDK（原生命令行工具 + sysroot + clang）
if [ -z "${OHOS_NDK_HOME:-}" ]; then
  if [ -n "${DEVECO_SDK_HOME:-}" ]; then
    OHOS_NDK_HOME="$DEVECO_SDK_HOME/default/openharmony/native"
  else
    OHOS_NDK_HOME="$MOTTY_OHOS_ROOT/../harmonyos-clt/sdk/default/openharmony/native"
  fi
fi
export OHOS_NDK_HOME
export OHOS_SDK_NATIVE="$OHOS_NDK_HOME"

LLVM_BIN="$OHOS_NDK_HOME/llvm/bin"
export MOTTY_OHOS_CC="$LLVM_BIN/aarch64-unknown-linux-ohos-clang"
export MOTTY_OHOS_CXX="$LLVM_BIN/aarch64-unknown-linux-ohos-clang++"
export MOTTY_OHOS_SYSROOT="$OHOS_NDK_HOME/sysroot"

if [ ! -x "$MOTTY_OHOS_CC" ]; then
  echo "⚠ motty-ohos: 未找到 OHOS clang（$MOTTY_OHOS_CC）。请设置 OHOS_NDK_HOME 或 DEVECO_SDK_HOME。" >&2
fi

# C 交叉编译环境变量（Go cgo / 原生依赖用）
export CC="$MOTTY_OHOS_CC"
export CXX="$MOTTY_OHOS_CXX"
export CGO_CFLAGS="--sysroot=$MOTTY_OHOS_SYSROOT -I$MOTTY_OHOS_SYSROOT/usr/include -ffile-prefix-map=$HOME=/build"
export CGO_LDFLAGS="--sysroot=$MOTTY_OHOS_SYSROOT -L$MOTTY_OHOS_SYSROOT/usr/lib/aarch64-linux-ohos"
export CFLAGS="--target=aarch64-linux-ohos --sysroot=$MOTTY_OHOS_SYSROOT -D__MUSL__ -fPIC -ffile-prefix-map=$HOME=/build"
export CXXFLAGS="$CFLAGS"

# Go 交叉目标（Go 官方无 GOOS=ohos，沿用同类项目的 linux/arm64 + OHOS clang）
export MOTTY_GO_OS=linux
export MOTTY_GO_ARCH=arm64

# HarmonyOS Command Line Tools（CLT）：hvigor / SDK 入口。
# 注意：~/.local/bin 或 /usr/local/bin 里的 hvigorw 可能是符号链接，直接调用会因
# `dirname $0` 找不到 hvigorw.js；这里指向 CLT 里的真实脚本。
MOTTY_CLT="${COMMAND_LINE_TOOL_PATH:-$HOME/usr/local/commandline-tools/current}"
export MOTTY_CLT
if [ -x "$MOTTY_CLT/hvigor/bin/hvigorw" ]; then
  export MOTTY_HVIGORW="$MOTTY_CLT/hvigor/bin/hvigorw"
fi
if [ -z "${DEVECO_SDK_HOME:-}" ] && [ -d "$MOTTY_CLT/sdk" ]; then
  export DEVECO_SDK_HOME="$MOTTY_CLT/sdk"
fi

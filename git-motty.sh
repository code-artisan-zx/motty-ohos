#!/bin/sh
# motty-ohos 专用 git 包装：
#   1) 绕过仓库属主与当前用户不一致时的 dubious ownership 检查
#   2) 用工程内 gitconfig（如存在）而不改用户全局配置
ROOT=$(cd "$(dirname "$0")" && pwd)
if [ -f "$ROOT/gitconfig" ]; then
  export GIT_CONFIG_GLOBAL="$ROOT/gitconfig"
fi
exec git -c safe.directory='*' "$@"

#!/bin/sh
# ---------------------------------------------------------------------------
# motty-ohos · 同步 viva 并应用鸿蒙适配补丁栈
#
#   sh tools/sync-viva.sh              # 切锚点、清工作树、按 patches/viva/series 重放
#   sh tools/sync-viva.sh --dry-run    # 只重放检查（仍会重置 viva/ 工作树）
#   MOTTY_VIVA_URL=<url> sh tools/sync-viva.sh --repo <url>
#
# 锚点见 patches/viva/REGISTRY.md；锚点 commit 已在本地时不联网。
# ---------------------------------------------------------------------------
set -e

R=$(cd "$(dirname "$0")/.." && pwd)
VIVA=${MOTTY_VIVA_DIR:-$R/viva}
PATCHES=$R/patches/viva
VIVA_ANCHOR=${MOTTY_VIVA_ANCHOR:-7b79a3e}
URL=${MOTTY_VIVA_URL:-https://github.com/vivaui/viva.git}

DRY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY=1 ;;
    --repo) shift; URL=${1:-$URL} ;;
    --repo=*) URL=${1#--repo=} ;;
    -*) echo "未知参数：$1" >&2; exit 2 ;;
    *) VIVA_ANCHOR=$1 ;;
  esac
  shift
done

GIT="git -c safe.directory=*"

echo "=== 1/3 准备 viva 仓库 ==="
if [ ! -d "$VIVA/.git" ]; then
  if [ $DRY = 1 ]; then
    echo "  (dry-run) $VIVA 不存在，跳过（需要先 clone：git clone $URL $VIVA）"
    exit 0
  fi
  echo "  首次：clone $URL → $VIVA"
  $GIT clone "$URL" "$VIVA"
fi
if ! $GIT -C "$VIVA" rev-parse -q --verify "$VIVA_ANCHOR^{commit}" >/dev/null 2>&1; then
  echo "  本地没有锚点 $VIVA_ANCHOR，尝试 fetch origin"
  timeout 90 $GIT -C "$VIVA" fetch origin "$VIVA_ANCHOR" 2>/dev/null \
    || timeout 90 $GIT -C "$VIVA" fetch origin 2>/dev/null \
    || { echo "  拉取失败（可设 MOTTY_VIVA_URL 为可用镜像/本地仓库）"; exit 1; }
fi
$GIT -C "$VIVA" rev-parse -q --verify "$VIVA_ANCHOR^{commit}" >/dev/null 2>&1 \
  || { echo "锚点不存在：$VIVA_ANCHOR"; exit 1; }
echo "  $VIVA_ANCHOR → $($GIT -C "$VIVA" rev-parse --short "$VIVA_ANCHOR")"

echo "=== 2/3 重置 viva 工作树到锚点 ==="
$GIT -C "$VIVA" checkout --detach "$VIVA_ANCHOR" 2>/dev/null \
  || $GIT -C "$VIVA" reset --hard "$VIVA_ANCHOR"
$GIT -C "$VIVA" reset --hard "$VIVA_ANCHOR"
$GIT -C "$VIVA" clean -fdq
echo "  viva → $($GIT -C "$VIVA" describe --tags --always)"

echo "=== 3/3 重放 viva 补丁栈 ==="
OK=0; FAIL=0
while IFS= read -r name; do
  case "$name" in ''|'#'*) continue ;; esac
  f="$PATCHES/$name.patch"
  if [ ! -f "$f" ]; then
    echo "  ✗ 缺补丁文件：$f"
    FAIL=$((FAIL+1)); continue
  fi
  if [ $DRY = 1 ]; then
    if $GIT -C "$VIVA" apply --check --whitespace=nowarn "$f"; then
      echo "  ✓ $name (可应用)"; OK=$((OK+1))
    else
      echo "  ✗ $name (试算冲突)"; FAIL=$((FAIL+1))
    fi
  else
    if $GIT -C "$VIVA" apply --whitespace=nowarn "$f"; then
      echo "  ✓ $name"; OK=$((OK+1))
    else
      echo "  ✗ $name (冲突)"; FAIL=$((FAIL+1))
    fi
  fi
done < "$PATCHES/series"

echo
echo "=== 结果：$OK 条成功 / $FAIL 条失败 ==="
if [ $FAIL -gt 0 ]; then
  echo "处理：在 $VIVA 手工对齐冲突 → git -C viva diff <paths> 回写 patches/viva/<name>.patch"
  exit 2
fi
echo "viva 补丁栈已应用。"

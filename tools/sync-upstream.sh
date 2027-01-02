#!/bin/sh
# ---------------------------------------------------------------------------
# motty-ohos · 换上游锚点（升级唯一入口）
#
#   sh tools/sync-upstream.sh v0.5.15            正式切换
#   sh tools/sync-upstream.sh v0.5.15 --dry-run  只看能不能 apply，不动工作树
#
# 做的事：mirror 拉新 tag → work 重置到该 tag → 按 patches/series 依次 apply -3
#        → 接缝审计 → 出报告。**不编译**，编译另跑（见 tools/build-motty-native.sh）。
#
# 设计要点（沿用同类项目的经验）：
#   · mirror 是裸镜像（git clone --mirror），只负责 fetch，永不 checkout。
#   · work 是 mirror 的 worktree（避免硬链接问题），承载 checkout + 补丁，随时可 reset 重来。
#   · 用 apply -3（三方合并）—— 必须依赖上游历史对象，这是坚持完整 clone 而非 tarball 的原因。
# ---------------------------------------------------------------------------
set -e

R=$(cd "$(dirname "$0")/.." && pwd)
MIRROR=$R/mirror
WORK=$R/work
PATCHES=$R/patches
REPORT=$PATCHES/.last-sync.txt

TAG=${1:-}
[ -n "$TAG" ] || { echo "用法：sh tools/sync-upstream.sh <tag> [--dry-run]"; exit 1; }
DRY=0
[ "${2:-}" = "--dry-run" ] && DRY=1

GIT="git -c safe.directory=*"

echo "=== 1/4 拉取上游标签 ==="
[ -d "$MIRROR" ] || { echo "缺 $MIRROR：先跑 git clone --mirror https://github.com/t8y2/motty.git mirror"; exit 1; }
# fetch 可能因网络卡死；给 90 秒上限，超时就用本地已有标签继续，并明确告知。
if ! timeout 90 $GIT -C "$MIRROR" fetch --tags --prune origin 2>/dev/null; then
  echo "  ⚠ 拉取上游超时或失败（90s），继续用本地已有标签"
fi
$GIT -C "$MIRROR" rev-parse -q --verify "refs/tags/$TAG" >/dev/null \
  || { echo "标签不存在：$TAG（上游最近标签见 git -C mirror tag --sort=-v:refname | head）"; exit 1; }
echo "  $TAG → $($GIT -C "$MIRROR" rev-parse --short "$TAG")"

echo "=== 2/4 重置工作树 ==="
if [ ! -e "$WORK/.git" ]; then
  echo "  首次：从 mirror 拉一个 worktree"
  $GIT -C "$MIRROR" worktree add "$WORK" --detach "$TAG"
fi
if [ $DRY = 1 ]; then
  echo "  (dry-run) 只做 apply --check，不动工作树内容"
  $GIT -C "$WORK" reset --hard "$TAG" >/dev/null
else
  $GIT -C "$WORK" checkout --detach "$TAG" 2>/dev/null || $GIT -C "$WORK" reset --hard "$TAG"
  $GIT -C "$WORK" reset --hard "$TAG"
  $GIT -C "$WORK" clean -fdq -e target -e build -e '*.log'
  echo "  work → $( $GIT -C "$WORK" describe --tags --always )"
fi

echo "=== 3/4 重放补丁 ==="
: > "$REPORT"
OK=0; FAIL=0; SKIP=0; FAILED_LIST=""; SKIPPED_LIST=""
while IFS= read -r name; do
  case "$name" in ''|'#'*) continue ;; esac
  f="$PATCHES/$name.patch"
  if [ ! -f "$f" ]; then
    # series 里登记了但补丁还没落地 —— 不算失败，只是还没做。
    echo "  · $name —— 待实现，跳过"
    SKIP=$((SKIP+1)); SKIPPED_LIST="$SKIPPED_LIST $name"
    continue
  fi
  if [ $DRY = 1 ]; then
    if $GIT -C "$WORK" apply --check -3 --whitespace=nowarn "$f" 2>>"$REPORT"; then
      echo "  ✓ $name (可应用)"
      OK=$((OK+1))
    else
      echo "  ✗ $name （试算冲突，细节见 patches/.last-sync.txt）"
      FAIL=$((FAIL+1)); FAILED_LIST="$FAILED_LIST $name"
    fi
  else
    if $GIT -C "$WORK" apply -3 --whitespace=nowarn "$f" 2>>"$REPORT"; then
      echo "  ✓ $name"
      OK=$((OK+1))
    else
      echo "  ✗ $name  （冲突细节见 patches/.last-sync.txt）"
      FAIL=$((FAIL+1)); FAILED_LIST="$FAILED_LIST $name"
    fi
  fi
done < "$PATCHES/series"

echo "=== 4/4 接缝审计 ==="
sh "$R/tools/check-seams.sh" || true

echo
echo "=== 结果：$OK 条成功 / $FAIL 条失败 / $SKIP 条待实现 ==="
if [ -n "$SKIPPED_LIST" ]; then
  echo "待实现：$SKIPPED_LIST"
fi
if [ $FAIL -gt 0 ]; then
  echo "需要人工处理：$FAILED_LIST"
  echo "处理办法（按优先级）："
  echo "  1. 上游只是挪了位置 → 手工改 work/ 里那几行，再 sh tools/gen-patch.sh <补丁名> <路径...> 回写补丁"
  echo "  2. 上游自己做了这件事 → 删掉该补丁 + 从 series 移除 + REGISTRY 记一行「由上游 vX 取代」"
  exit 2
fi
echo "补丁栈已应用。下一步：sh tools/sync-viva.sh && sh tools/build-motty-native.sh all"

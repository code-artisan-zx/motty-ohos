#!/bin/sh
# ---------------------------------------------------------------------------
# motty-ohos · 接缝审计
#
# 目的：让「我们改过上游哪些地方」变成一条命令的输出，而不是靠记忆。
#
#   1. 列出 work/ 里所有 OHOS-PATCH(...) 标记（= 改了上游文件的地方）
#   2. 与 patches/series 里已落地的补丁对账：补丁存在但代码里找不到标记 → 漂移
#   3. 统计 L3（删改上游既有行）数量，超阈值报警
#
# 接缝分级（沿用同类项目的口径，按升级时会不会冲突分级）：
#   L1 新增文件   —— 全新文件/新包，零冲突，不设上限
#   L2 纯追加     —— 既有文件里只增不删，git 通常能自动合，不设上限
#   L3 删改既有行 —— 上游文件里有删除行 / 改函数体，升级最可能冲突，唯一要盯的量
#
# 用法：sh tools/check-seams.sh [--quiet]
# ---------------------------------------------------------------------------
R=$(cd "$(dirname "$0")/.." && pwd)
WORK=$R/work
QUIET=0
[ "${1:-}" = "--quiet" ] && QUIET=1

MAX_L3=6

[ -d "$WORK" ] || { echo "缺 $WORK（先跑 tools/sync-upstream.sh）"; exit 1; }

HITS=$(grep -rn "OHOS-PATCH(" "$WORK" \
        --include='*.go' --include='*.c' --include='*.h' \
        --include='*.toml' --include='*.html' --include='*.js' 2>/dev/null \
       | grep -v '/vendor/' | grep -v '/build/' || true)
COUNT=$(printf '%s\n' "$HITS" | grep -c "OHOS-PATCH(" || true)

GIT="git -c safe.directory=* -C $WORK"
L1=$($GIT diff --name-only HEAD --diff-filter=A 2>/dev/null | wc -l | tr -d ' ')
MODIFIED=$($GIT diff --name-only HEAD --diff-filter=M 2>/dev/null | wc -l | tr -d ' ')
# L3：既有文件里出现删除行（numstat 第二列 > 0）。新增文件 numstat 是 "N 0 path"，不会误判。
L3_LIST=$($GIT diff --numstat HEAD 2>/dev/null | awk '$2 > 0 {print $3}')
L3=$(printf '%s\n' "$L3_LIST" | grep -c . || true)
L2=$((MODIFIED - L3))
[ "$L2" -lt 0 ] && L2=0

if [ $QUIET = 0 ]; then
  echo "--- 上游改动点 ---"
  if [ "$COUNT" -eq 0 ]; then
    echo "  （无：工作树是干净的上游，或补丁没应用）"
  else
    printf '%s\n' "$HITS" | sed "s#$WORK/##" | sed 's/^/  /'
  fi
  echo "  标记 $COUNT 处"
  echo "  L1 新增文件 $L1 个（零冲突）｜L2 纯追加 $L2 个（可自动合）"
  echo "  L3 删改上游既有行 $L3 个（阈值 $MAX_L3）"
  if [ "$L3" -gt 0 ]; then
    echo "  L3 改动清单（升级时逐个复核）："
    printf '%s\n' "$L3_LIST" | grep . | sed 's/^/    · /'
  fi
fi

RC=0
if [ "$L3" -gt "$MAX_L3" ]; then
  echo "  ⚠ L3（删改上游既有行）$L3 个，超过阈值 $MAX_L3。"
  echo "    改不动上游函数的就别改：把逻辑挪进新文件，用「新增调用点/overlay 注入」代替「改写分支」。"
  RC=1
fi

# 对账：只核对**补丁文件已存在**的条目（series 里列了但还没实现的，不参与对账）。
if [ -f "$R/patches/series" ]; then
  IDS=""
  while IFS= read -r name; do
    case "$name" in ''|'#'*) continue ;; esac
    [ -f "$R/patches/$name.patch" ] || continue
    IDS="$IDS ${name%%-*}"
  done < "$R/patches/series"
  MISSING=""
  for id in $IDS; do
    if ! printf '%s\n' "$HITS" | grep -q "OHOS-PATCH($id)"; then
      MISSING="$MISSING $id"
    fi
  done
  if [ -n "$MISSING" ]; then
    echo "  ⚠ 补丁已存在但代码里找不到标记：$MISSING"
    echo "    （要么补丁刚被上游取代、该删；要么标记漏加）"
    RC=1
  elif [ $QUIET = 0 ] && [ -n "$IDS" ]; then
    N=$(echo $IDS | wc -w | tr -d ' ')
    echo "  对账通过：已落地 $N 条补丁，代码里都能找到标记"
  fi
fi

exit $RC

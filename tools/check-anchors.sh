#!/bin/sh
# ---------------------------------------------------------------------------
# motty-ohos · 升级锚点检查
#
# 「补丁能不能重放」只是第一关；真正会静默坏掉的是**我们依赖的上游契约变了**
# （函数改名、flag 消失、路由挪位）。本脚本把「我们踩在上游哪些东西上」变成
# 一组可执行断言。升级后跑一次，哪条 FAIL 就去看对应补丁，不用逐条 diff。
#
# 用法：sh tools/check-anchors.sh
# ---------------------------------------------------------------------------
R=$(cd "$(dirname "$0")/.." && pwd)
W=$R/work
FAIL=0
N=0

ok()  { N=$((N+1)); printf '  PASS  %s\n' "$1"; }
bad() { N=$((N+1)); FAIL=$((FAIL+1)); printf '  FAIL  %s  ← %s\n' "$1" "$2"; }

check() {
  if [ ! -f "$W/$2" ]; then bad "$1" "缺文件 $2"; return; fi
  if grep -qE "$3" "$W/$2" 2>/dev/null; then ok "$1"; else bad "$1" "$2 里找不到 /$3/"; fi
}

[ -d "$W" ] || { echo "缺 $W（先跑 tools/sync-upstream.sh）"; exit 1; }

echo "=== 1. relay 入口与 flag（0001 依赖）==="
check "relay main() 存在（0001 要拆它）" \
      cmd/motty-relay/main.go 'func main\(\)'
check "relay 用 flag.Parse()（要改成 FlagSet 以复用入口）" \
      cmd/motty-relay/main.go 'flag\.Parse\(\)'
check "relay 有 -listen flag" cmd/motty-relay/main.go 'flag\.String\("listen"'
check "relay 有 -static flag" cmd/motty-relay/main.go 'flag\.String\("static"'
check "relay 有 -data flag"  cmd/motty-relay/main.go 'flag\.String\("data"'
check "relay 有 -token flag" cmd/motty-relay/main.go 'flag\.String\("token"'
check "relay 有 -shell flag（鸿蒙要关掉）" cmd/motty-relay/main.go 'flag\.Bool\("shell"'

echo "=== 2. 运行期契约（宿主依赖）==="
check "relay 有 /healthz 就绪探针" cmd/motty-relay/main.go '/healthz'
check "relay 用 gorilla/websocket" cmd/motty-relay/main.go 'gorilla/websocket'
check "relay 路由 /session" cmd/motty-relay/main.go '"/session"'
check "relay 路由 /desktop" cmd/motty-relay/main.go '"/desktop"'

echo "=== 3. WASM 工作台与构建（宿主前端依赖）==="
check "web/full.html 存在（页面壳）" web/full.html 'wasm_exec|motty-full'
check "tools/build-web.sh 编 wasm" tools/build-web.sh 'GOARCH=wasm'
check "tools/build-web.sh 产物名 motty-full.wasm" tools/build-web.sh 'motty-full\.wasm'

echo "=== 4. 模块与关键依赖 ==="
check "go.mod 模块名 motty" go.mod '^module motty$'
check "go.mod 含 modernc.org/sqlite（纯 Go，对 OHOS 友好）" go.mod 'modernc\.org/sqlite'
check "go.mod 含 creack/pty（鸿蒙需排除/关闭）" go.mod 'creack/pty'
check "go.mod 含 gorilla/websocket" go.mod 'gorilla/websocket'

echo "=== 5. 平台相关依赖（0002 待排雷）==="
check "RDP h264 用了 hwmediacodec（桌面硬解）" internal/desktop/rdp/h264.go 'hwmediacodec'
if [ -f "$W/internal/sshconn/kerberos_linux.go" ]; then
  ok "sshconn/kerberos_linux.go 存在（linux 标签，OHOS 会被编进来）"
else
  bad "sshconn/kerberos_linux.go" "文件不存在（上游结构变了，重看 0002）"
fi

echo
if [ "$FAIL" -eq 0 ]; then
  echo "结果：$N 条锚点全部成立 —— 补丁栈踩的上游契约没变。"
  exit 0
else
  echo "结果：$N 条里有 $FAIL 条失效。按上面 ← 后面的提示看对应补丁，别硬编。"
  exit 1
fi

# OHOS 补丁注册表（Motty）

Motty 对上游 `t8y2/motty` 的全部改动都登记在这里。迁移/升级时**只信这张表**，不信记忆。

---

## 维护规则（改补丁前先读）

1. **只钉接缝，不搬逻辑。** 对上游既有文件的改动尽量 ≤3 行；逻辑一律放进新文件/新包。
2. **每个上游改动点必须带标记** `// OHOS-PATCH(<id>)`（JSON/shell 用 `#`）。
3. **补丁数只允许减，不允许增。** 上游自己做了某件事就删掉那条并在本文档记「YYYY-MM-DD 由上游 vX 取代」。
4. **不用 `git rebase` / `subtree`。** 补丁栈的唯一价值是**失效可精确定位到某一条**。
5. 每次换锚点后更新「最后验证」列。

---

## 总表

| id | 名称 | 目的 | 上游接缝 | 上游改动行数 | 最后验证 | 失效条件 |
|---|---|---|---|---|---|---|
| 0001 | relay-ncp-entry | 把 `cmd/motty-relay` 的 `main()` 拆成可复用入口，并加 NCP 入口（`Main`）以便作为 HAP 原生子进程被拉起 | `cmd/motty-relay/main.go`（拆 main + FlagSet）+ 新增 `ohos_ncp.go`/`ohos_ncp_shim.c`（overlay 注入） | ~3 行既有 + 新增文件 | **v0.5.15 ✓ 干净重放 + 宿主编译 + c-shared 导出 Main/mottyRelayMain + HAP 打包** | 上游把 relay 入口参数化（如 `runRelay(args, cfg)` 已是公开函数） |
| 0002 | ohos-platform-excludes | 隔离 `GOOS=linux` 下会被误编译的桌面专有依赖（`creack/pty`、`hwmediacodec`/purego、kerberos 等），补 `ohos` 构建约束或桩 | `internal/localshell/backend_unix.go`、`internal/desktop/rdp/h264.go`、`internal/sshconn/kerberos_linux.go` 等 | 待定 | **v0.5.15 ✓ 交叉编译已通过**（说明都能过 OHOS clang 编译）；运行时行为待真机验 | 上游原生支持 `GOOS=ohos` 或提供平台抽象 |
| 0003 | web-host-shim | 宿主桥接（WASM ↔ 鸿蒙宿主）：① 读 `window.__mottyTitlebarTrailing` 作为 `TitlebarInsets` 尾部预留（系统三键避让）；② 工具栏空白处按下 → `window.mottyHost.startMove()`（拖动窗口） | `internal/workbench/paint.go`、`internal/workbench/workbench.go` + 新增 `host_chrome_js.go`/`host_chrome_other.go` | 纯追加（L2）+ 2 新文件 | **v0.5.15 ✓ 重放 + WASM 重编**；0.1.4 回归：① 拖动钩子误挂 paint.go 包装（web 走 `state.Pointer`）→ 0.1.5 移到 `workbench.go`；② rect 首帧 0x0 → 宿主提前订阅 + 延迟补读 | 上游浏览器构建自带宿主窗口 chrome 适配 |
| 0004 | relay-loopback-trust | 可选：本机回环场景下免口令/免登录（或改用固定 token） | `cmd/motty-relay/auth.go` | 待定 | **待实现** | 上游提供「嵌入式/无认证回环」开关 |

> 说明：
> - **0001 是唯一计划中的「真接缝」**（删改上游既有行）。其余优先走「新增文件 + overlay 注入」，
>   例如 NCP 入口文件可像同类项目那样由 `tools/go_ohos_overlay.py --inject-driver cmd/motty-relay`
>   **虚拟注入**，上游 `git status` 保持干净。
> - 0002 是本项目判断的最大隐忧：OHOS 交叉编译时用 `GOOS=linux GOARCH=arm64`（Go 官方无 `GOOS=ohos`），
>   因此所有 `//go:build linux` 的桌面专有代码都会被编进来。set 需逐项评估能否在 OHOS 上编译/降级。
> - 0003 的宿主桥注入方式与 同类项目（Vue/JS 产物逐字节改写）不同：motty 前端是 Go→WASM，
>   桥接点在浏览器 API 边界（fetch/WebSocket/Canvas/File）与 `full.html`，不是 JS 字符串补丁。

---

## 每条补丁的详情

### 0001 relay-ncp-entry

**为什么必须改上游文件**：NCP 子进程没有 `argv`，`main()` 里用 `flag.Parse()` 读 `os.Args`
无法复用；需要把 relay 的启动逻辑抽成接受 `args []string` 的函数，NCP 入口把 `entry_params` 传进去。

**改动（骨架）**
```
cmd/motty-relay/main.go
  - func main() {
  -   listen := flag.String("listen", ...)
  -   ... flag.Parse()
  + func main() { os.Exit(runRelay(os.Args[1:])) }        // OHOS-PATCH(0001)
  + func runRelay(args []string) int {                    // OHOS-PATCH(0001)
  +   fs := flag.NewFlagSet("motty-relay", flag.ContinueOnError)
  +   listen := fs.String("listen", ...)
  +   ... fs.Parse(args)
```
NCP 入口（由 overlay 注入，理想情况下不落盘到上游）：
```
ohos_ncp.go        //go:build ohos_ncp   //export mottyRelayMain
ohos_ncp_shim.c    //go:build ohos_ncp   void Main(NativeChildProcess_Args args)
```

**`entry_params` 约定**（父 NAPI 桥 → 子 Go 中继）：一行标准 flag 串，空格分隔，例如
```
-listen 127.0.0.1:38940 -data /…/files/motty -static /…/files/motty-webui/v1 -shell=false -token <64字符>
```

**验证**
```
. ./env-ohos.sh
sh tools/build-relay-cshared.sh     # 产物导出 Main + mottyRelayMain
llvm-readelf --dyn-syms libmotty_relay.so | grep -E ' Main$|mottyRelayMain'
```

### 0002 ohos-platform-excludes

**为什么**：`GOOS=linux` 会命中所有 `//go:build linux` 文件，把桌面专有实现一起编进来：

| 包/文件 | 依赖 | 在 OHOS 的风险 | 处理 |
|---|---|---|---|
| `internal/localshell/backend_unix.go` | `creack/pty` | 沙箱无本地 shell / pty | 用 `-shell=false` 关闭入口；必要时 `ohos` 约束 + 桩 |
| `internal/desktop/rdp/h264.go` | `hwmediacodec`（purego → macOS/NVIDIA） | 调不到硬件解码库 | 需评估回退软解或 build 约束 |
| `internal/sshconn/kerberos_linux.go` | `purego` → GSSAPI | 系统缺 krb5 库 | 约束排除或桩 |
| `modernc.org/sqlite` | 无（pure Go） | 友好 | 保留 |

> ⚠️ 这条补丁的具体接缝要在 `work/` 上实测编译后才能定；上表是**待验证清单**，不是最终结论。

### 0003 web-host-shim

WASM 工作台跑在 ArkWeb 里，浏览器能力（fetch/WebSocket/canvas/File）大多可用；
缺口（外链打开、下载落盘、系统文件选择器、剪贴板、保存对话框）由宿主 `document-start` 注入
`window.__mottyHost` 承接。**与同类项目的区别**：motty 没有 JS 业务层，桥接在浏览器 API 边界。

### 0004 relay-loopback-trust

relay 默认要求口令（`MOTTY_PASSWORD`/`-token`），即使是本机回环。落地策略待定：
- 方案 A：宿主生成随机 `-token`，ArkWeb 加载 `/full.html?token=<token>`（当前脚本采用此约定）；
- 方案 B：给 relay 加「回环免登录」开关（本补丁）；
二者择一，不要同时做。

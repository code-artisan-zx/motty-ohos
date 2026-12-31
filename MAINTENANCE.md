# motty-ohos 工程维护手册

一句话：**上游只有一个干净镜像，我们的全部鸿蒙适配都在 `patches/` 的补丁、`hap/` 壳和 `tools/` 构建链里。**
升级 = 换锚点 + 重放补丁 + 核查接缝/锚点 + 重编构建，不靠回忆。

---

## 一、目录职责

| 路径 | 是什么 | 谁可以动 |
|---|---|---|
| `mirror/` | 上游 `t8y2/motty` 的裸镜像（origin=`https://gitcode.com/t8y2/motty.git`，全历史，支撑 `work/` 的 worktree） | 仅 `tools/sync-upstream.sh` fetch；**禁止手动删除** |
| `work/` | 唯一源码工作树（`mirror/` 的 worktree：上游锚点 + 补丁栈） | 改 Go 源码都在这里 |
| `patches/` | 补丁栈（`REGISTRY.md` + `series` + `000x-*.patch`） | **唯一真源**；改动 `work/` 后必须用 `gen-patch.sh` 回写 |
| `hap/` | 鸿蒙壳工程（ArkTS + NAPI C++ + 图标与 `rawfile/webui.zip`） | 正常开发与直接提交 |
| `tools/` | 上游同步 / 补丁 / 审计 / Go-ohos 构建 / 打包 / 签名 | 正常开发与直接提交 |
| `docs/` | 平台坑与决策记录（`PORTING-NOTES.md`） | 随进展更新 |

> `mirror/` 与 `work/` 都被 `.gitignore` 忽略；它们可随时从上游重建，不入库。

---

## 二、补丁栈工作流

### 1. 上游同步与补丁栈

`mirror/` 的 origin 指向 **gitcode 镜像**：`https://gitcode.com/t8y2/motty.git`。
同步不再依赖本机 `motty` clone，也不走 GitHub（本机访问 GitHub 会 TLS 超时；gitcode 稳定）。

```sh
# 换锚点：先 dry-run 试算，再正式切换（自动从 gitcode fetch tag + 重放补丁）
sh tools/sync-upstream.sh v0.5.20 --dry-run
sh tools/sync-upstream.sh v0.5.20

# 若自动 fetch 偶发失败，定向拉单个 tag 兜底：
git -C mirror fetch --depth=1 https://gitcode.com/t8y2/motty.git \
    refs/tags/<tag>:refs/tags/<tag>

# 接缝审计（删改上游既有行 ≤ 6）/ 契约锚点（补丁依赖的上游符号还在不在）
sh tools/check-seams.sh
sh tools/check-anchors.sh

# 回写补丁（改动 work/ 后必须做；多条补丁共享文件时用 --hunks 按 OHOS-PATCH(<id>) 切分）
sh tools/gen-patch.sh 0001-relay-ncp-entry cmd/motty-relay/main.go
sh tools/gen-patch.sh 0003-web-host-shim \
    internal/workbench/paint.go internal/workbench/workbench.go \
    internal/workbench/toolbar_settings.go internal/workbench/agent_import.go \
    internal/workbench/host_chrome_js.go internal/workbench/host_chrome_other.go
```

### 2. 构建链路（后端 / 前端 / 宿主 HAP）

```sh
. ./env-ohos.sh                     # 提供 OHOS clang / hvigor / Go 环境

# ① Go 中继 → OHOS c-shared .so（NCP 子进程）
#    需能取 Go 模块：GOPROXY=https://goproxy.cn,direct；模块已缓存时可用 GOPROXY=off
sh build.sh relay                   # → hap/entry/libs/arm64-v8a/libmotty_relay.so

# ② WASM 工作台 → 打包 rawfile/webui.zip
sh build.sh web
#   ‼ 换了 WASM 必须 bump hap/entry/src/main/ets/common/backend.ets 的 WEB_VERSION

# ③ HAP（含 NAPI 桥 cmake）+ 签名 + 安装
sh build.sh hap
sh build.sh sign
sh build.sh install
```

> 工具来源：`go`/`node` 来自 harmonybrew，`hvigor`/SDK 来自 Command Line Tools。
> `viva` 是 `work/go.mod` 里 `replace github.com/vivaui/viva => ../viva` 的**本地 clone**，必须与上游 tag 配套（见第三节）。

---

## 三、升级上游锚点标准流程

1. 看 `patches/REGISTRY.md` 的「失效条件」列，判断新版本能否净减负或带来关键修复。
2. 跑 `sh tools/sync-upstream.sh <tag> --dry-run` 看补丁 apply 情况：
   - 仅行号漂移 → 在 `work/` 手工对齐后 `gen-patch.sh` 回写；
   - 上游已原生实现 → 删掉对应补丁、从 `patches/series` 移除并在 `REGISTRY.md` 标明取代版本。
3. **同步 `viva` 到与上游配套的提交**（否则缺新 API 会编译失败）。做法：取上游 tag 提交时间，在 viva 选该时间点之前的提交：
   ```sh
   D=$(git -C mirror show -s --format=%cI '<tag>^{}')
   git -C viva fetch origin
   git -C viva checkout "$(git -C viva rev-list -1 --before="$D" origin/main)"
   ```
   （例：v0.5.21 ↔ viva `09aa431`。缺它会报 `ui.EditorMenu` / `ScrollState.DragContent` / `PageConfig.OnClipboardError` 等未定义。）
4. 跑 `sh tools/check-seams.sh`（接缝数未超阈值）与 `sh tools/check-anchors.sh`（上游契约未变）。
5. 依次重编 Go 中继（`sh build.sh relay`）、WASM 工作台（`sh build.sh web` + bump `WEB_VERSION`）、HAP，并真机验证。

---

## 四、硬规则

1. **只钉接缝，不搬逻辑**：对上游既有文件的改动尽量 ≤3 行，新增逻辑一律外挂到新文件/新包。
2. **所有上游改动点必须带 `// OHOS-PATCH(<id>)`**（C 用 `//`、shell/json 用 `#`），供 `check-seams.sh` 对账与 `gen-patch.sh --hunks` 切分。
3. **补丁数只减不增**：新增一条必须在 `REGISTRY.md` 说明为什么不能外挂。当前删改既有行预算 **≤ 6**。
4. **不用 `git rebase` / `git subtree`**：上游高频迭代，补丁栈可精确定位每条失效原因。
5. **`go.sum` 不进补丁**；签名材料、真实 `hap/build-profile.json5` **绝不进入公开仓库**。

---

## 五、当前基线

| 项 | 值 |
|---|---|
| 应用显示名 / 包名 | **Motty** / `com.motty.ohos` |
| 上游锚点 | `t8y2/motty` **v0.5.21**（gitcode 镜像 `https://gitcode.com/t8y2/motty.git`） |
| 依赖 viva | `vivaui/viva` **09aa431**（与 v0.5.21 同期） |
| 后端形态 | Go `cmd/motty-relay` → `libmotty_relay.so`（NCP 原生子进程） |
| 前端形态 | `GOOS=js GOARCH=wasm` 工作台（`motty-full.wasm` + `full.html`） |
| `WEB_VERSION` | **v10**（`hap/entry/src/main/ets/common/backend.ets`） |
| 应用版本 | **0.5.21 / versionCode 521**（HAP 版本号与上游保持一致，只移植不加功能） |
| 状态 | 可构建、已真机验证；沉浸式三键、启动转圈、本地终端（粘贴/授权目录）、Agent 复制提示词等已迭代 |

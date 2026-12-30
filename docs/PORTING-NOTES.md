# Motty → HarmonyOS 移植笔记（平台坑、决策与复用资产）

本文件记录「为什么这么做」以及参考同类第三方鸿蒙移植项目得到的平台经验：


---

## 一、路线结论

**UI 层**：Motty 桌面用 Viva（自研 Go UI，Metal/Direct3D/Vulkan 原生绘制），**没有 OHOS 后端**，
ArkUI/ArkWeb 无法渲染它的帧 → 桌面 UI 不能直接上鸿蒙。
**可行路线**：用 motty 自带的**浏览器构建**（`GOOS=js GOARCH=wasm` 工作台 + `cmd/motty-relay` Go 中继），
ArkWeb 加载 WASM 工作台、中继提供后端服务。这正是同类项目移植跑通的「本机回环后端 + Web 前端」形态。

**后端层**：Go `motty-relay` 编成 c-shared `.so`，走 **NCP 原生子进程**
（`OH_Ability_StartNativeChildProcess("libmotty_relay.so:Main")`）被拉起。

---

## 二、必须吸取的 HarmonyOS 平台结论

1. **沙箱禁止 `execve` 自带 ELF**（BinSec 二进制管控，应用域 `EPERM`）。
   原生代码只能走：进程内 dlopen（仅 HAP `libs/`）或 NCP 原生子进程。→ 选 NCP。
2. **Go 官方无 `GOOS=ohos`**。同类项目已验证的参数：
   `GOOS=linux GOARCH=arm64 CGO_ENABLED=1` + OHOS clang + `go_ohos_overlay.py` 给 Go 运行时打两处补丁，否则 dlopen 直接失败：
   - musl 不认 dlopen 模块的 **initial-exec TLS** → 改 dynamic TLS（C 侧 `__thread`）；
   - musl 调 init_array 不传 **argc/argv**（R0/R1 是垃圾）→ 塞合法骨架。
   **本项目的 `tools/go_ohos_overlay.py` 与 `tools/ohos_ncp/` 即此资产（复用/改名自 同类项目）。**
3. **JIT/可执行内存默认禁用**。若走 ArkWeb 里跑 Go-WASM 工作台，需先验证 WASM 编译是否被
   `ohos.permission.kernel.ALLOW_WRITABLE_CODE_MEMORY` 受限 ACL 卡住（同类项目有实测文档
   `ohos-jit-permission.md`）。**这是本路线头号未决风险**（见下「待验 spike」）。
4. **ArkWeb HTTP/1.1 每源 6 连接池**。motty-relay 每会话一条 WebSocket 天然缓解，但同源并发 fetch 仍要留意。
5. **HAP 体积**：native 库可开 `properties.ohos.pack.compressLevel`（同类项目实测省 ~45%）；
   代价是安装时一次解压。WASM 体积较大，注意包体与首启解包耗时。
6. **应用偏好/密钥**：桌面用系统 secret store / 配置库 → 鸿蒙侧落 `filesDir`，密钥映射到
   keystore/preferences（同类项目用原生 Preferences）。
7. **自更新/托盘/全局快捷键/URL scheme**：桌面能力，鸿蒙 HAP 分发下要禁用或换等价物
   （motty 桌面会查 `dl.motty.page` 更新，鸿蒙版关闭）。

---

## 三、待验证 Spike（决定路线，优先于铺量开发）

| # | 问题 | 通过判据 | 现状 |
|---|---|---|---|
| S1 | Go relay 编成 OHOS c-shared `.so` 能否被 NCP 拉起 | `OH_Ability_StartNativeChildProcess` 成功，`curl 127.0.0.1:<port>/healthz` 得 `ok` | **构建+宿主冒烟已验证**（导出 `Main`/`mottyRelayMain`；宿主 `/healthz`=200）；**真机 NCP 拉起待验**（本机无 hdc 设备） |
| S2 | ArkWeb 里跑 Go-WASM 工作台是否需要 JIT 权限 | 无该权限也能加载/运行，或确认已拿到受限 ACL | **未验**（需真机） |
| S3 | `GOOS=linux` 下误编的桌面依赖能否编译/降级 | `h264.go`/`kerberos_linux.go`/`localshell` 在 OHOS 上能编译或已用 `ohos` 约束排除 | **编译已验证**：v0.5.15 用 OHOS clang 编 c-shared 通过（`hwmediacodec`/`purego`/`pty`/kerberos 均能编译）；运行时行为待真机验 |

> 构建/验证记录（2026-12-30，HarmonyOS PC + Harmonybrew + CLT 26.0.0.201）：
> - `tools/sync-upstream.sh v0.5.15` 成功；补丁 0001 干净重放、接缝 L3=1。
> - `tools/build-relay-cshared.sh` 产出 `libmotty_relay.so`（81.7MB），`llvm-nm` 可见 `Main`/`mottyRelayMain`。
> - `work/tools/build-web.sh` 产出 `motty-full.wasm`（103MB）/`.br`(19.6MB)/`.gz`。
> - `hvigorw assembleHap` 产出 `entry-default-unsigned.hap`（72.9MB）。
> - 宿主启动 relay 冒烟通过：`/healthz`、`/full.html`、wasm `.br` 协商均正常。

---

## 四、复用资产清单

| 资产 | 来源 | 在本项目的落点 |
|---|---|---|
| `go_ohos_overlay.py`（musl TLS + argc/argv + NCP 注入） | `同类项目/harmony/tools/` | `tools/go_ohos_overlay.py`（改名为 motty 符号） |
| Go c-shared 构建参数（`GOOS/GOARCH/CGO/CC/CGO_LDFLAGS`） | `同类项目/harmony/tools/build_agent_cshared.sh` | `tools/build-relay-cshared.sh` |
| NCP 入口 `Main` + TLS shim | `同类项目/harmony/tools/agent_ncp/` | `tools/ohos_ncp/`（改为启动 relay 而非 stdio agent） |
| 补丁栈工具链（`sync-upstream.sh`/`gen-patch.sh`/`check-seams.sh`/`check-anchors.sh`/`split-hunks.py`） | `同类项目/tools/` | `tools/`（改为 motty 锚点与阈值） |
| 宿主壳骨架（NAPI C++ + ArkTS `backend.ets` + `module.json5` + `hvigor` 配置） | `同类项目/hap/` | `hap/`（改为拉起 NCP 中继 + 加载 WASM 工作台） |
| HAP native 库压缩配置 | `同类项目/hap/hvigor/hvigor-config.json5` | `hap/hvigor/hvigor-config.json5` |
| 签名脚本范式 | `同类项目/tools/sign-hap.sh` | `tools/sign-hap.sh` |

---

## 五、与同类项目的关键差异备忘

- 同类项目用 **Rust**（cdylib）+ C++ NAPI 桥 `System.load` 直接 `DT_NEEDED` 链接；motty 用 **Go**（c-shared）+ NCP 子进程，**不链接**。
- 同类项目前端是 **Vue/JS**，产物可逐字节打补丁；motty 前端是 **Go/WASM**，桥接在浏览器 API 边界。
- 同类项目有「驱动商店/JDBC/JRE」等大量运行期下载面；motty 是 SSH 客户端，无此维度（但有 `motty-relay` 的多会话/远程桌面 WebSocket）。
- motty-relay 的 `-shell`（本地终端）在鸿蒙沙箱内是**可用**的（`/bin/sh` + PTY 实测可起）；
  但文件访问受沙箱/授权目录限制。`serveShell` 会把 cwd/HOME 指向可写目录（或用户授权的目录）并补好 `PATH/TERM`。

---

## 六、待细化（尚未定稿）

- 认证：宿主随机 `-token` + `/full.html?token=…`（脚本当前约定） vs relay 回环免认证补丁（0004）。
- WASM 首次加载与内存预算；是否走 brotli/gzip 预压缩产物（上游 `build-web.sh` 已产出 `.gz`/`.br`）。
- 多窗口 / 分屏 / 触控适配与软键盘：ArkWeb 输入法行为需真机验证。

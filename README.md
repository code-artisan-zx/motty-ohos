# motty-ohos — Motty 的 HarmonyOS / OpenHarmony 移植

把开源 SSH 客户端 [t8y2/motty](https://github.com/t8y2/motty)（Go + Viva）移植到 **HarmonyOS / OpenHarmony**（PC / 平板 / 横屏手机）。

> 本仓库只维护 **补丁栈（`patches/`）+ 鸿蒙宿主壳（`hap/`）+ Go 交叉构建/校验工具链（`tools/`）**，
> 不 fork 上游源码。每一条上游改动都是可审计的补丁，上游升级可精确重放。

- 上游项目：<https://github.com/t8y2/motty>
- 上游锚点：`v0.5.22`（见 `patches/series` 与 `MAINTENANCE.md`）
- **版本策略：HAP 版本号与上游保持一致（当前 `0.5.22`）；本仓库只做移植，不引入新功能。**
- 目标平台：HarmonyOS 6.0.2(22)（`arm64-v8a`）

## 移植思路

Viva 目前只支持 macOS/Windows/Linux，桌面 UI 无法原样上鸿蒙；但 motty 自带
「Go 中继（`motty-relay`）+ WASM 工作台」的浏览器构建，正好适配 ArkWeb：

| 层 | 在鸿蒙上的形态 |
|---|---|
| 后端 | **Go**（`cmd/motty-relay`）→ **NCP 原生子进程**（`libmotty_relay.so`） |
| 前端 | **`GOOS=js GOARCH=wasm`** 编出的 `motty-full.wasm` + `full.html`，由 ArkWeb 加载 |
| 宿主 | ArkTS + NAPI C++ 壳（拉起中继、加载工作台、窗口/剪贴板/文件等适配） |

## 架构

```text
┌──────────────────── HAP 进程（Motty / com.motty.ohos）────────────────────┐
│                                                                           │
│   ArkTS（Index.ets + backend.ets）                                        │
│      │  1. rawfile/webui.zip → filesDir/motty-webui/<WEB_VERSION>/         │
│      │  2. NAPI（libmottyshell.so）拉起 NCP 子进程                          │
│      ▼                                                                     │
│   libmottyshell.so（C++ NAPI 桥）                                         │
│      │  OH_Ability_StartNativeChildProcess("libmotty_relay.so:Main")       │
│      ▼                                                                     │
│   libmotty_relay.so（Go c-shared，NCP 原生子进程）                          │
│      └── motty-relay: HTTP + WebSocket，绑 127.0.0.1:38940                 │
│            ├── /healthz（就绪探测）                                        │
│            ├── /full.html /motty-full.wasm /wasm_exec.js（静态工作台）     │
│            ├── /session /desktop /forward /shell（WebSocket）              │
│            └── 状态落盘在 dataDir（config.db / known_hosts / history.db …）│
│                                                                           │
│   ArkWeb <Web src="http://127.0.0.1:<port>/full.html?token=…"> ────────────┘│
└───────────────────────────────────────────────────────────────────────────┘
```

### 为什么后端走 NCP 子进程

1. 鸿蒙 6 沙箱**禁止 `execve` 应用自带的 ELF**（BinSec 二进制管控），但支持
   `OH_Ability_StartNativeChildProcess`：由 appspawn 从 HAP 的 `libs/` `dlopen`
   一个 `.so` 并调用其导出的 `Main`。
2. motty-relay 已经是**独立 HTTP 服务**，天生适合作为子进程/被拉起，只需把 `main()`
   拆出可复用入口（补丁 0001），塞进一个 `Main` 壳即可；不必让它和 ArkTS 跑在同一个进程里。
3. Go 运行时自带线程/信号处理，放进应用进程风险高于隔离到 NCP 子进程。

## 仓库结构

```text
motty-ohos/
├── patches/                # 补丁栈：REGISTRY.md（唯一真源）+ series + 000x-*.patch
├── hap/                    # HarmonyOS 宿主壳（ArkTS + NAPI C++ + 资源）
│   ├── AppScope/           # 应用元数据、包名、图标
│   ├── build-profile.example.json5
│   └── entry/src/main/
│       ├── cpp/            # NAPI 桥 motty_bridge.cpp（拉起 NCP 中继）
│       ├── ets/            # EntryAbility / Index / backend / 宿主适配
│       └── resources/      # module.json5、字符串/颜色、图标等（webui.zip 构建时生成）
├── tools/                  # 上游同步 / 补丁生成 / 接缝审计 / Go-ohos 构建 / 打包签名
│   ├── go_ohos_overlay.py  # Go 运行时 musl 补丁 + NCP 入口注入
│   ├── ohos_ncp/           # Go NCP 入口（ohos_ncp.go + ohos_ncp_shim.c）
│   └── build-relay-cshared.sh
├── build.sh                # 一键构建入口（relay | web | hap | sign | install）
├── env-ohos.sh             # OHOS 交叉编译环境
├── git-motty.sh            # git 包装（安全目录）
└── docs/PORTING-NOTES.md   # 平台坑与决策记录
```

## 快速开始

前置：`go` / `node`（建议 harmonybrew）、HarmonyOS Command Line Tools（`hvigor`/SDK）；
`viva` 需要 clone 到本仓库的 `./viva`（`work/go.mod` 里 `replace github.com/vivaui/viva => ../viva`），
且版本要与上游配套（见 `MAINTENANCE.md` 第三节）。

```sh
# 0) 首次：建上游镜像（一次就好，之后由 sync-upstream 维护）
git clone --mirror https://gitcode.com/t8y2/motty.git mirror

# 1) 切上游锚点并重放补丁栈
sh tools/sync-upstream.sh v0.5.22

# 2) 接缝 / 契约审计
sh tools/check-seams.sh
sh tools/check-anchors.sh

# 3) 构建
. ./env-ohos.sh
sh build.sh relay        # Go 中继 → hap/entry/libs/arm64-v8a/libmotty_relay.so
sh build.sh web          # WASM 工作台 → rawfile/webui.zip（换 WASM 后要 bump WEB_VERSION）
sh build.sh hap          # 构建 HAP
sh build.sh sign         # 签名（需自备签名材料）
```

## 发布

- 安装包（HAP）通过 **GitHub Releases** 提供；仓库只放源码，**不提交** `libmotty_relay.so`、`webui.zip`、HAP 等构建产物。
- HAP 版本号与上游版本保持一致（当前 `0.5.22`）。

## 许可

Apache-2.0（与上游一致，见 `LICENSE`）。本仓库为社区**非官方**移植，与上游作者无隶属关系。

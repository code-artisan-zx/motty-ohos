# motty-ohos — Motty 的 HarmonyOS / OpenHarmony 原生移植（Viva）

把开源 SSH 客户端 [t8y2/motty](https://github.com/t8y2/motty) 的原生 Viva UI 直接移植到 HarmonyOS / OpenHarmony：
Go 侧（motty + Viva）编译为 `libvivaohos.so`，由 ArkTS 进程 `dlopen` 加载，Viva 的 `internal/platform/ohos` 后端把画布通过 Vulkan 渲染到 ArkUI `XComponent` 的 `OHNativeWindow`。

> **设备支持：仅适配 HarmonyOS PC（2in1）与平板（tablet），手机（phone）未适配。**
> `native/entry/src/main/module.json5` 的 `deviceTypes` 只有 `["tablet", "2in1"]`。
> 系统状态栏/托盘图标（`statusBarManager`）仅 PC/2in1 可用，平板没有该入口。

## 仓库结构

```text
motty-ohos/
├── native/                 # 鸿蒙宿主 HAP 工程（ArkTS + NAPI C++ + 图标）
│   ├── AppScope/           # 应用元数据（版本号与上游同步）
│   └── entry/src/main/
│       ├── cpp/            # viva_bridge.cpp（NAPI 桥：surface/输入/宿主能力）
│       ├── ets/            # EntryAbility / Index / Window / HostBridge
│       └── resources/      # module.json5、图标、状态栏图标等
├── patches/                # motty 上游补丁栈（REGISTRY.md + series + 0005-*.patch）
│   └── viva/               # viva 鸿蒙适配补丁栈（0001~0004）
├── tools/                  # 上游/viva 同步、overlay 注入、原生构建脚本
│   ├── sync-upstream.sh    # 拉取 motty 上游镜像并重放 patches/
│   ├── sync-viva.sh        # clone/切 viva 锚点并重放 patches/viva/
│   ├── go_ohos_overlay.py  # Go 运行时 musl 补丁 + 原生入口注入
│   ├── ohos_native/        # 原生 Go 入口（ohos_entry.go）与 TLS/日志垫片
│   └── build-motty-native.sh  # 编译 libvivaohos.so / HAP
├── env-ohos.sh             # OHOS NDK/SDK/CLT 环境变量（可选 source）
└── MAINTENANCE.md          # 补丁栈维护与上游升级流程
```

## 前置条件

- Go（见 `work/go.mod` 的版本要求）、Python 3、Git
- HarmonyOS Command Line Tools / SDK（API 26；`hvigor`、`hdc`）
- 签名：`native/build-profile.example.json5` 复制为 `native/build-profile.json5` 后按注释填写，或用 `devecocli signature generate` / DevEco Studio 生成（真实 `build-profile.json5` 已被 `.gitignore` 忽略，**不要提交**）

## 快速开始

```sh
# 0) 首次：建 motty 上游裸镜像（一次即可，后续由 sync-upstream.sh 维护）
git clone --mirror https://gitcode.com/t8y2/motty.git mirror

# 1) 切 motty 上游锚点（v0.5.25）并重放 motty 补丁栈
sh tools/sync-upstream.sh v0.5.25

# 2) 准备配套 viva（锚点 7b79a3e）并重放 viva 鸿蒙补丁栈
#    默认从 https://github.com/vivaui/viva.git 拉取；可用 MOTTY_VIVA_URL 指定镜像/本地路径
sh tools/sync-viva.sh

# 3) 构建（可选先 . ./env-ohos.sh 提供 NDK/hvigor 路径）
sh tools/build-motty-native.sh go    # → native/entry/libs/arm64-v8a/libvivaohos.so
sh tools/build-motty-native.sh hap   # → native/entry/build/default/outputs/default/entry-default-signed.hap

# 4) 安装到设备（com.motty.ohos）
hdc install -r native/entry/build/default/outputs/default/entry-default-signed.hap
hdc shell aa start -a EntryAbility -b com.motty.ohos
```

`tools/build-motty-native.sh` 也接受 `all`（go + hap）。

## 补丁栈与上游同步

- **motty 上游**：`patches/series` + `patches/0005-ohos-single-instance-path.patch`（目前已缩到 1 条补丁；其余逻辑都在 `native/` 与 `tools/ohos_native/`）。
- **viva 上游**：`patches/viva/series` + `patches/viva/0001~0004*.patch`（平台排除、`internal/platform/ohos` 后端、`app` 接线、spike 壳）。
- 两者都不入库存源码，而是由脚本按锚点重建；细节与升级流程见 `MAINTENANCE.md`、`patches/REGISTRY.md`、`patches/viva/REGISTRY.md`。

## 版本策略

- HAP 版本号与上游 motty 保持一致：当前 **`0.5.25` / versionCode `525`**（`native/AppScope/app.json5`）。
- 本仓库只做移植，不引入上游没有的功能。

## 许可

Apache-2.0（与上游一致，见 `LICENSE`）。本仓库为社区**非官方**移植，与上游作者无隶属关系。

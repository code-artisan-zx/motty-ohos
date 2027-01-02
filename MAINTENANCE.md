# motty-ohos 维护手册（原生 Viva 版）

本仓库只发布**原生 Viva 路线**：`native/`（鸿蒙宿主）+ `patches/`（motty 上游补丁）+ `patches/viva/`（viva 鸿蒙适配补丁）+ `tools/`。
`mirror/`、`work/`、`viva/` 均被 `.gitignore` 忽略，由脚本按锚点重建。

## 目录职责

| 路径 | 说明 |
|---|---|
| `mirror/` | motty 上游裸镜像（gitcode `https://gitcode.com/t8y2/motty.git`）；仅 `sync-upstream.sh` 使用 |
| `work/` | motty 源码工作树（上游锚点 + `patches/` 补丁栈），不入库 |
| `viva/` | viva 源码工作树（viva 锚点 + `patches/viva/` 补丁栈），不入库 |
| `patches/` | motty 上游补丁栈：`REGISTRY.md`、`series`、`0005-ohos-single-instance-path.patch` |
| `patches/viva/` | viva 鸿蒙适配补丁栈：`REGISTRY.md`、`series`、`0001~0004*.patch` |
| `tools/` | `sync-upstream.sh`、`sync-viva.sh`、`go_ohos_overlay.py`、`ohos_native/`、`build-motty-native.sh`、`gen-patch.sh`、`check-seams.sh` |
| `native/` | 鸿蒙 HAP 宿主工程（ArkTS + NAPI C++）；`build-profile.json5` 本地签名配置不入库 |
| `env-ohos.sh` | OHOS NDK/SDK/hvigor 环境变量（可选） |

## 日常构建

```sh
sh tools/build-motty-native.sh go     # libvivaohos.so
sh tools/build-motty-native.sh hap    # HAP
sh tools/build-motty-native.sh all
```

- 原生入口 `tools/ohos_native/ohos_entry.go` 与 `tls_shim.c` 由 `go_ohos_overlay.py --inject-native` 以 overlay 虚拟注入 `work/cmd/motty`，不写进上游源码树。
- `native/build-profile.json5` 含本地签名信息，已被忽略；首次需从 `native/build-profile.example.json5` 复制或重新生成签名。

## 升级 motty 上游锚点

1. 看 `patches/REGISTRY.md` 的「失效条件」，判断新版本对补丁的影响。
2. 先试算再切换：
   ```sh
   sh tools/sync-upstream.sh v0.5.XX --dry-run
   sh tools/sync-upstream.sh v0.5.25
   ```
   - 冲突时在 `work/` 手工对齐后 `sh tools/gen-patch.sh <name> <paths...>` 回写补丁；
   - 上游已原生实现则删补丁并在 `REGISTRY.md` 标注取代版本。
3. 更新 viva 锚点（见下节），再跑 `sh tools/check-seams.sh`（L3 阈值 ≤6）。
4. 同步修改版本号（`native/AppScope/app.json5`、README/MAINTENANCE 基线）。
5. 重新构建 `go` + `hap` 并真机验证（PC/2in1 与平板）。

## 升级 viva 锚点

1. 取上游 tag 时间点前最近的 viva 提交（当前 v0.5.25 ↔ `7b79a3e`）。
2. 更新 `tools/sync-viva.sh` 的 `VIVA_ANCHOR`，运行 `sh tools/sync-viva.sh`。
3. 冲突时在 `viva/` 手工解决，再用 `git -C viva diff <paths>` 回写 `patches/viva/<name>.patch`。

## 补丁规则

1. 只钉接缝，不搬逻辑；新增逻辑放 `native/`、`tools/ohos_native/` 或 viva 补丁栈。
2. 对 motty 上游的改动点加 `// OHOS-PATCH(<id>)`，供 `tools/check-seams.sh` 对账。
3. 补丁数只减不增；新增需在对应 `REGISTRY.md` 说明不能外挂的原因。
4. `go.mod`/`go.sum`、签名材料、`native/build-profile.json5`、构建产物不入库。

## 当前基线

| 项 | 值 |
|---|---|
| 应用显示名 / 包名 | **Motty** / `com.motty.ohos` |
| motty 上游锚点 | `t8y2/motty` **v0.5.25** |
| viva 上游锚点 | `vivaui/viva` **7b79a3e** |
| 应用版本 | **0.5.25 / versionCode 525** |
| 构建产物 | `native/entry/libs/arm64-v8a/libvivaohos.so`、`native/entry/build/.../*.hap` |
| 支持设备 | HarmonyOS PC（2in1）、平板（tablet）；**手机未适配** |
| 状态栏托盘 | 仅 PC/2in1（`statusBarManager`）；平板无此入口 |

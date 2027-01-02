# motty 上游补丁注册表（仅原生 Viva 路线）

本仓库只发布 **原生 Viva 版**鸿蒙移植；Motty 上游源码不 fork，全部改动通过本目录的补丁栈维护。
（早期 ArkWeb/relay 路线的 0001/0003 补丁已随该路线移除；viva 侧补丁见 `patches/viva/REGISTRY.md`。）

## 总表

| id | 名称 | 目的 | 上游接缝 | 上游改动行数 | 最后验证 | 失效条件 |
|---|---|---|---|---|---|---|
| 0005 | ohos-single-instance-path | 鸿蒙应用沙箱禁止 `readdir("/")`，单实例 claim 的 `canonicalPathWith` 会因此失败；检测到鸿蒙宿主环境（`VIVA_OHOS_RUNTIME`，由原生入口设置）时直接返回 cleaned 绝对路径 | `cmd/motty/launch.go` 的 `canonicalPathWith`（纯追加 6 行判断） | 0 行删除 | **v0.5.25 ✓ 原生真机启动** | 上游提供可替换的路径规范化钩子，或 OHOS 支持 `readdir("/")` |
| 0006 | ohos-login-setting-toast | 设置页没有底部状态栏，`开机自启` 修改失败时只写 `state.status` 会静默；改为同时 `showActionError` 弹 Toast，告知用户去系统设置开启 | `internal/workbench/launch.go` 的 `clickLaunchSettings`（纯追加 4 行） | 0 行删除 | **v0.5.25 ✓ 原生真机验证** | 上游设置页能显示 `state.status` 或原生支持开机自启开关 |

## 硬规则

1. 补丁只钉接缝，不搬逻辑；新增逻辑放 `native/`、`tools/ohos_native/` 或 viva 补丁栈。
2. 每个上游改动点必须带 `OHOS-PATCH(<id>)` 标记（`check-seams.sh` 对账）。
3. 补丁数只允许减，不允许增；新增需在本表说明为什么不能外挂。
4. `mirror/`、`work/`、`viva/` 不入库，均可由脚本重建。

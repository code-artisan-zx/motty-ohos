# viva 鸿蒙适配补丁注册表

viva 上游锚点：`vivaui/viva` **7b79a3e**（与 motty v0.5.25 同期）。
由 `sh tools/sync-viva.sh` 自动 clone/切锚点/应用本目录补丁；`viva/` 本身不入库。

| id | 名称 | 目的 | 涉及文件 |
|---|---|---|---|
| 0001 | ohos-platform-excludes | 新增 `PlatformHarmonyOS` 枚举；给 `app/*_linux.go` 加 `!ohos` 构建约束；`internal/instance/claim_unix.go` 支持鸿蒙宿主 `VIVA_OHOS_RUNTIME` 作为单实例 claim 目录；`internal/autostart/files.go` 加 `!ohos`、`app/launch.go` 兼容沙箱内取不到可执行路径 | 14 个既有文件（纯约束/小改） |
| 0002 | ohos-native-backend | `internal/platform/ohos` 全新后端（Vulkan 呈现、CPU 光栅、文本/字体回退、输入/IME、多窗口、剪贴板、无障碍、状态栏托盘、宿主 host-call）、`internal/autostart/ohos.go` 开机自启状态查询与 `ohoshost` 导出层 | 新增目录：`internal/platform/ohos/`（20 文件）、`ohoshost/ohoshost.go` |
| 0003 | ohos-app-wiring | `app` 层鸿蒙接线：`backend_ohos.go`、`platform_ohos.go`、`system_ohos.go` | 3 个新增文件 |
| 0004 | ohos-spike | 最小验证壳 `cmd/viva-ohos-spike`（渲染/输入/文本 spike，可选，不参与 motty 构建） | 3 个新增文件 |

更新 viva 锚点时：修改 `tools/sync-viva.sh` 的 `VIVA_ANCHOR`，重新 `sync-viva.sh` 重放；冲突时在 `viva/` 手工对齐后重新生成对应补丁。

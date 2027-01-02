// libvivashell.so —— 鸿蒙侧 NAPI 入口：把 XComponent 的 surfaceId 换成
// OHNativeWindow，交给随包 Go 库（libvivaohos.so，Vulkan 清屏渲染）。

/**
 * 在给定 surface 上启动 Viva/Vulkan 渲染。
 *
 * @param surfaceId XComponent 的 surfaceId（XComponentController 回调里给的那个字符串）
 * @param width     目标 surface 宽度（px）
 * @param height    目标 surface 高度（px）
 * @returns 0 成功；非 0 为 Go 侧失败码（详情见 lastError()）
 * @throws surface 拿不到 / Go 库加载失败时抛 Error
 */
export const start: (surfaceId: string, width: number, height: number) => number;

/** 停止渲染并释放 OHNativeWindow。返回 Go 侧 rc（0 成功）。 */
export const stop: () => number;

/**
 * 转发输入事件到 Go 侧渲染循环。
 *
 * @param x    窗口内 X 像素坐标（ArkTS 侧 vp2px 之后）
 * @param y    窗口内 Y 像素坐标
 * @param kind 0 = down，1 = move，2 = up
 */
export const pointer: (x: number, y: number, kind: number) => void;

/** Go 侧最近一次计时汇总（每 60 帧更新一行，诊断用）。 */
export const stats: () => string;

/** Go 侧最后一次错误信息。 */
export const lastError: () => string;

/** 状态栏图标左键点击。 */
export const statusBarClick: () => void;

/** 主窗口最小化状态变化（含从任务栏/图标还原）。 */
export const setMinimized: (minimized: number) => void;

/** 状态栏右键菜单项点击（menuCode）。 */
export const statusBarMenu: (code: string) => void;

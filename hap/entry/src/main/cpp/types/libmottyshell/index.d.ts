// libmottyshell.so —— 鸿蒙侧 NAPI 入口：把 Go 中继（libmotty_relay.so）作为
// NCP 原生子进程拉起，并把回环端口交回 ArkTS。

/** 与 Go/NCP 侧一致的 ABI 版本号。 */
export const abiVersion: () => number;

/**
 * 拉起 motty-relay 子进程（NCP）。
 *
 * @param dataDir   必填。中继状态根目录（config.db / known_hosts / history.db）。
 * @param staticDir WASM 工作台目录（含 full.html / motty-full.wasm / wasm_exec.js）。
 * @param port      期望监听的回环端口（建议固定端口以保证 origin 稳定）。
 * @param token     访问令牌（relay 以 -token 校验；为空则不传）。
 * @returns 实际使用的端口。
 * @throws 拉起失败时抛 Error。
 */
export const startRelay: (dataDir: string, staticDir: string, port: number, token: string) => number;

/** 终止 motty-relay 子进程，返回系统调用 rc（0 成功）。 */
export const stopRelay: () => number;

/** 当前子进程 pid；未启动为 0。 */
export const pid: () => number;

/** 最后一次错误信息；没有则为空串。 */
export const lastError: () => string;

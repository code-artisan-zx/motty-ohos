/*
 * motty-relay 的 NCP 入口与参数契约。
 *
 * 父进程（libmottyshell.so）→ 子进程（libmotty_relay.so:Main）的约定：
 *   1. entry 字符串固定为 "libmotty_relay.so:Main"（系统按 <库名>:<函数> 解析）。
 *   2. entry_params 是一行标准 flag 串（空格分隔），Go 侧用 strings.Fields 拆后
 *      交给补丁 0001 抽出的 runRelay(args []string)。例如：
 *         -listen 127.0.0.1:38940 -data /…/files/motty -static /…/motty-webui/v1 -shell=false -token <hex>
 *   3. motty-relay 自己监听回环 TCP 提供 HTTP/WS，**不需要** fdList/socketpair。
 *
 * 常量（ABI 版本）改这里必须同步 Go 侧与 ArkTS 侧。
 */
#ifndef MOTTY_RELAY_ENTRY_H
#define MOTTY_RELAY_ENTRY_H

#define MOTTY_OHOS_ABI_VERSION 1

/* 子进程入口 */
#define MOTTY_RELAY_ENTRY "libmotty_relay.so:Main"

/* 与 ArkTS 约定的固定回环端口组（保证 origin 稳定 → 设置可持久化） */
#define MOTTY_RELAY_PORT_0 38940
#define MOTTY_RELAY_PORT_1 38941
#define MOTTY_RELAY_PORT_2 38942

#endif /* MOTTY_RELAY_ENTRY_H */

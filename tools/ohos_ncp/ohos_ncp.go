//go:build ohos_ncp

// OHOS native child process 版本的 motty-relay 入口（仅 -tags ohos_ncp 参与编译）。
//
// 子进程由 appspawn 以应用身份创建，入口 `Main` 由 ohos_ncp_shim.c 提供。
// 与同类项目的 stdio agent 不同：motty-relay 是一个 HTTP/WebSocket 服务，**不需要**
// socketpair/dup2 —— 它自己监听 127.0.0.1:<port>。所以这里只需要把 NCP 的
// entry_params（一行 flag 串）解析出来，交给补丁 0001 抽出的 runRelay(args)。
//
// 约定 entry_params（父 NAPI 桥传入），空格分隔，例如：
//   -listen 127.0.0.1:38940 -data /…/files/motty -static /…/motty-webui/v1 -shell=false -token <s>
package main

/*
#include <stdbool.h>
#include <stdlib.h>
*/
import "C"

import "strings"

// stripQuotes 容忍参数外层被 C 侧多包了一层引号（entry_params 是空白分隔的
// flag 串，不是 shell 命令；若不剥掉引号，-data 会带引号导致路径非法）。
func stripQuotes(s string) string {
	if len(s) >= 2 {
		if (s[0] == '"' && s[len(s)-1] == '"') || (s[0] == '\'' && s[len(s)-1] == '\'') {
			return s[1 : len(s)-1]
		}
	}
	return s
}

//export mottyRelayMain
func mottyRelayMain(params *C.char) {
	s := ""
	if params != nil {
		s = C.GoString(params)
	}
	raw := strings.Fields(s)
	args := make([]string, 0, len(raw))
	for _, f := range raw {
		args = append(args, stripQuotes(f))
	}
	// runRelay 由补丁 0001 在上游 cmd/motty-relay 里提供。
	runRelay(args)
}

/*
 * motty 原生 Viva 版（libvivaohos.so）在 musl 上的 C 侧垫片：
 *   1) mottyLoadG / mottySaveG：Go 运行时 runtime/tls_arm64.s 被 overlay 改成
 *      调这两个函数，用 C 的 __thread 走动态 TLS，避免 dlopen 时 initial-exec
 *      TLS 解析失败。
 *   2) vivaLogInfo / vivaLogError / vivaSetLogSink：Go 日志经 C++ NAPI 桥
 *      的 sink 转到 hilog；没有 sink 时退回 stderr。
 */
#include <stdio.h>

static __thread void *motty_go_g;

void *mottyLoadG(void) { return motty_go_g; }
void mottySaveG(void *g) { motty_go_g = g; }

typedef void (*viva_log_sink_t)(int level, const char *msg);

static viva_log_sink_t viva_sink;

void vivaSetLogSink(void *fn) { viva_sink = (viva_log_sink_t)fn; }

static void viva_emit(int level, const char *msg)
{
    if (viva_sink != NULL) {
        viva_sink(level, msg);
        return;
    }
    fprintf(stderr, "[viva-ohos] %s\n", msg);
    fflush(stderr);
}

void vivaLogInfo(const char *msg) { viva_emit(4, msg); }
void vivaLogError(const char *msg) { viva_emit(6, msg); }

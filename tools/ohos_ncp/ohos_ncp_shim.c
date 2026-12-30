//go:build ohos_ncp

/*
 * OHOS native child process 的入口函数（motty-relay 版）。
 *
 * 入口签名由系统固定为 `void Main(NativeChildProcess_Args args)`；子进程由
 * appspawn 通过 dlopen 加载 HAP libs/ 下的本 .so（不经过 execve，因此不需要
 * 执行位、也不需要代码签名身份）。
 *
 * 与同类项目的 agent（stdio JSON-RPC 走 socketpair）不同：motty-relay 自己监听
 * 127.0.0.1:<port> 提供 HTTP/WS，因此这里【不需要】dup2 fd，只需要把
 * entry_params 原样交给 Go 侧的 mottyRelayMain()。
 */
#include <stdbool.h>
#include <AbilityKit/native_child_process.h>
#include <fcntl.h>
#include <string.h>
#include <unistd.h>

/* 由 ohos_ncp.go 用 //export 导出 */
extern void mottyRelayMain(char *params);

/*
 * 运行时 g 的按线程存储（Go 运行时补丁用，与同类项目同源）。
 *
 * Linux/arm64 的 Go 运行时把 g 存在 TLS 里（initial-exec 模型），而 musl 只给
 * dlopen 进来的模块分配动态 TLS，解析不了 IE 重定位，dlopen 会直接失败：
 *   Error relocating libX.so: initial-exec TLS resolves to dynamic definition
 * 所以 Go 运行时的 load_g/save_g 被补丁改成调这两个函数（见
 * tools/go_ohos_overlay.py），这里用 C 的 __thread 走动态 TLS。
 */
static __thread void *motty_go_g;

void *mottyLoadG(void)
{
    return motty_go_g;
}

void mottySaveG(void *g)
{
    motty_go_g = g;
}

static int find_named_fd(NativeChildProcess_Args args, const char *name)
{
    for (NativeChildProcess_Fd *f = args.fdList.head; f != NULL; f = f->next) {
        if (f->fdName != NULL && strcmp(f->fdName, name) == 0) {
            return f->fd;
        }
    }
    return -1;
}

__attribute__((visibility("default")))
void Main(NativeChildProcess_Args args)
{
    /* 父进程通过 fdList 传了一个 "err" fd：把它 dup2 到 stdout/stderr，让
     * Go 的 log.* 落到 dataDir/relay-child.log，便于定位启动失败。 */
    int err_fd = find_named_fd(args, "err");
    if (err_fd < 0) {
        err_fd = find_named_fd(args, "stderr");
    }
    if (err_fd >= 0) {
        (void)dup2(err_fd, 2);
        (void)dup2(err_fd, 1);
        if (err_fd > 2) {
            (void)close(err_fd);
        }
    }
    {
        const char *banner = "[motty-relay] child Main entered\n";
        (void)!write(2, banner, strlen(banner));
    }
    mottyRelayMain(args.entryParams);
}

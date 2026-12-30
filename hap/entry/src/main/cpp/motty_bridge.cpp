// motty-ohos · NAPI 桥（ArkTS <-> Go 中继 NCP 子进程）
//
// 这一层只做三件事：
//   1. 把 ArkTS 传来的 dataDir/staticDir/port/token 拼成 entry_params flag 串；
//   2. 调 OH_Ability_StartNativeChildProcess 拉起 libmotty_relay.so:Main；
//   3. 返回端口 / pid，并提供 stop（KillChildProcess）与状态查询。
//
// 为什么是 NCP 子进程而不是进程内 dlopen：
//   - 鸿蒙 6 沙箱禁止 execve 应用自带 ELF（BinSec）；原生代码只能走 NCP 或
//     进程内 dlopen。motty-relay 是完整 Go HTTP 服务，隔离到 NCP 子进程更稳，
//     且同类项目已用 Go 在 NCP 这条路跑通 16 个 agent 驱动。
//
// 与同类项目桥的区别：同类项目 是 Rust cdylib 直接 DT_NEEDED 链接进 NAPI 模块；motty 的
// Go 中继**不链接**进来，而是作为 appspawn 管理的子进程被拉起，所以 CMake 里
// 链接的是系统库 libchild_process，而不是一个随包 .so。

#include <napi/native_api.h>
#include <hilog/log.h>
#include <AbilityKit/native_child_process.h>

#include <cstdint>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <string>

#include <fcntl.h>
#include <unistd.h>

#include "motty_relay_entry.h"

namespace {

constexpr uint32_t kLogDomain = 0xD0B1;
constexpr const char *kTag = "MOTTY-OHOS";

#define LOGI(...) ((void)OH_LOG_Print(LOG_APP, LOG_INFO, kLogDomain, kTag, __VA_ARGS__))
#define LOGW(...) ((void)OH_LOG_Print(LOG_APP, LOG_WARN, kLogDomain, kTag, __VA_ARGS__))
#define LOGE(...) ((void)OH_LOG_Print(LOG_APP, LOG_ERROR, kLogDomain, kTag, __VA_ARGS__))

std::mutex g_mutex;
int32_t g_relay_pid = 0;
std::string g_last_error;

std::string ReadString(napi_env env, napi_value value) {
    if (value == nullptr) return {};
    napi_valuetype type = napi_undefined;
    if (napi_typeof(env, value, &type) != napi_ok || type != napi_string) return {};
    size_t length = 0;
    if (napi_get_value_string_utf8(env, value, nullptr, 0, &length) != napi_ok) return {};
    std::string buffer(length + 1, '\0');
    size_t written = 0;
    if (napi_get_value_string_utf8(env, value, buffer.data(), length + 1, &written) != napi_ok) {
        return {};
    }
    buffer.resize(written);
    return buffer;
}

int32_t ReadInt(napi_env env, napi_value value, int32_t fallback) {
    if (value == nullptr) return fallback;
    napi_valuetype type = napi_undefined;
    if (napi_typeof(env, value, &type) != napi_ok || type != napi_number) return fallback;
    int32_t out = fallback;
    if (napi_get_value_int32(env, value, &out) != napi_ok) return fallback;
    return out;
}

void SetLastError(const std::string &msg) {
    std::lock_guard<std::mutex> lock(g_mutex);
    g_last_error = msg;
}

napi_value AbiVersion(napi_env env, napi_callback_info /*info*/) {
    napi_value result = nullptr;
    napi_create_int32(env, MOTTY_OHOS_ABI_VERSION, &result);
    return result;
}

/*
 * startRelay(dataDir, staticDir, port, token) -> number（实际使用的端口）
 *
 * 同步返回：拉起子进程只是一次系统调用，真正的「是否就绪」由 ArkTS 侧探测
 * http://127.0.0.1:<port>/healthz 完成（见 backend.ets）。失败时抛 Error。
 */
napi_value StartRelay(napi_env env, napi_callback_info info) {
    size_t argc = 4;
    napi_value args[4] = {nullptr, nullptr, nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    std::string data_dir = ReadString(env, argc > 0 ? args[0] : nullptr);
    std::string static_dir = ReadString(env, argc > 1 ? args[1] : nullptr);
    int32_t port = ReadInt(env, argc > 2 ? args[2] : nullptr, 0);
    std::string token = ReadString(env, argc > 3 ? args[3] : nullptr);

    if (data_dir.empty()) {
        napi_throw_type_error(env, nullptr, "startRelay(dataDir, staticDir, port, token)：dataDir 不能为空");
        return nullptr;
    }
    if (port <= 0 || port > 65535) {
        port = MOTTY_RELAY_PORT_0;
    }
    {
        std::lock_guard<std::mutex> lock(g_mutex);
        if (g_relay_pid > 0) {
            // 已启动：直接返回当前端口（幂等）
            napi_value result = nullptr;
            napi_create_int32(env, port, &result);
            return result;
        }
    }

    // entry_params：一行标准 flag 串（空格分隔）。
    // ⚠️ 不能给路径加引号：Go 侧用 strings.Fields 按空白切分、不做 shell 解析，
    //    引号会被当成路径的一部分 → -data 变成 "\"/data/…\"" → MkdirAll 失败 → 子进程直接退出。
    //    filesDir 路径不含空格，直接拼接即可。
    // -shell=true：本地终端实测可用（鸿蒙沙箱里 /bin/sh 与 PTY 都能起；曾误判为不可用）。
    // relay 的 serveShell 会把 cwd/HOME 设为可写目录并补好 PATH/TERM。
    std::string params = "-listen 127.0.0.1:" + std::to_string(port);
    params += " -data " + data_dir;
    if (!static_dir.empty()) {
        params += " -static " + static_dir;
    }
    params += " -shell=true";
    if (!token.empty()) {
        params += " -token " + token;
    }

    // 构造 NCP 参数：entry_params + 一个 err fd（把 Go 子进程 stderr 重定向到
    // dataDir/relay-child.log，便于定位启动失败；Go 的 log.* 都写 stderr）。
    char params_buf[4096];
    std::snprintf(params_buf, sizeof params_buf, "%s", params.c_str());

    std::string log_path = data_dir + "/relay-child.log";
    int log_fd = ::open(log_path.c_str(), O_CREAT | O_WRONLY | O_APPEND, 0600);
    NativeChildProcess_Fd err_fd;
    std::memset(&err_fd, 0, sizeof err_fd);
    err_fd.fdName = const_cast<char *>("err");
    err_fd.fd = (log_fd >= 0) ? log_fd : -1;
    err_fd.next = nullptr;

    NativeChildProcess_Args ncp_args;
    std::memset(&ncp_args, 0, sizeof ncp_args);
    ncp_args.entryParams = params_buf;
    ncp_args.fdList.head = (log_fd >= 0) ? &err_fd : nullptr;

    NativeChildProcess_Options options;
    std::memset(&options, 0, sizeof options);

    int32_t pid = 0;
    int32_t rc = OH_Ability_StartNativeChildProcess(
        MOTTY_RELAY_ENTRY, ncp_args, options, &pid);
    if (log_fd >= 0) {
        ::close(log_fd);
    }
    if (rc != 0) {
        std::string msg = "OH_Ability_StartNativeChildProcess(" + std::string(MOTTY_RELAY_ENTRY) +
                          ") 失败，rc=" + std::to_string(rc);
        LOGE("%{public}s", msg.c_str());
        SetLastError(msg);
        napi_throw_error(env, nullptr, msg.c_str());
        return nullptr;
    }

    {
        std::lock_guard<std::mutex> lock(g_mutex);
        g_relay_pid = pid;
    }
    LOGI("motty-relay 子进程已拉起，pid=%{public}d，端口=%{public}d", pid, port);
    LOGI("entry_params=%{public}s", params.c_str());

    napi_value result = nullptr;
    napi_create_int32(env, port, &result);
    return result;
}

napi_value StopRelay(napi_env env, napi_callback_info /*info*/) {
    int32_t pid = 0;
    {
        std::lock_guard<std::mutex> lock(g_mutex);
        pid = g_relay_pid;
        g_relay_pid = 0;
    }
    int32_t rc = 0;
    if (pid > 0) {
        rc = OH_Ability_KillChildProcess(pid);
        LOGI("已请求终止 motty-relay pid=%{public}d，rc=%{public}d", pid, rc);
    }
    napi_value result = nullptr;
    napi_create_int32(env, rc, &result);
    return result;
}

napi_value Pid(napi_env env, napi_callback_info /*info*/) {
    int32_t pid = 0;
    {
        std::lock_guard<std::mutex> lock(g_mutex);
        pid = g_relay_pid;
    }
    napi_value result = nullptr;
    napi_create_int32(env, pid, &result);
    return result;
}

napi_value LastError(napi_env env, napi_callback_info /*info*/) {
    std::string err;
    {
        std::lock_guard<std::mutex> lock(g_mutex);
        err = g_last_error;
    }
    napi_value result = nullptr;
    napi_create_string_utf8(env, err.c_str(), NAPI_AUTO_LENGTH, &result);
    return result;
}

}  // namespace

static napi_value Init(napi_env env, napi_value exports) {
    LOGI("libmottyshell 加载完成，NCP relay ABI v%{public}d", MOTTY_OHOS_ABI_VERSION);
    napi_property_descriptor desc[] = {
        {"abiVersion", nullptr, AbiVersion, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"startRelay", nullptr, StartRelay, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"stopRelay", nullptr, StopRelay, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"pid", nullptr, Pid, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"lastError", nullptr, LastError, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
    return exports;
}

static napi_module gModule = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = Init,
    .nm_modname = "libmottyshell",
    .nm_priv = nullptr,
    .reserved = {nullptr},
};

extern "C" __attribute__((constructor)) void RegisterMottyShell(void) {
    napi_module_register(&gModule);
}

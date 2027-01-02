// viva-ohos spike · NAPI 桥（ArkTS → Go c-shared）
//
// 只做三件事：
//   1. 把 ArkTS 传来的 surfaceId 换成 OHNativeWindow（ArkUI 的 surface 句柄）；
//   2. dlopen 随 HAP 打包的 libvivaohos.so（Go c-shared），把 OHNativeWindow
//      指针交给它，Go 侧在 Vulkan 上开 swapchain 并持续清屏；
//   3. 把 Go 侧的日志转进 hilog（Go 不直接依赖 hilog，这样主机探针里也能 dlopen）。
//
// 这是整条路线里最关键的一次「接线」：Go 运行时进 ArkTS 应用进程。
#include <napi/native_api.h>
#include <hilog/log.h>
#include <native_window/external_window.h>
#include <arkui/native_interface.h>
#include <arkui/native_node.h>
#include <arkui/native_node_napi.h>
#include <arkui/native_interface_accessibility.h>

#include <dlfcn.h>

#include <chrono>
#include <condition_variable>
#include <deque>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>

namespace {

constexpr uint32_t kLogDomain = 0xE0B1;
constexpr const char *kTag = "VIVA-OHOS";

using StartFn = int32_t (*)(uintptr_t window, int32_t width, int32_t height);
using StopFn = int32_t (*)(void);
using LastErrFn = char *(*)(void);
using SetLogSinkFn = void (*)(void *fn);
using PointerFn = void (*)(int32_t x, int32_t y, int32_t kind);
using PointerExFn = void (*)(double x, double y, int32_t kind, int32_t button, int32_t device, int32_t mods,
                             int32_t pointer_id, double screen_x, double screen_y, int32_t window_id);
using KeyFn = void (*)(int32_t pressed, int32_t key_code, int32_t mods, int32_t unicode, int32_t caps_lock,
                       int32_t num_lock, int32_t scroll_lock, int32_t window_id);
using ScrollFn = void (*)(double x, double y, double dx, double dy, int32_t mods, int32_t precise, int32_t phase, int32_t window_id);
using ResizeFn = void (*)(int32_t width, int32_t height, int32_t window_id);
using WindowSurfaceFn = void (*)(int32_t window_id, uintptr_t window, int32_t width, int32_t height);
using WindowClosedFn = void (*)(int32_t window_id);
using SetScaleFn = void (*)(double scale);
using TextInputMetaFn = char *(*)(int32_t window_id);
using TextInputValueFn = char *(*)(int32_t window_id);
using TextInputEventFn = void (*)(int32_t kind, char *value, int32_t sel_start, int32_t sel_end, char *preview, int32_t preview_offset, int32_t window_id);
using SetWindowActionSinkFn = void (*)(void *fn);
using SetMaximizedFn = void (*)(int32_t maximized);
using SetMinimizedFn = void (*)(int32_t minimized);
using SetHostCallSinkFn = void (*)(void *fn);
using SetAppearanceFn = void (*)(int32_t dark);
using A11yCountFn = int32_t (*)(void);
using A11yIndexFn = int32_t (*)(int32_t index);
using A11yIDFn = uint64_t (*)(int32_t index);
using A11yTextFn = char *(*)(int32_t index, int32_t kind);
using A11yFindTextFn = int32_t (*)(char *text, int32_t start);
using A11yCoordFn = double (*)(int32_t index);
using A11yNextFocusFn = int32_t (*)(int32_t index, int32_t forward);
using A11yIndexOfIDFn = int32_t (*)(uint64_t id);
using A11yFocusedFn = int32_t (*)(void);
using A11yActionFn = int32_t (*)(uint64_t id, int32_t action, double number, char *text, int32_t start, int32_t end);
using StatsFn = char *(*)(void);
using StatusBarClickFn = void (*)(void);
using StatusBarMenuFn = void (*)(char *code);

struct GoLib {
    void *handle = nullptr;
    StartFn start = nullptr;
    StopFn stop = nullptr;
    LastErrFn last_error = nullptr;
    SetLogSinkFn set_log_sink = nullptr;
    PointerFn pointer = nullptr;
    PointerExFn pointer_ex = nullptr;
    KeyFn key = nullptr;
    ScrollFn scroll = nullptr;
    ResizeFn resize = nullptr;
    WindowSurfaceFn window_surface = nullptr;
    WindowClosedFn window_closed = nullptr;
    SetScaleFn set_scale = nullptr;
    TextInputMetaFn text_meta = nullptr;
    TextInputValueFn text_value = nullptr;
    TextInputEventFn text_event = nullptr;
    SetWindowActionSinkFn set_window_sink = nullptr;
    SetMaximizedFn set_maximized = nullptr;
    SetMinimizedFn set_minimized = nullptr;
    SetHostCallSinkFn set_host_call_sink = nullptr;
    SetAppearanceFn set_appearance = nullptr;
    A11yCountFn a11y_count = nullptr;
    A11yIDFn a11y_id = nullptr;
    A11yIndexFn a11y_role = nullptr;
    A11yIndexFn a11y_flags = nullptr;
    A11yCoordFn a11y_x = nullptr;
    A11yCoordFn a11y_y = nullptr;
    A11yCoordFn a11y_w = nullptr;
    A11yCoordFn a11y_h = nullptr;
    A11yTextFn a11y_text = nullptr;
    A11yIndexFn a11y_container = nullptr;
    A11yIndexOfIDFn a11y_index_of_id = nullptr;
    A11yFindTextFn a11y_find_text = nullptr;
    A11yFocusedFn a11y_focused = nullptr;
    A11yNextFocusFn a11y_next_focus = nullptr;
    A11yActionFn a11y_action = nullptr;
    StatsFn stats = nullptr;
    StatusBarClickFn status_bar_click = nullptr;
    StatusBarMenuFn status_bar_menu = nullptr;
};

GoLib g_lib;
std::mutex g_mutex;
OHNativeWindow *g_window = nullptr;

// Go 侧的日志 sink：level 4=info，>=6=error（与 hilog 值域对齐）。
void GoLogSink(int level, const char *msg) {
    if (msg == nullptr) {
        return;
    }
    OH_LOG_PrintMsg(LOG_APP, level >= 6 ? LOG_ERROR : LOG_INFO, kLogDomain, kTag, msg);
}

napi_threadsafe_function g_host_tsfn = nullptr;
struct PendingSubWindow {
    int32_t id;
    int32_t width;
    int32_t height;
};
std::mutex g_pending_window_mu;
std::deque<PendingSubWindow> g_pending_windows;
bool g_has_pending_appearance = false;
int32_t g_pending_appearance = 0;
bool g_has_pending_scale = false;
double g_pending_scale = 1.0;

void HostActionCallJs(napi_env env, napi_value js_cb, void * /*context*/, void *data) {
    char *action = static_cast<char *>(data);
    if (env != nullptr && js_cb != nullptr && action != nullptr) {
        napi_value undefined = nullptr;
        napi_get_undefined(env, &undefined);
        napi_value arg = nullptr;
        napi_create_string_utf8(env, action, NAPI_AUTO_LENGTH, &arg);
        napi_value result = nullptr;
        napi_call_function(env, undefined, js_cb, 1, &arg, &result);
    }
    std::free(action);
}

// ---- ArkUI 无障碍 provider：把 Viva 语义树暴露给无障碍服务 ----
constexpr int32_t kA11yFlagFocused = 1 << 0;
constexpr int32_t kA11yFlagDisabled = 1 << 1;
constexpr int32_t kA11yFlagChecked = 1 << 2;
constexpr int32_t kA11yFlagSelected = 1 << 3;
constexpr int32_t kA11yFlagFocusable = 1 << 4;
constexpr int32_t kA11yFlagSecure = 1 << 5;
constexpr int32_t kA11yFlagMultiline = 1 << 6;
constexpr int32_t kA11yFlagReadOnly = 1 << 7;
constexpr int32_t kA11yFlagClickable = 1 << 10;
constexpr int32_t kA11yFlagEditable = 1 << 11;

ArkUI_NativeNodeAPI_1 *g_node_api = nullptr;
ArkUI_NodeHandle g_a11y_node = nullptr;
ArkUI_AccessibilityProvider *g_a11y_provider = nullptr;
bool g_a11y_registered = false;

const char *A11yComponentType(int32_t role) {
    switch (role) {
        case 3: return "Button";
        case 4: return "Text";
        case 5: return "TextInput";
        case 6: return "CheckBox";
        case 7: return "Slider";
        case 8: return "Image";
        case 9: return "Link";
        case 10: return "Radio";
        case 11: return "Tab";
        case 12: return "MenuItem";
        case 13: return "ComboBox";
        case 14: return "Switch";
        case 17: return "List";
        case 18: return "ListItem";
        case 21: return "Heading";
        case 24: return "Progress";
        default: return "Text";
    }
}

std::string TakeA11yText(int32_t index, int32_t kind) {
    if (g_lib.a11y_text == nullptr) {
        return "";
    }
    char *p = g_lib.a11y_text(index, kind);
    if (p == nullptr) {
        return "";
    }
    std::string out(p);
    std::free(p);
    return out;
}

int32_t AddA11yElement(int index, ArkUI_AccessibilityElementInfoList *list) {
    if (list == nullptr || g_lib.a11y_count == nullptr || index < 0 || index >= g_lib.a11y_count()) {
        return ARKUI_ACCESSIBILITY_NATIVE_RESULT_BAD_PARAMETER;
    }
    ArkUI_AccessibilityElementInfo *info = OH_ArkUI_AddAndGetAccessibilityElementInfo(list);
    if (info == nullptr) {
        return ARKUI_ACCESSIBILITY_NATIVE_RESULT_FAILED;
    }
    int64_t id = static_cast<int64_t>(g_lib.a11y_id(index));
    int32_t role = g_lib.a11y_role(index);
    int32_t flags = g_lib.a11y_flags(index);
    int32_t container = g_lib.a11y_container(index);
    int64_t parentId = 0;
    if (container >= 0) {
        parentId = static_cast<int64_t>(g_lib.a11y_id(container));
    }
    OH_ArkUI_AccessibilityElementInfoSetElementId(info, id);
    OH_ArkUI_AccessibilityElementInfoSetParentId(info, parentId);
    OH_ArkUI_AccessibilityElementInfoSetComponentType(info, A11yComponentType(role));
    std::string label = TakeA11yText(index, 0);
    std::string value = TakeA11yText(index, 1);
    std::string hint = TakeA11yText(index, 2);
    std::string desc = TakeA11yText(index, 3);
    std::string contents = label;
    if (!value.empty()) {
        if (!contents.empty()) {
            contents += " ";
        }
        contents += value;
    }
    OH_ArkUI_AccessibilityElementInfoSetContents(info, contents.c_str());
    OH_ArkUI_AccessibilityElementInfoSetAccessibilityText(info, label.c_str());
    OH_ArkUI_AccessibilityElementInfoSetHintText(info, hint.c_str());
    OH_ArkUI_AccessibilityElementInfoSetAccessibilityDescription(info, desc.c_str());
    ArkUI_AccessibleRect rect;
    rect.leftTopX = static_cast<int32_t>(g_lib.a11y_x(index));
    rect.leftTopY = static_cast<int32_t>(g_lib.a11y_y(index));
    rect.rightBottomX = static_cast<int32_t>(g_lib.a11y_x(index) + g_lib.a11y_w(index));
    rect.rightBottomY = static_cast<int32_t>(g_lib.a11y_y(index) + g_lib.a11y_h(index));
    OH_ArkUI_AccessibilityElementInfoSetScreenRect(info, &rect);
    OH_ArkUI_AccessibilityElementInfoSetVisible(info, true);
    OH_ArkUI_AccessibilityElementInfoSetEnabled(info, (flags & kA11yFlagDisabled) == 0);
    OH_ArkUI_AccessibilityElementInfoSetFocusable(info, (flags & kA11yFlagFocusable) != 0);
    OH_ArkUI_AccessibilityElementInfoSetFocused(info, (flags & kA11yFlagFocused) != 0);
    OH_ArkUI_AccessibilityElementInfoSetCheckable(info, (role == 6 || role == 14));
    OH_ArkUI_AccessibilityElementInfoSetChecked(info, (flags & kA11yFlagChecked) != 0);
    OH_ArkUI_AccessibilityElementInfoSetSelected(info, (flags & kA11yFlagSelected) != 0);
    OH_ArkUI_AccessibilityElementInfoSetClickable(info, (flags & kA11yFlagClickable) != 0);
    OH_ArkUI_AccessibilityElementInfoSetLongClickable(info, false);
    OH_ArkUI_AccessibilityElementInfoSetScrollable(info, false);
    OH_ArkUI_AccessibilityElementInfoSetEditable(info, (flags & kA11yFlagEditable) != 0);
    OH_ArkUI_AccessibilityElementInfoSetIsPassword(info, (flags & kA11yFlagSecure) != 0);
    OH_ArkUI_AccessibilityElementInfoSetAccessibilityFocused(info, (flags & kA11yFlagFocused) != 0);
    if ((flags & kA11yFlagClickable) != 0 && (flags & kA11yFlagDisabled) == 0) {
        ArkUI_AccessibleAction actions[1];
        actions[0].actionType = ARKUI_ACCESSIBILITY_NATIVE_ACTION_TYPE_CLICK;
        actions[0].description = "click";
        OH_ArkUI_AccessibilityElementInfoSetOperationActions(info, 1, actions);
    }
    return ARKUI_ACCESSIBILITY_NATIVE_RESULT_SUCCESSFUL;
}

int32_t A11yFindIndexById(int64_t id) {
    if (g_lib.a11y_count == nullptr) {
        return -1;
    }
    int32_t count = g_lib.a11y_count();
    for (int32_t i = 0; i < count; i++) {
        if (static_cast<int64_t>(g_lib.a11y_id(i)) == id) {
            return i;
        }
    }
    return -1;
}

int32_t A11yFindById(int64_t elementId, ArkUI_AccessibilitySearchMode mode, int32_t /*requestId*/,
                     ArkUI_AccessibilityElementInfoList *elementList) {
    (void)mode;
    if (elementList == nullptr || g_lib.a11y_count == nullptr) {
        return ARKUI_ACCESSIBILITY_NATIVE_RESULT_BAD_PARAMETER;
    }
    int32_t count = g_lib.a11y_count();
    OH_LOG_Print(LOG_APP, LOG_INFO, kLogDomain, kTag, "A11yFindById id=%{public}lld mode=%{public}d count=%{public}d", (long long)elementId, (int)mode, count);
    if (elementId <= 0) {
        int32_t added = 0;
        for (int32_t i = 0; i < count; i++) {
            if (g_lib.a11y_container(i) < 0) {
                AddA11yElement(i, elementList);
                added++;
            }
        }
        if (added == 0) {
            for (int32_t i = 0; i < count; i++) {
                AddA11yElement(i, elementList);
            }
        }
        return ARKUI_ACCESSIBILITY_NATIVE_RESULT_SUCCESSFUL;
    }
    int32_t index = A11yFindIndexById(elementId);
    if (index < 0) {
        return ARKUI_ACCESSIBILITY_NATIVE_RESULT_SUCCESSFUL;
    }
    AddA11yElement(index, elementList);
    for (int32_t i = 0; i < count; i++) {
        if (g_lib.a11y_container(i) == index) {
            AddA11yElement(i, elementList);
        }
    }
    return ARKUI_ACCESSIBILITY_NATIVE_RESULT_SUCCESSFUL;
}

int32_t A11yFindByText(int64_t /*elementId*/, const char *text, int32_t /*requestId*/,
                       ArkUI_AccessibilityElementInfoList *elementList) {
    if (text == nullptr || elementList == nullptr || g_lib.a11y_find_text == nullptr) {
        return ARKUI_ACCESSIBILITY_NATIVE_RESULT_BAD_PARAMETER;
    }
    std::string needle(text);
    int32_t start = -1;
    for (int i = 0; i < 128; i++) {
        char *copy = strdup(needle.c_str());
        int32_t found = g_lib.a11y_find_text(copy, start);
        std::free(copy);
        if (found < 0) {
            break;
        }
        AddA11yElement(found, elementList);
        start = found;
    }
    return ARKUI_ACCESSIBILITY_NATIVE_RESULT_SUCCESSFUL;
}

int32_t A11yFindFocused(int64_t /*elementId*/, ArkUI_AccessibilityFocusType /*focusType*/, int32_t /*requestId*/,
                        ArkUI_AccessibilityElementInfo *elementInfo) {
    if (elementInfo == nullptr || g_lib.a11y_focused == nullptr) {
        return ARKUI_ACCESSIBILITY_NATIVE_RESULT_BAD_PARAMETER;
    }
    int32_t index = static_cast<int32_t>(g_lib.a11y_focused());
    if (index < 0) {
        return ARKUI_ACCESSIBILITY_NATIVE_RESULT_FAILED;
    }
    // elementInfo is preallocated by the framework; fill it through a temporary list is not possible,
    // so functions below copy fields directly. Reuse field filling by applying the same setters.
    int64_t id = static_cast<int64_t>(g_lib.a11y_id(index));
    int32_t role = g_lib.a11y_role(index);
    int32_t flags = g_lib.a11y_flags(index);
    OH_ArkUI_AccessibilityElementInfoSetElementId(elementInfo, id);
    OH_ArkUI_AccessibilityElementInfoSetComponentType(elementInfo, A11yComponentType(role));
    std::string label = TakeA11yText(index, 0);
    std::string value = TakeA11yText(index, 1);
    std::string contents = label.empty() ? value : label;
    OH_ArkUI_AccessibilityElementInfoSetContents(elementInfo, contents.c_str());
    OH_ArkUI_AccessibilityElementInfoSetAccessibilityText(elementInfo, label.c_str());
    ArkUI_AccessibleRect rect;
    rect.leftTopX = static_cast<int32_t>(g_lib.a11y_x(index));
    rect.leftTopY = static_cast<int32_t>(g_lib.a11y_y(index));
    rect.rightBottomX = static_cast<int32_t>(g_lib.a11y_x(index) + g_lib.a11y_w(index));
    rect.rightBottomY = static_cast<int32_t>(g_lib.a11y_y(index) + g_lib.a11y_h(index));
    OH_ArkUI_AccessibilityElementInfoSetScreenRect(elementInfo, &rect);
    OH_ArkUI_AccessibilityElementInfoSetVisible(elementInfo, true);
    OH_ArkUI_AccessibilityElementInfoSetEnabled(elementInfo, (flags & kA11yFlagDisabled) == 0);
    OH_ArkUI_AccessibilityElementInfoSetFocusable(elementInfo, true);
    OH_ArkUI_AccessibilityElementInfoSetFocused(elementInfo, true);
    OH_ArkUI_AccessibilityElementInfoSetAccessibilityFocused(elementInfo, true);
    return ARKUI_ACCESSIBILITY_NATIVE_RESULT_SUCCESSFUL;
}

int32_t A11yNextFocus(int64_t elementId, ArkUI_AccessibilityFocusMoveDirection direction, int32_t /*requestId*/,
                      ArkUI_AccessibilityElementInfo *elementInfo) {
    if (elementInfo == nullptr || g_lib.a11y_next_focus == nullptr) {
        return ARKUI_ACCESSIBILITY_NATIVE_RESULT_BAD_PARAMETER;
    }
    int32_t index = A11yFindIndexById(elementId);
    bool forward = direction == ARKUI_ACCESSIBILITY_NATIVE_DIRECTION_DOWN ||
                   direction == ARKUI_ACCESSIBILITY_NATIVE_DIRECTION_RIGHT ||
                   direction == ARKUI_ACCESSIBILITY_NATIVE_DIRECTION_FORWARD;
    int32_t next = g_lib.a11y_next_focus(index, forward ? 1 : 0);
    if (next < 0) {
        return ARKUI_ACCESSIBILITY_NATIVE_RESULT_FAILED;
    }
    int64_t id = static_cast<int64_t>(g_lib.a11y_id(next));
    OH_ArkUI_AccessibilityElementInfoSetElementId(elementInfo, id);
    OH_ArkUI_AccessibilityElementInfoSetComponentType(elementInfo, A11yComponentType(g_lib.a11y_role(next)));
    std::string label = TakeA11yText(next, 0);
    OH_ArkUI_AccessibilityElementInfoSetAccessibilityText(elementInfo, label.c_str());
    OH_ArkUI_AccessibilityElementInfoSetContents(elementInfo, label.c_str());
    OH_ArkUI_AccessibilityElementInfoSetVisible(elementInfo, true);
    OH_ArkUI_AccessibilityElementInfoSetFocusable(elementInfo, true);
    return ARKUI_ACCESSIBILITY_NATIVE_RESULT_SUCCESSFUL;
}

int32_t A11yExecuteAction(int64_t elementId, ArkUI_Accessibility_ActionType action,
                          ArkUI_AccessibilityActionArguments * /*actionArguments*/, int32_t /*requestId*/) {
    if (g_lib.a11y_action == nullptr) {
        return ARKUI_ACCESSIBILITY_NATIVE_RESULT_FAILED;
    }
    int32_t mapped = 0;
    switch (action) {
        case ARKUI_ACCESSIBILITY_NATIVE_ACTION_TYPE_CLICK: mapped = 1; break; // Press
        case ARKUI_ACCESSIBILITY_NATIVE_ACTION_TYPE_GAIN_ACCESSIBILITY_FOCUS: mapped = 2; break; // Focus
        case ARKUI_ACCESSIBILITY_NATIVE_ACTION_TYPE_SCROLL_FORWARD: mapped = 3; break; // Increment
        case ARKUI_ACCESSIBILITY_NATIVE_ACTION_TYPE_SCROLL_BACKWARD: mapped = 4; break; // Decrement
        case ARKUI_ACCESSIBILITY_NATIVE_ACTION_TYPE_SET_TEXT: mapped = 6; break; // SetText
        case ARKUI_ACCESSIBILITY_NATIVE_ACTION_TYPE_SELECT_TEXT: mapped = 7; break; // SetSelection
        default: return ARKUI_ACCESSIBILITY_NATIVE_RESULT_FAILED;
    }
    int32_t ok = g_lib.a11y_action(static_cast<uint64_t>(elementId), mapped, 0.0, nullptr, 0, 0);
    return ok != 0 ? ARKUI_ACCESSIBILITY_NATIVE_RESULT_SUCCESSFUL : ARKUI_ACCESSIBILITY_NATIVE_RESULT_FAILED;
}

int32_t A11yClearFocused() { return ARKUI_ACCESSIBILITY_NATIVE_RESULT_SUCCESSFUL; }

int32_t A11yCursorPosition(int64_t /*elementId*/, int32_t /*requestId*/, int32_t *index) {
    if (index != nullptr) {
        *index = 0;
    }
    return ARKUI_ACCESSIBILITY_NATIVE_RESULT_SUCCESSFUL;
}

struct HostPending {
    std::mutex mutex;
    std::condition_variable cv;
    bool done = false;
    std::string reply;
};

std::mutex g_pending_mu;
std::unordered_map<int32_t, std::shared_ptr<HostPending>> g_pending;
int32_t g_next_req_id = 1;

}  // namespace

extern "C" char *VivaHostCall(const char *method, const char *args) {
    if (method == nullptr || g_host_tsfn == nullptr) {
        return nullptr;
    }
    auto pending = std::make_shared<HostPending>();
    int32_t id = 0;
    {
        std::lock_guard<std::mutex> lock(g_pending_mu);
        id = g_next_req_id++;
        g_pending[id] = pending;
    }
    std::string message = "REQ\t" + std::to_string(id) + "\t" + method + "\t" + (args != nullptr ? args : "");
    char *copy = strdup(message.c_str());
    if (copy == nullptr) {
        std::lock_guard<std::mutex> lock(g_pending_mu);
        g_pending.erase(id);
        return nullptr;
    }
    napi_status status = napi_call_threadsafe_function(g_host_tsfn, copy, napi_tsfn_nonblocking);
    if (status != napi_ok) {
        std::free(copy);
        std::lock_guard<std::mutex> lock(g_pending_mu);
        g_pending.erase(id);
        return nullptr;
    }
    std::unique_lock<std::mutex> lock(pending->mutex);
    bool ok = pending->cv.wait_for(lock, std::chrono::seconds(300), [&]() { return pending->done; });
    std::string reply = pending->reply;
    lock.unlock();
    {
        std::lock_guard<std::mutex> guard(g_pending_mu);
        g_pending.erase(id);
    }
    if (!ok) {
        return nullptr;
    }
    return strdup(reply.c_str());
}

extern "C" void VivaHostWindowAction(const char *action) {
    if (action == nullptr || g_host_tsfn == nullptr) {
        return;
    }
    char *copy = strdup(action);
    if (copy == nullptr) {
        return;
    }
    if (napi_call_threadsafe_function(g_host_tsfn, copy, napi_tsfn_nonblocking) != napi_ok) {
        std::free(copy);
    }
}

namespace {

// 按名字 dlopen：HAP 的 native 库目录（…/bundle/libs/arm64）在加载器搜索路径里，
// 与 NAPI 模块自身被加载的方式一致。
bool EnsureGoLib() {
    if (g_lib.handle != nullptr) {
        return true;
    }
    void *h = dlopen("libvivaohos.so", RTLD_NOW | RTLD_LOCAL);
    if (h == nullptr) {
        OH_LOG_Print(LOG_APP, LOG_ERROR, kLogDomain, kTag, "dlopen(libvivaohos.so) 失败: %{public}s", dlerror());
        return false;
    }
    g_lib.start = reinterpret_cast<StartFn>(dlsym(h, "vivaohosStart"));
    g_lib.stop = reinterpret_cast<StopFn>(dlsym(h, "vivaohosStop"));
    g_lib.last_error = reinterpret_cast<LastErrFn>(dlsym(h, "vivaohosLastError"));
    g_lib.set_log_sink = reinterpret_cast<SetLogSinkFn>(dlsym(h, "vivaohosSetLogSink"));
    g_lib.pointer = reinterpret_cast<PointerFn>(dlsym(h, "vivaohosPointer"));
    g_lib.pointer_ex = reinterpret_cast<PointerExFn>(dlsym(h, "vivaohosPointerEx"));
    g_lib.key = reinterpret_cast<KeyFn>(dlsym(h, "vivaohosKey"));
    g_lib.scroll = reinterpret_cast<ScrollFn>(dlsym(h, "vivaohosScroll"));
    g_lib.resize = reinterpret_cast<ResizeFn>(dlsym(h, "vivaohosResize"));
    g_lib.window_surface = reinterpret_cast<WindowSurfaceFn>(dlsym(h, "vivaohosWindowSurface"));
    g_lib.window_closed = reinterpret_cast<WindowClosedFn>(dlsym(h, "vivaohosWindowClosed"));
    g_lib.set_scale = reinterpret_cast<SetScaleFn>(dlsym(h, "vivaohosSetScale"));
    g_lib.text_meta = reinterpret_cast<TextInputMetaFn>(dlsym(h, "vivaohosTextInputMeta"));
    g_lib.text_value = reinterpret_cast<TextInputValueFn>(dlsym(h, "vivaohosTextInputValue"));
    g_lib.text_event = reinterpret_cast<TextInputEventFn>(dlsym(h, "vivaohosTextInputEvent"));
    g_lib.set_window_sink = reinterpret_cast<SetWindowActionSinkFn>(dlsym(h, "vivaohosSetWindowActionSink"));
    g_lib.set_maximized = reinterpret_cast<SetMaximizedFn>(dlsym(h, "vivaohosSetMaximized"));
    g_lib.set_minimized = reinterpret_cast<SetMinimizedFn>(dlsym(h, "vivaohosSetMinimized"));
    g_lib.set_host_call_sink = reinterpret_cast<SetHostCallSinkFn>(dlsym(h, "vivaohosSetHostCallSink"));
    g_lib.set_appearance = reinterpret_cast<SetAppearanceFn>(dlsym(h, "vivaohosSetAppearance"));
    g_lib.a11y_count = reinterpret_cast<A11yCountFn>(dlsym(h, "vivaohosA11yCount"));
    g_lib.a11y_id = reinterpret_cast<A11yIDFn>(dlsym(h, "vivaohosA11yID"));
    g_lib.a11y_role = reinterpret_cast<A11yIndexFn>(dlsym(h, "vivaohosA11yRole"));
    g_lib.a11y_flags = reinterpret_cast<A11yIndexFn>(dlsym(h, "vivaohosA11yFlags"));
    g_lib.a11y_x = reinterpret_cast<A11yCoordFn>(dlsym(h, "vivaohosA11yX"));
    g_lib.a11y_y = reinterpret_cast<A11yCoordFn>(dlsym(h, "vivaohosA11yY"));
    g_lib.a11y_w = reinterpret_cast<A11yCoordFn>(dlsym(h, "vivaohosA11yWidth"));
    g_lib.a11y_h = reinterpret_cast<A11yCoordFn>(dlsym(h, "vivaohosA11yHeight"));
    g_lib.a11y_text = reinterpret_cast<A11yTextFn>(dlsym(h, "vivaohosA11yText"));
    g_lib.a11y_container = reinterpret_cast<A11yIndexFn>(dlsym(h, "vivaohosA11yContainer"));
    g_lib.a11y_index_of_id = reinterpret_cast<A11yIndexOfIDFn>(dlsym(h, "vivaohosA11yIndexOfID"));
    g_lib.a11y_find_text = reinterpret_cast<A11yFindTextFn>(dlsym(h, "vivaohosA11yFindText"));
    g_lib.a11y_focused = reinterpret_cast<A11yFocusedFn>(dlsym(h, "vivaohosA11yFocusedIndex"));
    g_lib.a11y_next_focus = reinterpret_cast<A11yNextFocusFn>(dlsym(h, "vivaohosA11yNextFocus"));
    g_lib.a11y_action = reinterpret_cast<A11yActionFn>(dlsym(h, "vivaohosA11yAction"));
    g_lib.stats = reinterpret_cast<StatsFn>(dlsym(h, "vivaohosStats"));
    g_lib.status_bar_click = reinterpret_cast<StatusBarClickFn>(dlsym(h, "vivaohosStatusBarClick"));
    g_lib.status_bar_menu = reinterpret_cast<StatusBarMenuFn>(dlsym(h, "vivaohosStatusBarMenu"));
    if (g_lib.start == nullptr || g_lib.stop == nullptr) {
        OH_LOG_Print(LOG_APP, LOG_ERROR, kLogDomain, kTag, "dlsym(vivaohosStart/vivaohosStop) 失败: %{public}s",
                     dlerror());
        dlclose(h);
        g_lib = GoLib{};
        return false;
    }
    if (g_lib.set_log_sink != nullptr) {
        g_lib.set_log_sink(reinterpret_cast<void *>(&GoLogSink));
    }
    g_lib.handle = h;
    if (g_lib.set_window_sink != nullptr) {
        g_lib.set_window_sink(reinterpret_cast<void *>(&VivaHostWindowAction));
    }
    if (g_lib.set_host_call_sink != nullptr) {
        g_lib.set_host_call_sink(reinterpret_cast<void *>(&VivaHostCall));
    }
    if (g_has_pending_appearance && g_lib.set_appearance != nullptr) {
        g_lib.set_appearance(g_pending_appearance);
        g_has_pending_appearance = false;
    }
    if (g_has_pending_scale && g_lib.set_scale != nullptr) {
        g_lib.set_scale(g_pending_scale);
        g_has_pending_scale = false;
    }
    OH_LOG_Print(LOG_APP, LOG_INFO, kLogDomain, kTag, "libvivaohos.so 已加载（Go 运行时进入 ArkTS 进程）");
    return true;
}

std::string ReadString(napi_env env, napi_value value) {
    if (value == nullptr) {
        return {};
    }
    napi_valuetype type = napi_undefined;
    if (napi_typeof(env, value, &type) != napi_ok || type != napi_string) {
        return {};
    }
    size_t length = 0;
    if (napi_get_value_string_utf8(env, value, nullptr, 0, &length) != napi_ok) {
        return {};
    }
    std::string buffer(length + 1, '\0');
    size_t written = 0;
    if (napi_get_value_string_utf8(env, value, buffer.data(), length + 1, &written) != napi_ok) {
        return {};
    }
    buffer.resize(written);
    return buffer;
}

int32_t ReadInt(napi_env env, napi_value value, int32_t fallback) {
    if (value == nullptr) {
        return fallback;
    }
    napi_valuetype type = napi_undefined;
    if (napi_typeof(env, value, &type) != napi_ok || type != napi_number) {
        return fallback;
    }
    int32_t out = fallback;
    if (napi_get_value_int32(env, value, &out) != napi_ok) {
        return fallback;
    }
    return out;
}

/*
 * start(surfaceId: string, width: number, height: number) -> number
 *
 * 返回 0 成功；非 0 为 Go 侧失败码（此时可用 lastError() 取详情）。
 * 抛 Error 表示 NG（surface 拿不到 / Go 库加载不了）。
 */
napi_value Start(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value args[3] = {nullptr, nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    std::string surface_id = ReadString(env, argc > 0 ? args[0] : nullptr);
    int32_t width = ReadInt(env, argc > 1 ? args[1] : nullptr, 0);
    int32_t height = ReadInt(env, argc > 2 ? args[2] : nullptr, 0);

    uint64_t id = 0;
    if (!surface_id.empty()) {
        id = std::strtoull(surface_id.c_str(), nullptr, 10);
    }
    if (id == 0) {
        napi_throw_type_error(env, nullptr, "start(surfaceId, width, height): surfaceId 无效");
        return nullptr;
    }
    if (width <= 0 || height <= 0) {
        napi_throw_type_error(env, nullptr, "start(surfaceId, width, height): 尺寸必须为正");
        return nullptr;
    }

    std::lock_guard<std::mutex> lock(g_mutex);
    if (!EnsureGoLib()) {
        napi_throw_error(env, nullptr, "libvivaohos.so 加载失败（详见 hilog VIVA-OHOS）");
        return nullptr;
    }

    // surfaceId → OHNativeWindow（ArkUI 的 Surface 句柄，供应方是 XComponent）
    OHNativeWindow *window = nullptr;
    int32_t rc = OH_NativeWindow_CreateNativeWindowFromSurfaceId(id, &window);
    if (rc != 0 || window == nullptr) {
        std::string msg = "OH_NativeWindow_CreateNativeWindowFromSurfaceId 失败，rc=" + std::to_string(rc);
        OH_LOG_Print(LOG_APP, LOG_ERROR, kLogDomain, kTag, "%{public}s", msg.c_str());
        napi_throw_error(env, nullptr, msg.c_str());
        return nullptr;
    }
    OH_LOG_Print(LOG_APP, LOG_INFO, kLogDomain, kTag, "拿到 OHNativeWindow=%{public}p（surfaceId=%{public}s, %{public}dx%{public}d）",
                 window, surface_id.c_str(), width, height);

    int32_t r = g_lib.start(reinterpret_cast<uintptr_t>(window), width, height);
    if (r == 0) {
        g_window = window;
    } else {
        // Go 侧失败：把 window 还回去，避免泄漏。
        OH_NativeWindow_DestroyNativeWindow(window);
    }

    napi_value result = nullptr;
    napi_create_int32(env, r, &result);
    return result;
}

napi_value Stop(napi_env env, napi_callback_info /*info*/) {
    std::lock_guard<std::mutex> lock(g_mutex);
    int32_t rc = 0;
    if (g_lib.stop != nullptr) {
        rc = g_lib.stop();
    }
    if (g_window != nullptr) {
        OH_NativeWindow_DestroyNativeWindow(g_window);
        g_window = nullptr;
    }
    napi_value result = nullptr;
    napi_create_int32(env, rc, &result);
    return result;
}

/*
 * pointer(x: number, y: number, kind: number) -> void
 *
 * 输入事件转发（ArkTS → Go）。x/y 是窗口内像素坐标（ArkTS 侧 vp2px 后），
 * kind：0 = down，1 = move，2 = up。
 */
napi_value Pointer(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value args[3] = {nullptr, nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    int32_t x = ReadInt(env, argc > 0 ? args[0] : nullptr, -1);
    int32_t y = ReadInt(env, argc > 1 ? args[1] : nullptr, -1);
    int32_t kind = ReadInt(env, argc > 2 ? args[2] : nullptr, 1);
    if (g_lib.pointer != nullptr) {
        g_lib.pointer(x, y, kind);
    }
    napi_value result = nullptr;
    napi_get_undefined(env, &result);
    return result;
}

double ReadDouble(napi_env env, napi_value value, double fallback) {
    if (value == nullptr) {
        return fallback;
    }
    napi_valuetype type = napi_undefined;
    if (napi_typeof(env, value, &type) != napi_ok || type != napi_number) {
        return fallback;
    }
    double out = fallback;
    if (napi_get_value_double(env, value, &out) != napi_ok) {
        return fallback;
    }
    return out;
}

/*
 * pointerEx(x, y, kind, button, device, mods, pointerId, screenX, screenY)
 */
napi_value PointerEx(napi_env env, napi_callback_info info) {
    size_t argc = 10;
    napi_value args[10] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    double x = ReadDouble(env, argc > 0 ? args[0] : nullptr, 0);
    double y = ReadDouble(env, argc > 1 ? args[1] : nullptr, 0);
    int32_t kind = ReadInt(env, argc > 2 ? args[2] : nullptr, 1);
    int32_t button = ReadInt(env, argc > 3 ? args[3] : nullptr, 0);
    int32_t device = ReadInt(env, argc > 4 ? args[4] : nullptr, 0);
    int32_t mods = ReadInt(env, argc > 5 ? args[5] : nullptr, 0);
    int32_t pointer_id = ReadInt(env, argc > 6 ? args[6] : nullptr, 0);
    double screen_x = ReadDouble(env, argc > 7 ? args[7] : nullptr, x);
    double screen_y = ReadDouble(env, argc > 8 ? args[8] : nullptr, y);
    int32_t window_id = ReadInt(env, argc > 9 ? args[9] : nullptr, 0);
    if (g_lib.pointer_ex != nullptr) {
        g_lib.pointer_ex(x, y, kind, button, device, mods, pointer_id, screen_x, screen_y, window_id);
    } else if (g_lib.pointer != nullptr) {
        g_lib.pointer(static_cast<int32_t>(x), static_cast<int32_t>(y), kind);
    }
    napi_value result = nullptr;
    napi_get_undefined(env, &result);
    return result;
}

/*
 * key(pressed, keyCode, mods, unicode, capsLock, numLock, scrollLock)
 */
napi_value Key(napi_env env, napi_callback_info info) {
    size_t argc = 8;
    napi_value args[8] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int32_t pressed = ReadInt(env, argc > 0 ? args[0] : nullptr, 0);
    int32_t key_code = ReadInt(env, argc > 1 ? args[1] : nullptr, -1);
    int32_t mods = ReadInt(env, argc > 2 ? args[2] : nullptr, 0);
    int32_t unicode = ReadInt(env, argc > 3 ? args[3] : nullptr, 0);
    int32_t caps_lock = ReadInt(env, argc > 4 ? args[4] : nullptr, 0);
    int32_t num_lock = ReadInt(env, argc > 5 ? args[5] : nullptr, 0);
    int32_t scroll_lock = ReadInt(env, argc > 6 ? args[6] : nullptr, 0);
    int32_t window_id = ReadInt(env, argc > 7 ? args[7] : nullptr, 0);
    if (g_lib.key != nullptr) {
        g_lib.key(pressed, key_code, mods, unicode, caps_lock, num_lock, scroll_lock, window_id);
    }
    napi_value result = nullptr;
    napi_get_undefined(env, &result);
    return result;
}

/*
 * scroll(x, y, dx, dy, mods, precise, phase)
 */
napi_value Scroll(napi_env env, napi_callback_info info) {
    size_t argc = 8;
    napi_value args[8] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    double x = ReadDouble(env, argc > 0 ? args[0] : nullptr, 0);
    double y = ReadDouble(env, argc > 1 ? args[1] : nullptr, 0);
    double dx = ReadDouble(env, argc > 2 ? args[2] : nullptr, 0);
    double dy = ReadDouble(env, argc > 3 ? args[3] : nullptr, 0);
    int32_t mods = ReadInt(env, argc > 4 ? args[4] : nullptr, 0);
    int32_t precise = ReadInt(env, argc > 5 ? args[5] : nullptr, 0);
    int32_t phase = ReadInt(env, argc > 6 ? args[6] : nullptr, 0);
    int32_t window_id = ReadInt(env, argc > 7 ? args[7] : nullptr, 0);
    if (g_lib.scroll != nullptr) {
        g_lib.scroll(x, y, dx, dy, mods, precise, phase, window_id);
    }
    napi_value result = nullptr;
    napi_get_undefined(env, &result);
    return result;
}

/*
 * resize(width, height)
 */
napi_value Resize(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value args[3] = {nullptr, nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int32_t width = ReadInt(env, argc > 0 ? args[0] : nullptr, 0);
    int32_t height = ReadInt(env, argc > 1 ? args[1] : nullptr, 0);
    int32_t window_id = ReadInt(env, argc > 2 ? args[2] : nullptr, 0);
    if (width > 0 && height > 0) {
        if (g_lib.resize != nullptr) {
            g_lib.resize(width, height, window_id);
        }
    }
    napi_value result = nullptr;
    napi_get_undefined(env, &result);
    return result;
}

napi_value SetNextWindow(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value args[3] = {nullptr, nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    PendingSubWindow item;
    item.id = ReadInt(env, argc > 0 ? args[0] : nullptr, -1);
    item.width = ReadInt(env, argc > 1 ? args[1] : nullptr, 0);
    item.height = ReadInt(env, argc > 2 ? args[2] : nullptr, 0);
    std::lock_guard<std::mutex> lock(g_pending_window_mu);
    g_pending_windows.push_back(item);
    napi_value result = nullptr;
    napi_get_undefined(env, &result);
    return result;
}

napi_value TakeNextWindow(napi_env env, napi_callback_info /*info*/) {
    std::string out;
    {
        std::lock_guard<std::mutex> lock(g_pending_window_mu);
        if (!g_pending_windows.empty()) {
            PendingSubWindow item = g_pending_windows.front();
            g_pending_windows.pop_front();
            out = std::to_string(item.id) + "," + std::to_string(item.width) + "," + std::to_string(item.height);
        }
    }
    napi_value result = nullptr;
    napi_create_string_utf8(env, out.c_str(), NAPI_AUTO_LENGTH, &result);
    return result;
}

napi_value SetScale(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    double scale = ReadDouble(env, argc > 0 ? args[0] : nullptr, 1.0);
    if (scale > 0) {
        if (g_lib.set_scale != nullptr) {
            g_lib.set_scale(scale);
        } else {
            g_has_pending_scale = true;
            g_pending_scale = scale;
        }
    }
    napi_value result = nullptr;
    napi_get_undefined(env, &result);
    return result;
}

napi_value WindowClosed(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int32_t window_id = ReadInt(env, argc > 0 ? args[0] : nullptr, -1);
    if (window_id >= 0 && g_lib.window_closed != nullptr) {
        g_lib.window_closed(window_id);
    }
    napi_value result = nullptr;
    napi_get_undefined(env, &result);
    return result;
}

napi_value AttachWindowSurface(napi_env env, napi_callback_info info) {
    size_t argc = 4;
    napi_value args[4] = {nullptr, nullptr, nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int32_t window_id = ReadInt(env, argc > 0 ? args[0] : nullptr, -1);
    std::string surface_id = ReadString(env, argc > 1 ? args[1] : nullptr);
    int32_t width = ReadInt(env, argc > 2 ? args[2] : nullptr, 0);
    int32_t height = ReadInt(env, argc > 3 ? args[3] : nullptr, 0);
    uint64_t id = 0;
    if (!surface_id.empty()) {
        id = std::strtoull(surface_id.c_str(), nullptr, 10);
    }
    if (window_id < 0 || id == 0 || width <= 0 || height <= 0) {
        napi_throw_type_error(env, nullptr, "attachWindowSurface(windowId, surfaceId, width, height): 参数无效");
        return nullptr;
    }
    OHNativeWindow *window = nullptr;
    int32_t rc = OH_NativeWindow_CreateNativeWindowFromSurfaceId(id, &window);
    if (rc != 0 || window == nullptr) {
        napi_throw_error(env, nullptr, "OH_NativeWindow_CreateNativeWindowFromSurfaceId 失败");
        return nullptr;
    }
    if (!EnsureGoLib()) {
        OH_NativeWindow_DestroyNativeWindow(window);
        napi_throw_error(env, nullptr, "libvivaohos.so 加载失败");
        return nullptr;
    }
    if (g_lib.window_surface != nullptr) {
        g_lib.window_surface(window_id, reinterpret_cast<uintptr_t>(window), width, height);
    }
    napi_value result = nullptr;
    napi_create_int32(env, 0, &result);
    return result;
}

void EnsureA11yRegistration() {
    if (g_a11y_registered || g_a11y_provider == nullptr) {
        return;
    }
    static ArkUI_AccessibilityProviderCallbacks callbacks = {
        A11yFindById,
        A11yFindByText,
        A11yFindFocused,
        A11yNextFocus,
        A11yExecuteAction,
        A11yClearFocused,
        A11yCursorPosition,
    };
    if (OH_ArkUI_AccessibilityProviderRegisterCallback(g_a11y_provider, &callbacks) == 0) {
        g_a11y_registered = true;
    }
}

napi_value SetA11yContent(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    ArkUI_NodeContentHandle content = nullptr;
    if (argc < 1 || OH_ArkUI_GetNodeContentFromNapiValue(env, args[0], &content) != 0 || content == nullptr) {
        napi_throw_type_error(env, nullptr, "setA11yContent(content): 需要 NodeContent");
        return nullptr;
    }
    if (g_a11y_node == nullptr) {
        OH_ArkUI_GetModuleInterface(ARKUI_NATIVE_NODE, ArkUI_NativeNodeAPI_1, g_node_api);
        if (g_node_api != nullptr) {
            g_a11y_node = g_node_api->createNode(ARKUI_NODE_CUSTOM);
        }
        if (g_a11y_node != nullptr) {
            OH_ArkUI_NodeContent_AddNode(content, g_a11y_node);
            OH_ArkUI_NativeModule_GetNativeAccessibilityProvider(&g_a11y_node, &g_a11y_provider);
        }
    }
    EnsureA11yRegistration();
    napi_value result = nullptr;
    napi_get_undefined(env, &result);
    return result;
}

napi_value TextInputMeta(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int32_t window_id = ReadInt(env, argc > 0 ? args[0] : nullptr, 0);
    std::string msg;
    if (g_lib.text_meta != nullptr) {
        char *p = g_lib.text_meta(window_id);
        if (p != nullptr) {
            msg = p;
            std::free(p);
        }
    }
    napi_value result = nullptr;
    napi_create_string_utf8(env, msg.c_str(), NAPI_AUTO_LENGTH, &result);
    return result;
}

napi_value TextInputValue(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int32_t window_id = ReadInt(env, argc > 0 ? args[0] : nullptr, 0);
    std::string msg;
    if (g_lib.text_value != nullptr) {
        char *p = g_lib.text_value(window_id);
        if (p != nullptr) {
            msg = p;
            std::free(p);
        }
    }
    napi_value result = nullptr;
    napi_create_string_utf8(env, msg.c_str(), NAPI_AUTO_LENGTH, &result);
    return result;
}

napi_value TextInputEvent(napi_env env, napi_callback_info info) {
    size_t argc = 7;
    napi_value args[7] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int32_t kind = ReadInt(env, argc > 0 ? args[0] : nullptr, 0);
    std::string value = ReadString(env, argc > 1 ? args[1] : nullptr);
    int32_t sel_start = ReadInt(env, argc > 2 ? args[2] : nullptr, 0);
    int32_t sel_end = ReadInt(env, argc > 3 ? args[3] : nullptr, 0);
    std::string preview = ReadString(env, argc > 4 ? args[4] : nullptr);
    int32_t preview_offset = ReadInt(env, argc > 5 ? args[5] : nullptr, 0);
    int32_t window_id = ReadInt(env, argc > 6 ? args[6] : nullptr, 0);
    if (g_lib.text_event != nullptr) {
        g_lib.text_event(kind, const_cast<char *>(value.c_str()), sel_start, sel_end,
                         const_cast<char *>(preview.c_str()), preview_offset, window_id);
    }
    napi_value result = nullptr;
    napi_get_undefined(env, &result);
    return result;
}

/* setHostHandler(callback: (action: string) => void) */
napi_value SetHostHandler(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    napi_value callback = argc > 0 ? args[0] : nullptr;
    napi_valuetype type = napi_undefined;
    if (callback == nullptr || napi_typeof(env, callback, &type) != napi_ok || type != napi_function) {
        napi_throw_type_error(env, nullptr, "setHostHandler(callback): 需要函数");
        return nullptr;
    }
    if (g_host_tsfn != nullptr) {
        napi_threadsafe_function old = g_host_tsfn;
        g_host_tsfn = nullptr;
        napi_release_threadsafe_function(old, napi_tsfn_release);
    }
    napi_value name = nullptr;
    napi_create_string_utf8(env, "VivaHostAction", NAPI_AUTO_LENGTH, &name);
    napi_create_threadsafe_function(env, callback, nullptr, name, 0, 1, nullptr, nullptr, nullptr,
                                    HostActionCallJs, &g_host_tsfn);
    napi_value result = nullptr;
    napi_get_undefined(env, &result);
    return result;
}

/* setMaximized(maximized: number) */
napi_value SetMaximized(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int32_t maximized = ReadInt(env, argc > 0 ? args[0] : nullptr, 0);
    if (g_lib.set_maximized != nullptr) {
        g_lib.set_maximized(maximized);
    }
    napi_value result = nullptr;
    napi_get_undefined(env, &result);
    return result;
}

/* setMinimized(minimized: number) */
napi_value SetMinimized(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int32_t minimized = ReadInt(env, argc > 0 ? args[0] : nullptr, 0);
    if (g_lib.set_minimized != nullptr) {
        g_lib.set_minimized(minimized);
    }
    napi_value result = nullptr;
    napi_get_undefined(env, &result);
    return result;
}

/* hostReply(id: number, status: number, payload: string) */
napi_value HostReply(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value args[3] = {nullptr, nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int32_t id = ReadInt(env, argc > 0 ? args[0] : nullptr, 0);
    int32_t status = ReadInt(env, argc > 1 ? args[1] : nullptr, 2);
    std::string payload = ReadString(env, argc > 2 ? args[2] : nullptr);
    std::shared_ptr<HostPending> pending;
    {
        std::lock_guard<std::mutex> lock(g_pending_mu);
        auto it = g_pending.find(id);
        if (it != g_pending.end()) {
            pending = it->second;
        }
    }
    if (pending != nullptr) {
        std::lock_guard<std::mutex> lock(pending->mutex);
        pending->reply = std::to_string(status) + "\t" + payload;
        pending->done = true;
        pending->cv.notify_all();
    }
    napi_value result = nullptr;
    napi_get_undefined(env, &result);
    return result;
}

/* setAppearance(dark: number) */
napi_value SetAppearance(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int32_t dark = ReadInt(env, argc > 0 ? args[0] : nullptr, 0);
    if (g_lib.set_appearance != nullptr) {
        g_lib.set_appearance(dark);
    } else {
        g_has_pending_appearance = true;
        g_pending_appearance = dark;
    }
    napi_value result = nullptr;
    napi_get_undefined(env, &result);
    return result;
}

/* stats() -> string：Go 侧最近一次计时汇总（每 60 帧更新一行）。 */
napi_value Stats(napi_env env, napi_callback_info /*info*/) {
    std::string msg;
    if (g_lib.stats != nullptr) {
        char *p = g_lib.stats();
        if (p != nullptr) {
            msg = p;
            std::free(p);
        }
    }
    napi_value result = nullptr;
    napi_create_string_utf8(env, msg.c_str(), NAPI_AUTO_LENGTH, &result);
    return result;
}

napi_value LastError(napi_env env, napi_callback_info /*info*/) {
    std::string msg;
    if (g_lib.last_error != nullptr) {
        char *p = g_lib.last_error();
        if (p != nullptr) {
            msg = p;
            std::free(p);
        }
    }
    napi_value result = nullptr;
    napi_create_string_utf8(env, msg.c_str(), NAPI_AUTO_LENGTH, &result);
    return result;
}

}  // namespace

/* statusBarClick(): 状态栏图标左键点击 */
napi_value StatusBarClick(napi_env env, napi_callback_info info) {
    if (g_lib.status_bar_click != nullptr) {
        g_lib.status_bar_click();
    }
    napi_value result = nullptr;
    napi_get_undefined(env, &result);
    return result;
}

/* statusBarMenu(code: string): 状态栏右键菜单项点击 */
napi_value StatusBarMenu(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    std::string code = ReadString(env, argc > 0 ? args[0] : nullptr);
    if (g_lib.status_bar_menu != nullptr && !code.empty()) {
        g_lib.status_bar_menu(const_cast<char *>(code.c_str()));
    }
    napi_value result = nullptr;
    napi_get_undefined(env, &result);
    return result;
}

static napi_value Init(napi_env env, napi_value exports) {
    OH_LOG_Print(LOG_APP, LOG_INFO, kLogDomain, kTag, "libvivashell 加载完成（Viva on HarmonyOS spike）");
    napi_property_descriptor desc[] = {
        {"start", nullptr, Start, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"stop", nullptr, Stop, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"pointer", nullptr, Pointer, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"pointerEx", nullptr, PointerEx, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"key", nullptr, Key, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"scroll", nullptr, Scroll, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"resize", nullptr, Resize, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"attachWindowSurface", nullptr, AttachWindowSurface, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"windowClosed", nullptr, WindowClosed, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setScale", nullptr, SetScale, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setNextWindow", nullptr, SetNextWindow, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"takeNextWindow", nullptr, TakeNextWindow, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"textInputMeta", nullptr, TextInputMeta, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"textInputValue", nullptr, TextInputValue, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"textInputEvent", nullptr, TextInputEvent, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setHostHandler", nullptr, SetHostHandler, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setMaximized", nullptr, SetMaximized, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setMinimized", nullptr, SetMinimized, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"hostReply", nullptr, HostReply, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setAppearance", nullptr, SetAppearance, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setA11yContent", nullptr, SetA11yContent, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"stats", nullptr, Stats, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"lastError", nullptr, LastError, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"statusBarClick", nullptr, StatusBarClick, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"statusBarMenu", nullptr, StatusBarMenu, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
    return exports;
}

static napi_module g_module = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = Init,
    .nm_modname = "libvivashell",
    .nm_priv = nullptr,
    .reserved = {nullptr},
};

extern "C" __attribute__((constructor)) void RegisterVivaShell(void) {
    napi_module_register(&g_module);
}

#include <ace/xcomponent/native_interface_xcomponent.h>
#include <hilog/log.h>
#include <napi/native_api.h>

#include <cstdint>
#include <cstring>
#include <string>

#undef LOG_DOMAIN
#undef LOG_TAG
#define LOG_DOMAIN 0x1234
#define LOG_TAG "HorizonBridge"

extern "C" {
int32_t horizon_ohos_start(const char* files_dir);
void horizon_ohos_surface_created(void* native_window, uint64_t width, uint64_t height, double scale_factor);
void horizon_ohos_surface_changed(void* native_window, uint64_t width, uint64_t height, double scale_factor);
void horizon_ohos_surface_destroyed();
void horizon_ohos_touch(int32_t event_type, int32_t pointer_id, float x, float y);
void horizon_ohos_focus(int32_t focused);
void horizon_ohos_request_exit();
size_t horizon_ohos_get_status(char* buf, size_t buf_len);

void horizon_ohos_auth_set_client_id(const char* files_dir, const char* client_id);
void horizon_ohos_auth_start(const char* files_dir);
void horizon_ohos_auth_cancel();
void horizon_ohos_auth_sign_out();
void horizon_ohos_auth_restore(const char* files_dir, const char* profile_json, const char* secrets_json);
size_t horizon_ohos_auth_get_state(char* buf, size_t buf_len);
size_t horizon_ohos_auth_take_secrets(char* buf, size_t buf_len);

int32_t horizon_ohos_dl_start(const char* files_dir);
void horizon_ohos_dl_cancel();
size_t horizon_ohos_dl_get_state(const char* files_dir, char* buf, size_t buf_len);

void horizon_ohos_mouse_motion(double dx, double dy);
void horizon_ohos_mouse_button(int32_t button, int32_t pressed);
void horizon_ohos_key(int32_t code, int32_t pressed);
void horizon_ohos_text(const char* text);
int32_t horizon_ohos_ime_wanted();
void horizon_ohos_keyboard_height(uint32_t height_px);
int32_t horizon_ohos_import_resources_zip(const char* files_dir, const char* zip_path);
size_t horizon_ohos_import_get_state(char* buf, size_t buf_len);
int32_t horizon_ohos_registry_sync(const char* files_dir);
size_t horizon_ohos_registry_get_state(char* buf, size_t buf_len);
int32_t horizon_ohos_port_jar(const char* files_dir, const char* jar_path);
int32_t horizon_ohos_import_mrpack(const char* files_dir, const char* mrpack_path);
size_t horizon_ohos_port_get_state(char* buf, size_t buf_len);
}

static OH_NativeXComponent_Callback g_callback;
static double g_scale_factor = 3.0;
static std::string g_files_dir;
static bool g_surface_ready = false;
static bool g_auto_start = false;

static std::string GetUtf8Arg(napi_env env, napi_value val) {
    size_t len = 0;
    if (napi_get_value_string_utf8(env, val, nullptr, 0, &len) != napi_ok) {
        return {};
    }
    std::string out(len, '\0');
    napi_get_value_string_utf8(env, val, out.data(), len + 1, &len);
    return out;
}

static napi_value MakeUndefined(napi_env env) {
    napi_value undef = nullptr;
    napi_get_undefined(env, &undef);
    return undef;
}

static void OnSurfaceCreatedCB(OH_NativeXComponent* component, void* window) {
    OH_NativeXComponent_ExpectedRateRange rateRange{60, 120, 120};
    int32_t rateRc = OH_NativeXComponent_SetExpectedFrameRateRange(component, &rateRange);
    uint64_t width = 0;
    uint64_t height = 0;
    OH_NativeXComponent_GetXComponentSize(component, window, &width, &height);
    OH_LOG_INFO(LOG_APP, "OnSurfaceCreatedCB: %{public}llu x %{public}llu scale=%{public}.2f rateRc=%{public}d",
                static_cast<unsigned long long>(width),
                static_cast<unsigned long long>(height),
                g_scale_factor,
                rateRc);
    g_surface_ready = true;
    horizon_ohos_surface_created(window, width, height, g_scale_factor);
    if (g_auto_start && !g_files_dir.empty()) {
        horizon_ohos_start(g_files_dir.c_str());
    }
}

static void OnSurfaceChangedCB(OH_NativeXComponent* component, void* window) {
    uint64_t width = 0;
    uint64_t height = 0;
    OH_NativeXComponent_GetXComponentSize(component, window, &width, &height);
    horizon_ohos_surface_changed(window, width, height, g_scale_factor);
}

static void OnSurfaceDestroyedCB(OH_NativeXComponent* /*component*/, void* /*window*/) {
    OH_LOG_INFO(LOG_APP, "OnSurfaceDestroyedCB");
    g_surface_ready = false;
    horizon_ohos_surface_destroyed();
}

static void DispatchTouchEventCB(OH_NativeXComponent* component, void* window) {
    OH_NativeXComponent_TouchEvent touchEvent{};
    if (OH_NativeXComponent_GetTouchEvent(component, window, &touchEvent) != OH_NATIVEXCOMPONENT_RESULT_SUCCESS) {
        return;
    }
    if (touchEvent.numPoints > 0 && touchEvent.numPoints <= OH_NATIVE_XCOMPONENT_MAX_TOUCH_POINTS_NUMBER) {
        for (uint32_t i = 0; i < touchEvent.numPoints; ++i) {
            const OH_NativeXComponent_TouchPoint& pt = touchEvent.touchPoints[i];
            if (touchEvent.type == OH_NATIVEXCOMPONENT_MOVE || pt.id == touchEvent.id) {
                horizon_ohos_touch(static_cast<int32_t>(pt.type), pt.id, pt.x, pt.y);
            }
        }
    } else {
        horizon_ohos_touch(
            static_cast<int32_t>(touchEvent.type),
            touchEvent.id,
            touchEvent.x,
            touchEvent.y
        );
    }
}

static napi_value Configure(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value args[3] = {nullptr, nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc >= 1) {
        g_files_dir = GetUtf8Arg(env, args[0]);
    }
    if (argc >= 2) {
        double scale = 3.0;
        if (napi_get_value_double(env, args[1], &scale) == napi_ok && scale > 0.0) {
            g_scale_factor = scale;
        }
    }
    if (argc >= 3) {
        bool autoStart = false;
        if (napi_get_value_bool(env, args[2], &autoStart) == napi_ok) {
            g_auto_start = autoStart;
        }
    }
    OH_LOG_INFO(LOG_APP, "Configure: files_dir=%{public}s scale=%{public}.2f autoStart=%{public}d",
                g_files_dir.c_str(), g_scale_factor, g_auto_start ? 1 : 0);
    if (g_auto_start && g_surface_ready && !g_files_dir.empty()) {
        horizon_ohos_start(g_files_dir.c_str());
    }
    return MakeUndefined(env);
}

static napi_value StartEngine(napi_env env, napi_callback_info /*info*/) {
    g_auto_start = true;
    int32_t rc = -1;
    if (!g_files_dir.empty()) {
        rc = horizon_ohos_start(g_files_dir.c_str());
    }
    napi_value result = nullptr;
    napi_create_int32(env, rc, &result);
    return result;
}

static napi_value SetFocus(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    bool focused = true;
    if (argc >= 1) {
        napi_get_value_bool(env, args[0], &focused);
    }
    horizon_ohos_focus(focused ? 1 : 0);
    return MakeUndefined(env);
}

static napi_value GetStatus(napi_env env, napi_callback_info /*info*/) {
    char buf[512] = {0};
    horizon_ohos_get_status(buf, sizeof(buf));
    napi_value result = nullptr;
    napi_create_string_utf8(env, buf, NAPI_AUTO_LENGTH, &result);
    return result;
}

static napi_value AuthSetClientId(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc >= 1) {
        std::string cid = GetUtf8Arg(env, args[0]);
        horizon_ohos_auth_set_client_id(g_files_dir.c_str(), cid.c_str());
    }
    return MakeUndefined(env);
}

static napi_value AuthStart(napi_env env, napi_callback_info /*info*/) {
    horizon_ohos_auth_start(g_files_dir.c_str());
    return MakeUndefined(env);
}

static napi_value AuthCancel(napi_env env, napi_callback_info /*info*/) {
    horizon_ohos_auth_cancel();
    return MakeUndefined(env);
}

static napi_value AuthSignOut(napi_env env, napi_callback_info /*info*/) {
    horizon_ohos_auth_sign_out();
    return MakeUndefined(env);
}

static napi_value AuthRestore(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc >= 2) {
        std::string profile = GetUtf8Arg(env, args[0]);
        std::string secrets = GetUtf8Arg(env, args[1]);
        horizon_ohos_auth_restore(g_files_dir.c_str(), profile.c_str(), secrets.c_str());
    }
    return MakeUndefined(env);
}

static napi_value AuthGetState(napi_env env, napi_callback_info /*info*/) {
    char buf[4096] = {0};
    horizon_ohos_auth_get_state(buf, sizeof(buf));
    napi_value result = nullptr;
    napi_create_string_utf8(env, buf, NAPI_AUTO_LENGTH, &result);
    return result;
}

static napi_value AuthTakeSecrets(napi_env env, napi_callback_info /*info*/) {
    char buf[8192] = {0};
    horizon_ohos_auth_take_secrets(buf, sizeof(buf));
    napi_value result = nullptr;
    napi_create_string_utf8(env, buf, NAPI_AUTO_LENGTH, &result);
    std::memset(buf, 0, sizeof(buf));
    return result;
}

static napi_value DlStart(napi_env env, napi_callback_info /*info*/) {
    int32_t rc = horizon_ohos_dl_start(g_files_dir.c_str());
    napi_value result = nullptr;
    napi_create_int32(env, rc, &result);
    return result;
}

static napi_value DlCancel(napi_env env, napi_callback_info /*info*/) {
    horizon_ohos_dl_cancel();
    return MakeUndefined(env);
}

static napi_value DlGetState(napi_env env, napi_callback_info /*info*/) {
    char buf[2048] = {0};
    horizon_ohos_dl_get_state(g_files_dir.c_str(), buf, sizeof(buf));
    napi_value result = nullptr;
    napi_create_string_utf8(env, buf, NAPI_AUTO_LENGTH, &result);
    return result;
}

static napi_value SendMouseMotion(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    double dx = 0.0;
    double dy = 0.0;
    if (argc >= 2) {
        napi_get_value_double(env, args[0], &dx);
        napi_get_value_double(env, args[1], &dy);
        horizon_ohos_mouse_motion(dx, dy);
    }
    return MakeUndefined(env);
}

static napi_value SendMouseButton(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int32_t button = 0;
    bool pressed = false;
    if (argc >= 2) {
        napi_get_value_int32(env, args[0], &button);
        napi_get_value_bool(env, args[1], &pressed);
        horizon_ohos_mouse_button(button, pressed ? 1 : 0);
    }
    return MakeUndefined(env);
}

static napi_value SendKey(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int32_t code = 0;
    bool pressed = false;
    if (argc >= 2) {
        napi_get_value_int32(env, args[0], &code);
        napi_get_value_bool(env, args[1], &pressed);
        horizon_ohos_key(code, pressed ? 1 : 0);
    }
    return MakeUndefined(env);
}

static napi_value SendText(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc >= 1) {
        std::string text = GetUtf8Arg(env, args[0]);
        horizon_ohos_text(text.c_str());
    }
    return MakeUndefined(env);
}

static napi_value IsImeWanted(napi_env env, napi_callback_info /*info*/) {
    napi_value result = nullptr;
    napi_get_boolean(env, horizon_ohos_ime_wanted() != 0, &result);
    return result;
}

static napi_value SetKeyboardHeight(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc >= 1) {
        double h = 0.0;
        if (napi_get_value_double(env, args[0], &h) == napi_ok && h >= 0.0) {
            horizon_ohos_keyboard_height(static_cast<uint32_t>(h));
        }
    }
    return MakeUndefined(env);
}

static napi_value RequestExit(napi_env env, napi_callback_info /*info*/) {
    horizon_ohos_request_exit();
    return MakeUndefined(env);
}

static napi_value ImportResourcesZip(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int32_t rc = -1;
    if (argc >= 1) {
        std::string zipPath = GetUtf8Arg(env, args[0]);
        rc = horizon_ohos_import_resources_zip(g_files_dir.c_str(), zipPath.c_str());
    }
    napi_value result = nullptr;
    napi_create_int32(env, rc, &result);
    return result;
}

static napi_value ImportGetState(napi_env env, napi_callback_info /*info*/) {
    char buf[2048] = {0};
    horizon_ohos_import_get_state(buf, sizeof(buf));
    napi_value result = nullptr;
    napi_create_string_utf8(env, buf, NAPI_AUTO_LENGTH, &result);
    return result;
}

static napi_value RegistrySync(napi_env env, napi_callback_info /*info*/) {
    int32_t rc = horizon_ohos_registry_sync(g_files_dir.c_str());
    napi_value result = nullptr;
    napi_create_int32(env, rc, &result);
    return result;
}

static napi_value RegistryGetState(napi_env env, napi_callback_info /*info*/) {
    char buf[2048] = {0};
    horizon_ohos_registry_get_state(buf, sizeof(buf));
    napi_value result = nullptr;
    napi_create_string_utf8(env, buf, NAPI_AUTO_LENGTH, &result);
    return result;
}

static napi_value PortJar(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int32_t rc = -1;
    if (argc >= 1) {
        std::string path = GetUtf8Arg(env, args[0]);
        rc = horizon_ohos_port_jar(g_files_dir.c_str(), path.c_str());
    }
    napi_value result = nullptr;
    napi_create_int32(env, rc, &result);
    return result;
}

static napi_value ImportMrpack(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int32_t rc = -1;
    if (argc >= 1) {
        std::string path = GetUtf8Arg(env, args[0]);
        rc = horizon_ohos_import_mrpack(g_files_dir.c_str(), path.c_str());
    }
    napi_value result = nullptr;
    napi_create_int32(env, rc, &result);
    return result;
}

static napi_value PortGetState(napi_env env, napi_callback_info /*info*/) {
    char buf[4096] = {0};
    horizon_ohos_port_get_state(buf, sizeof(buf));
    napi_value result = nullptr;
    napi_create_string_utf8(env, buf, NAPI_AUTO_LENGTH, &result);
    return result;
}

static napi_value Init(napi_env env, napi_value exports) {
    napi_property_descriptor desc[] = {
        {"configure", nullptr, Configure, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"startEngine", nullptr, StartEngine, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setFocus", nullptr, SetFocus, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getStatus", nullptr, GetStatus, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"authSetClientId", nullptr, AuthSetClientId, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"authStart", nullptr, AuthStart, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"authCancel", nullptr, AuthCancel, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"authSignOut", nullptr, AuthSignOut, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"authRestore", nullptr, AuthRestore, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"authGetState", nullptr, AuthGetState, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"authTakeSecrets", nullptr, AuthTakeSecrets, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"dlStart", nullptr, DlStart, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"dlCancel", nullptr, DlCancel, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"dlGetState", nullptr, DlGetState, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"sendMouseMotion", nullptr, SendMouseMotion, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"sendMouseButton", nullptr, SendMouseButton, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"sendKey", nullptr, SendKey, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"sendText", nullptr, SendText, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"isImeWanted", nullptr, IsImeWanted, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setKeyboardHeight", nullptr, SetKeyboardHeight, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"requestExit", nullptr, RequestExit, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"importResourcesZip", nullptr, ImportResourcesZip, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"importGetState", nullptr, ImportGetState, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"registrySync", nullptr, RegistrySync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"registryGetState", nullptr, RegistryGetState, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"portJar", nullptr, PortJar, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"importMrpack", nullptr, ImportMrpack, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"portGetState", nullptr, PortGetState, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);

    napi_value exportInstance = nullptr;
    if (napi_get_named_property(env, exports, OH_NATIVE_XCOMPONENT_OBJ, &exportInstance) == napi_ok) {
        OH_NativeXComponent* nativeXComponent = nullptr;
        if (napi_unwrap(env, exportInstance, reinterpret_cast<void**>(&nativeXComponent)) == napi_ok &&
            nativeXComponent != nullptr) {
            g_callback.OnSurfaceCreated = OnSurfaceCreatedCB;
            g_callback.OnSurfaceChanged = OnSurfaceChangedCB;
            g_callback.OnSurfaceDestroyed = OnSurfaceDestroyedCB;
            g_callback.DispatchTouchEvent = DispatchTouchEventCB;
            OH_NativeXComponent_RegisterCallback(nativeXComponent, &g_callback);
            OH_LOG_INFO(LOG_APP, "Registered XComponent callback for Horizon");
        }
    }
    return exports;
}

static napi_module horizonBridgeModule = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = Init,
    .nm_modname = "horizon_bridge",
    .nm_priv = nullptr,
    .reserved = {0},
};

extern "C" __attribute__((constructor)) void RegisterHorizonBridgeModule(void) {
    napi_module_register(&horizonBridgeModule);
}

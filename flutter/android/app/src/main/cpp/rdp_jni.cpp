#include <jni.h>
#include <android/log.h>
#include <dlfcn.h>
#include <android/native_window.h>
#include <android/native_window_jni.h>
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdlib>
#include <cstring>
#include <map>
#include <mutex>
#include <string>
#include <strings.h>
#include <thread>
#include <unistd.h>
#include <vector>

#if !defined(USE_FREERDP_STUB)
#include <freerdp/freerdp.h>
#include <freerdp/client.h>
#include <freerdp/gdi/gdi.h>
#include <freerdp/gdi/gfx.h>
#include <freerdp/graphics.h>
#include <freerdp/codec/color.h>
#include <freerdp/addin.h>
#include <freerdp/client/channels.h>
#include <freerdp/client/cmdline.h>
#include <freerdp/client/disp.h>
#include <freerdp/channels/disp.h>
#include <freerdp/client/rdpgfx.h>
#include <freerdp/channels/rdpgfx.h>
#include <freerdp/client/cliprdr.h>
#include <freerdp/channels/cliprdr.h>
#include <freerdp/client/rdpei.h>
#include <freerdp/channels/rdpei.h>
#include <freerdp/event.h>
#include <freerdp/error.h>
#include <winpr/wlog.h>
#include <openssl/core.h>
#include <openssl/provider.h>
#include <openssl/err.h>
#endif

#define LOG_TAG "RdpCastJNI"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, LOG_TAG, __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, __VA_ARGS__)
#define PERF_LOG(...) __android_log_print(ANDROID_LOG_INFO, "RDP_PERF", __VA_ARGS__)

struct RdpContextHolder {
    JavaVM* jvm = nullptr;
    jobject callbackObj = nullptr;
    std::mutex windowMutex;
    ANativeWindow* window = nullptr;
    ANativeWindow* lastBufferWindow = nullptr;
    int lastBufferWidth = 0;
    int lastBufferHeight = 0;
    int surfaceWidth = 0;
    int surfaceHeight = 0;
    std::atomic<int> desktopWidth{1920};
    std::atomic<int> desktopHeight{1080};
    std::mutex dispMutex;
    bool dispCapsReady = false;
    bool hasPendingDispResize = false;
    int pendingDispWidth = 0;
    int pendingDispHeight = 0;
    int pendingDispDpi = 100;
    std::atomic<int> stubCursorX{960};
    std::atomic<int> stubCursorY{540};
    std::atomic<bool> codecFallbackRequested{false};
    std::atomic<bool> desiredOutputSuppressed{false};
    std::atomic<bool> firstFrameShown{false};
    std::chrono::steady_clock::time_point connectStart{};
    std::atomic<bool> running{false};
    std::thread worker;
#if !defined(USE_FREERDP_STUB)
    std::mutex instanceMutex;
    freerdp* instance = nullptr;
    DispClientContext* disp = nullptr;
    RdpgfxClientContext* gfx = nullptr;
    std::mutex clipMutex;
    CliprdrClientContext* cliprdr = nullptr;
    bool clipReady = false;
    int clipboardScope = 0;
    bool clipServerSupportsLock = false;
    UINT32 clipRequestedFormatId = 0;
    UINT32 remotePngFormatId = 0;
    UINT32 remoteDibFormatId = 0;
    UINT32 remoteFileGroupFormatId = 0;
    UINT32 remoteFileContentsFormatId = 0;
    bool remoteImageIsPng = false;
    UINT32 remoteClipDataId = 1;
    bool remoteClipLocked = false;
    int localClipKind = 0; // 0=NONE, 1=TEXT, 2=IMAGE, 3=FILES
    std::string localClipTextUtf8;
    std::vector<uint8_t> localImagePng;
    struct LocalFileEntry {
        std::string nameUtf8;
        int64_t size = 0;
        int fd = -1;
    };
    std::vector<LocalFileEntry> localFiles;
    std::map<UINT32, std::vector<LocalFileEntry>> lockedLocalSnapshots;
    RdpeiClientContext* rdpei = nullptr;
    bool ignoreCert = true;
#endif
};

static long long elapsedMs(const RdpContextHolder* ctx) {
    if (!ctx || ctx->connectStart.time_since_epoch().count() == 0) return 0;
    return std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now() - ctx->connectStart).count();
}

static double elapsedSec(const RdpContextHolder* ctx) {
    return elapsedMs(ctx) / 1000.0;
}

static JNIEnv* getEnv(RdpContextHolder* ctx, bool* attached) {
    *attached = false;
    if (!ctx || !ctx->jvm) return nullptr;
    JNIEnv* env = nullptr;
    if (ctx->jvm->GetEnv(reinterpret_cast<void**>(&env), JNI_VERSION_1_6) != JNI_OK) {
        if (ctx->jvm->AttachCurrentThread(&env, nullptr) != JNI_OK) return nullptr;
        *attached = true;
    }
    return env;
}

static void clearJniException(JNIEnv* env, const char* where) {
    if (env && env->ExceptionCheck()) {
        LOGE("JNI exception in %s", where ? where : "unknown");
        env->ExceptionDescribe();
        env->ExceptionClear();
    }
}

static void notifyState(RdpContextHolder* ctx, int state, const char* msg) {
    LOGI("notifyState(%d): %s", state, msg ? msg : "");
    if (!ctx || !ctx->callbackObj) return;
    bool attached = false;
    JNIEnv* env = getEnv(ctx, &attached);
    if (!env) return;
    jclass cls = env->GetObjectClass(ctx->callbackObj);
    jmethodID mid = env->GetMethodID(cls, "onConnectionStateChanged", "(ILjava/lang/String;)V");
    clearJniException(env, "notifyState/GetMethodID");
    if (mid) {
        jstring jmsg = env->NewStringUTF(msg ? msg : "");
        env->CallVoidMethod(ctx->callbackObj, mid, state, jmsg);
        clearJniException(env, "notifyState/CallVoidMethod");
        env->DeleteLocalRef(jmsg);
    }
    env->DeleteLocalRef(cls);
    if (attached) ctx->jvm->DetachCurrentThread();
}

static void notifyRemoteClipboard(RdpContextHolder* ctx, const char* text) {
    if (!ctx || !ctx->callbackObj || !text) return;
    bool attached = false;
    JNIEnv* env = getEnv(ctx, &attached);
    if (!env) return;
    jclass cls = env->GetObjectClass(ctx->callbackObj);
    jmethodID mid = env->GetMethodID(cls, "onRemoteClipboardText", "(Ljava/lang/String;)V");
    clearJniException(env, "notifyRemoteClipboard/GetMethodID");
    if (mid) {
        jstring jtxt = env->NewStringUTF(text);
        env->CallVoidMethod(ctx->callbackObj, mid, jtxt);
        clearJniException(env, "notifyRemoteClipboard/CallVoidMethod");
        env->DeleteLocalRef(jtxt);
    }
    env->DeleteLocalRef(cls);
    if (attached) ctx->jvm->DetachCurrentThread();
}

static void notifyRemoteImageAvailable(RdpContextHolder* ctx, UINT32 formatId, bool isPng) {
    if (!ctx || !ctx->callbackObj) return;
    bool attached = false;
    JNIEnv* env = getEnv(ctx, &attached);
    if (!env) return;
    jclass cls = env->GetObjectClass(ctx->callbackObj);
    jmethodID mid = env->GetMethodID(cls, "onRemoteImageAvailable", "(IZ)V");
    if (mid) {
        env->CallVoidMethod(ctx->callbackObj, mid, static_cast<jint>(formatId), isPng ? JNI_TRUE : JNI_FALSE);
    }
    env->DeleteLocalRef(cls);
    if (attached) ctx->jvm->DetachCurrentThread();
}

static void notifyRemoteImageData(RdpContextHolder* ctx, const uint8_t* data, uint32_t len, bool isPng) {
    if (!ctx || !ctx->callbackObj || !data || len == 0) return;
    bool attached = false;
    JNIEnv* env = getEnv(ctx, &attached);
    if (!env) return;
    jclass cls = env->GetObjectClass(ctx->callbackObj);
    jmethodID mid = env->GetMethodID(cls, "onRemoteImageData", "([BZ)V");
    if (mid) {
        jbyteArray arr = env->NewByteArray(static_cast<jsize>(len));
        if (arr) {
            env->SetByteArrayRegion(arr, 0, static_cast<jsize>(len), reinterpret_cast<const jbyte*>(data));
            env->CallVoidMethod(ctx->callbackObj, mid, arr, isPng ? JNI_TRUE : JNI_FALSE);
            env->DeleteLocalRef(arr);
        }
    }
    env->DeleteLocalRef(cls);
    if (attached) ctx->jvm->DetachCurrentThread();
}

static void notifyRemoteFileListAvailable(RdpContextHolder* ctx,
                                          const std::vector<std::string>& names,
                                          const std::vector<int64_t>& sizes,
                                          const std::vector<bool>& isDirs) {
    if (!ctx || !ctx->callbackObj || names.empty()) return;
    bool attached = false;
    JNIEnv* env = getEnv(ctx, &attached);
    if (!env) return;
    jclass cls = env->GetObjectClass(ctx->callbackObj);
    jmethodID mid = env->GetMethodID(cls, "onRemoteFileListAvailable", "([Ljava/lang/String;[J[Z)V");
    if (mid) {
        jclass strCls = env->FindClass("java/lang/String");
        jobjectArray nameArr = env->NewObjectArray(static_cast<jsize>(names.size()), strCls, nullptr);
        jlongArray sizeArr = env->NewLongArray(static_cast<jsize>(sizes.size()));
        jbooleanArray dirArr = env->NewBooleanArray(static_cast<jsize>(isDirs.size()));
        for (size_t i = 0; i < names.size(); ++i) {
            jstring s = env->NewStringUTF(names[i].c_str());
            env->SetObjectArrayElement(nameArr, static_cast<jsize>(i), s);
            env->DeleteLocalRef(s);
        }
        env->SetLongArrayRegion(sizeArr, 0, static_cast<jsize>(sizes.size()),
                                reinterpret_cast<const jlong*>(sizes.data()));
        std::vector<jboolean> jdirs(isDirs.size());
        for (size_t i = 0; i < isDirs.size(); ++i) jdirs[i] = isDirs[i] ? JNI_TRUE : JNI_FALSE;
        env->SetBooleanArrayRegion(dirArr, 0, static_cast<jsize>(jdirs.size()), jdirs.data());
        env->CallVoidMethod(ctx->callbackObj, mid, nameArr, sizeArr, dirArr);
        env->DeleteLocalRef(nameArr);
        env->DeleteLocalRef(sizeArr);
        env->DeleteLocalRef(dirArr);
        env->DeleteLocalRef(strCls);
    }
    env->DeleteLocalRef(cls);
    if (attached) ctx->jvm->DetachCurrentThread();
}

static void notifyRemoteFileChunk(RdpContextHolder* ctx, UINT32 streamId, bool ok, const uint8_t* data, UINT32 len) {
    if (!ctx || !ctx->callbackObj) return;
    bool attached = false;
    JNIEnv* env = getEnv(ctx, &attached);
    if (!env) return;
    jclass cls = env->GetObjectClass(ctx->callbackObj);
    jmethodID mid = env->GetMethodID(cls, "onRemoteFileChunk", "(IZ[B)V");
    if (mid) {
        jbyteArray arr = nullptr;
        if (ok && data && len > 0) {
            arr = env->NewByteArray(static_cast<jsize>(len));
            if (arr) {
                env->SetByteArrayRegion(arr, 0, static_cast<jsize>(len), reinterpret_cast<const jbyte*>(data));
            }
        }
        env->CallVoidMethod(ctx->callbackObj, mid, static_cast<jint>(streamId), ok ? JNI_TRUE : JNI_FALSE, arr);
        if (arr) env->DeleteLocalRef(arr);
    }
    env->DeleteLocalRef(cls);
    if (attached) ctx->jvm->DetachCurrentThread();
}

static void notifyPointerUpdated(RdpContextHolder* ctx, int mode, int w, int h, int hotX, int hotY,
                                 const uint8_t* rgba, size_t len) {
    if (!ctx || !ctx->callbackObj) return;
    bool attached = false;
    JNIEnv* env = getEnv(ctx, &attached);
    if (!env) return;
    jclass cls = env->GetObjectClass(ctx->callbackObj);
    jmethodID mid = env->GetMethodID(cls, "onPointerUpdated", "(IIIII[B)V");
    clearJniException(env, "notifyPointerUpdated/GetMethodID");
    if (mid) {
        jbyteArray arr = nullptr;
        if (rgba && len > 0) {
            arr = env->NewByteArray(static_cast<jsize>(len));
            if (arr) {
                env->SetByteArrayRegion(arr, 0, static_cast<jsize>(len),
                                        reinterpret_cast<const jbyte*>(rgba));
            }
        }
        env->CallVoidMethod(ctx->callbackObj, mid, mode, w, h, hotX, hotY, arr);
        clearJniException(env, "notifyPointerUpdated/CallVoidMethod");
        if (arr) env->DeleteLocalRef(arr);
    }
    env->DeleteLocalRef(cls);
    if (attached) ctx->jvm->DetachCurrentThread();
}

static void notifyPointerPosition(RdpContextHolder* ctx, int x, int y) {
    if (!ctx || !ctx->callbackObj) return;
    bool attached = false;
    JNIEnv* env = getEnv(ctx, &attached);
    if (!env) return;
    jclass cls = env->GetObjectClass(ctx->callbackObj);
    jmethodID mid = env->GetMethodID(cls, "onPointerPosition", "(II)V");
    clearJniException(env, "notifyPointerPosition/GetMethodID");
    if (mid) {
        env->CallVoidMethod(ctx->callbackObj, mid, x, y);
        clearJniException(env, "notifyPointerPosition/CallVoidMethod");
    }
    env->DeleteLocalRef(cls);
    if (attached) ctx->jvm->DetachCurrentThread();
}

static void notifyDesktopResized(RdpContextHolder* ctx, int width, int height) {
    if (!ctx || !ctx->callbackObj) return;
    bool attached = false;
    JNIEnv* env = getEnv(ctx, &attached);
    if (!env) return;
    jclass cls = env->GetObjectClass(ctx->callbackObj);
    jmethodID mid = env->GetMethodID(cls, "onDesktopResized", "(II)V");
    clearJniException(env, "notifyDesktopResized/GetMethodID");
    if (mid) {
        env->CallVoidMethod(ctx->callbackObj, mid, width, height);
        clearJniException(env, "notifyDesktopResized/CallVoidMethod");
    }
    env->DeleteLocalRef(cls);
    if (attached) ctx->jvm->DetachCurrentThread();
}

static std::atomic<uint64_t> g_rdp_frame_count{0};

static void renderBufferToWindow(RdpContextHolder* ctx, const uint8_t* src, int w, int h, int srcStride) {
    std::lock_guard<std::mutex> lock(ctx->windowMutex);
    if (!ctx->window || !src || w <= 0 || h <= 0) return;

    if (ctx->window != ctx->lastBufferWindow || w != ctx->lastBufferWidth || h != ctx->lastBufferHeight) {
        LOGI("ANativeWindow_setBuffersGeometry: win=%p (prev=%p) %dx%d (prev=%dx%d)",
             (void*)ctx->window, (void*)ctx->lastBufferWindow,
             w, h, ctx->lastBufferWidth, ctx->lastBufferHeight);
        ANativeWindow_setBuffersGeometry(ctx->window, w, h, WINDOW_FORMAT_RGBA_8888);
        ctx->lastBufferWindow = ctx->window;
        ctx->lastBufferWidth = w;
        ctx->lastBufferHeight = h;
    }
    ANativeWindow_Buffer buffer;
    if (ANativeWindow_lock(ctx->window, &buffer, nullptr) != 0) return;

    uint8_t* dst = static_cast<uint8_t*>(buffer.bits);
    int copyH = std::min(h, buffer.height);
    int copyWBytes = std::min(w, buffer.width) * 4;
    for (int y = 0; y < copyH; ++y) {
        std::memcpy(dst + y * buffer.stride * 4, src + y * srcStride, copyWBytes);
    }
    ANativeWindow_unlockAndPost(ctx->window);
    g_rdp_frame_count.fetch_add(1, std::memory_order_relaxed);
    if (!ctx->firstFrameShown.exchange(true, std::memory_order_acq_rel)) {
        PERF_LOG("[RDP_PERF] stage=FREERDP_FIRST_FRAME_POSTED t_ms=%lld size=%dx%d",
                 elapsedMs(ctx), w, h);
        notifyState(ctx, 2, "已连接");
    }
}

#if !defined(USE_FREERDP_STUB)
struct CustomRdpContext {
    rdpClientContext common;
    RdpContextHolder* holder;
};

// 回调声明（定义在下方）
static BOOL onPreConnect(freerdp* instance);
static BOOL onPostConnect(freerdp* instance);
static void onPostDisconnect(freerdp* instance);
static DWORD onVerifyCertificateEx(freerdp*, const char*, UINT16, const char*, const char*,
                                   const char*, const char*, DWORD);
static DWORD onVerifyChangedCertificateEx(freerdp*, const char*, UINT16, const char*, const char*,
                                          const char*, const char*, const char*, const char*,
                                          const char*, DWORD);

// 参照 FreeRDP 官方 Android 客户端，通过 RDP_CLIENT_ENTRY_POINTS + freerdp_client_context_new()
// 创建 context，使 client/common 完整管理通道（rddynvc/GFX）与 pubSub 事件。
// 之前手动 freerdp_new()+freerdp_context_new() 导致 RDPGFX 动态通道的
// ChannelConnected 事件无法到达，gdi_graphics_pipeline_init 从未执行。
static BOOL rdpClientNew(freerdp* instance, rdpContext* /*context*/) {
    instance->PreConnect = onPreConnect;
    instance->PostConnect = onPostConnect;
    instance->PostDisconnect = onPostDisconnect;
    instance->VerifyCertificateEx = onVerifyCertificateEx;
    instance->VerifyChangedCertificateEx = onVerifyChangedCertificateEx;
    return TRUE;
}

static void rdpClientFree(freerdp* /*instance*/, rdpContext* /*context*/) {
}

static int RdpClientEntry(RDP_CLIENT_ENTRY_POINTS* p) {
    if (!p) return -1;
    memset(p, 0, sizeof(RDP_CLIENT_ENTRY_POINTS));
    p->Version = RDP_CLIENT_INTERFACE_VERSION;
    p->Size = sizeof(RDP_CLIENT_ENTRY_POINTS_V1);
    p->ContextSize = sizeof(CustomRdpContext);
    p->ClientNew = rdpClientNew;
    p->ClientFree = rdpClientFree;
    return 0;
}

// 通过 client/common 创建完整 context（含 rdpClientContext + 通道管理 + pubSub），
// 供首次连接与重连复用。
static bool ensureContext(RdpContextHolder* ctx) {
    if (ctx->instance && ctx->instance->context) return true;
    RDP_CLIENT_ENTRY_POINTS entryPoints;
    RdpClientEntry(&entryPoints);
    rdpContext* rdpCtx = freerdp_client_context_new(&entryPoints);
    if (!rdpCtx || !rdpCtx->instance) {
        LOGE("freerdp_client_context_new failed");
        return false;
    }
    ctx->instance = rdpCtx->instance;
    reinterpret_cast<CustomRdpContext*>(rdpCtx)->holder = ctx;
    LOGI("freerdp_client_context_new OK, instance=%p", (void*)ctx->instance);
    return true;
}

// client context 由 freerdp_client_context_new 分配，须在 worker 线程退出后统一释放。
static void releaseContext(RdpContextHolder* ctx) {
    freerdp* inst = nullptr;
    {
        std::lock_guard<std::mutex> lock(ctx->instanceMutex);
        inst = ctx->instance;
        ctx->instance = nullptr;
    }
    if (inst && inst->context) {
        freerdp_client_context_free(inst->context);
    }
}

static constexpr UINT32 RDP_CF_TEXT = 1;
static constexpr UINT32 RDP_CF_OEMTEXT = 7;
static constexpr UINT32 RDP_CF_UNICODETEXT = 13;

static std::vector<uint8_t> utf8ToUtf16LeWithCrlfNull(const std::string& utf8) {
    std::vector<uint8_t> out;
    out.reserve(utf8.size() * 2 + 4);
    auto appendU16 = [&out](uint16_t ch) {
        out.push_back(static_cast<uint8_t>(ch & 0xFF));
        out.push_back(static_cast<uint8_t>((ch >> 8) & 0xFF));
    };
    size_t i = 0;
    const size_t n = utf8.size();
    while (i < n) {
        uint32_t cp = 0xFFFD;
        uint8_t c = static_cast<uint8_t>(utf8[i]);
        if (c < 0x80) {
            cp = c;
            i += 1;
        } else if ((c & 0xE0) == 0xC0 && i + 1 < n) {
            cp = ((c & 0x1F) << 6) | (static_cast<uint8_t>(utf8[i + 1]) & 0x3F);
            i += 2;
        } else if ((c & 0xF0) == 0xE0 && i + 2 < n) {
            cp = ((c & 0x0F) << 12) |
                 ((static_cast<uint8_t>(utf8[i + 1]) & 0x3F) << 6) |
                 (static_cast<uint8_t>(utf8[i + 2]) & 0x3F);
            i += 3;
        } else if ((c & 0xF8) == 0xF0 && i + 3 < n) {
            cp = ((c & 0x07) << 18) |
                 ((static_cast<uint8_t>(utf8[i + 1]) & 0x3F) << 12) |
                 ((static_cast<uint8_t>(utf8[i + 2]) & 0x3F) << 6) |
                 (static_cast<uint8_t>(utf8[i + 3]) & 0x3F);
            i += 4;
        } else {
            i += 1;
        }
        if (cp == '\n') {
            bool prevCr = out.size() >= 2 && out[out.size() - 2] == '\r' && out[out.size() - 1] == 0;
            if (!prevCr) appendU16('\r');
            appendU16('\n');
        } else if (cp <= 0xFFFF) {
            appendU16(static_cast<uint16_t>(cp));
        } else if (cp <= 0x10FFFF) {
            uint32_t v = cp - 0x10000;
            appendU16(static_cast<uint16_t>(0xD800 + (v >> 10)));
            appendU16(static_cast<uint16_t>(0xDC00 + (v & 0x3FF)));
        }
    }
    appendU16(0);
    return out;
}

static std::string utf8WithCrlfNull(const std::string& utf8) {
    std::string out;
    out.reserve(utf8.size() + 8);
    for (size_t i = 0; i < utf8.size(); ++i) {
        char ch = utf8[i];
        if (ch == '\n' && (i == 0 || utf8[i - 1] != '\r')) {
            out.push_back('\r');
        }
        out.push_back(ch);
    }
    out.push_back('\0');
    return out;
}

static std::string utf16LeToUtf8(const uint8_t* data, uint32_t size) {
    std::string out;
    if (!data || size < 2) return out;
    out.reserve(size / 2);
    auto appendUtf8 = [&out](uint32_t cp) {
        if (cp == '\r') return;
        if (cp < 0x80) {
            out.push_back(static_cast<char>(cp));
        } else if (cp < 0x800) {
            out.push_back(static_cast<char>(0xC0 | (cp >> 6)));
            out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
        } else if (cp < 0x10000) {
            out.push_back(static_cast<char>(0xE0 | (cp >> 12)));
            out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
            out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
        } else if (cp <= 0x10FFFF) {
            out.push_back(static_cast<char>(0xF0 | (cp >> 18)));
            out.push_back(static_cast<char>(0x80 | ((cp >> 12) & 0x3F)));
            out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
            out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
        }
    };
    uint32_t i = 0;
    while (i + 1 < size) {
        uint16_t w1 = static_cast<uint16_t>(data[i]) | (static_cast<uint16_t>(data[i + 1]) << 8);
        i += 2;
        if (w1 == 0) break;
        if (w1 >= 0xD800 && w1 <= 0xDBFF && i + 1 < size) {
            uint16_t w2 = static_cast<uint16_t>(data[i]) | (static_cast<uint16_t>(data[i + 1]) << 8);
            if (w2 >= 0xDC00 && w2 <= 0xDFFF) {
                i += 2;
                uint32_t cp = 0x10000 + ((static_cast<uint32_t>(w1 - 0xD800) << 10) | (w2 - 0xDC00));
                appendUtf8(cp);
                continue;
            }
        }
        appendUtf8(w1);
    }
    return out;
}

static constexpr UINT32 RDP_CF_DIB = 8;
static constexpr UINT32 RDP_CF_DIBV5 = 17;
static constexpr UINT32 CLIENT_FMT_PNG = 0xC001;
static constexpr UINT32 CLIENT_FMT_FILE_GROUP_W = 0xC002;
static constexpr UINT32 CLIENT_FMT_FILE_CONTENTS = 0xC003;
static constexpr DWORD WIN_FILE_ATTR_DIRECTORY = 0x00000010;

static void closeFileEntries(std::vector<RdpContextHolder::LocalFileEntry>& entries) {
    for (auto& e : entries) {
        if (e.fd >= 0) {
            close(e.fd);
            e.fd = -1;
        }
    }
    entries.clear();
}

static void clearAllClipboardData(RdpContextHolder* holder) {
    if (!holder) return;
    holder->localClipTextUtf8.clear();
    holder->localImagePng.clear();
    closeFileEntries(holder->localFiles);
    for (auto& kv : holder->lockedLocalSnapshots) {
        closeFileEntries(kv.second);
    }
    holder->lockedLocalSnapshots.clear();
    holder->localClipKind = 0;
}

static void utf8ToWinFileName(const std::string& utf8, WCHAR* dst, size_t maxWchars) {
    if (!dst || maxWchars == 0) return;
    size_t outIdx = 0;
    size_t i = 0;
    const size_t n = utf8.size();
    while (i < n && outIdx + 1 < maxWchars) {
        uint32_t cp = 0xFFFD;
        uint8_t c = static_cast<uint8_t>(utf8[i]);
        if (c < 0x80) {
            cp = (c == '/') ? '\\' : c;
            i += 1;
        } else if ((c & 0xE0) == 0xC0 && i + 1 < n) {
            cp = ((c & 0x1F) << 6) | (static_cast<uint8_t>(utf8[i + 1]) & 0x3F);
            i += 2;
        } else if ((c & 0xF0) == 0xE0 && i + 2 < n) {
            cp = ((c & 0x0F) << 12) |
                 ((static_cast<uint8_t>(utf8[i + 1]) & 0x3F) << 6) |
                 (static_cast<uint8_t>(utf8[i + 2]) & 0x3F);
            i += 3;
        } else if ((c & 0xF8) == 0xF0 && i + 3 < n) {
            cp = ((c & 0x07) << 18) |
                 ((static_cast<uint8_t>(utf8[i + 1]) & 0x3F) << 12) |
                 ((static_cast<uint8_t>(utf8[i + 2]) & 0x3F) << 6) |
                 (static_cast<uint8_t>(utf8[i + 3]) & 0x3F);
            i += 4;
        } else {
            i += 1;
        }
        if (cp <= 0xFFFF) {
            dst[outIdx++] = static_cast<WCHAR>(cp);
        } else if (cp <= 0x10FFFF && outIdx + 2 < maxWchars) {
            uint32_t v = cp - 0x10000;
            dst[outIdx++] = static_cast<WCHAR>(0xD800 + (v >> 10));
            dst[outIdx++] = static_cast<WCHAR>(0xDC00 + (v & 0x3FF));
        }
    }
    dst[outIdx] = 0;
}

static std::string winFileNameToUtf8(const WCHAR* src, size_t maxWchars) {
    if (!src) return {};
    std::string utf8 = utf16LeToUtf8(reinterpret_cast<const uint8_t*>(src),
                                     static_cast<uint32_t>(maxWchars * sizeof(WCHAR)));
    for (char& ch : utf8) {
        if (ch == '\\') ch = '/';
    }
    return utf8;
}

static void sendClipClientFormatList(CliprdrClientContext* clip, RdpContextHolder* holder) {
    if (!clip || !clip->ClientFormatList || !holder) return;
    int kind = 0;
    {
        std::lock_guard<std::mutex> lock(holder->clipMutex);
        kind = holder->localClipKind;
    }
    if (kind == 1) {
        CLIPRDR_FORMAT formats[2]{};
        formats[0].formatId = RDP_CF_UNICODETEXT;
        formats[1].formatId = RDP_CF_TEXT;
        CLIPRDR_FORMAT_LIST list{};
        list.numFormats = 2;
        list.formats = formats;
        clip->ClientFormatList(clip, &list);
    } else if (kind == 2) {
        char pngName[] = "PNG";
        CLIPRDR_FORMAT formats[1]{};
        formats[0].formatId = CLIENT_FMT_PNG;
        formats[0].formatName = pngName;
        CLIPRDR_FORMAT_LIST list{};
        list.numFormats = 1;
        list.formats = formats;
        clip->ClientFormatList(clip, &list);
    } else if (kind == 3) {
        char fgName[] = "FileGroupDescriptorW";
        char fcName[] = "FileContents";
        CLIPRDR_FORMAT formats[2]{};
        formats[0].formatId = CLIENT_FMT_FILE_GROUP_W;
        formats[0].formatName = fgName;
        formats[1].formatId = CLIENT_FMT_FILE_CONTENTS;
        formats[1].formatName = fcName;
        CLIPRDR_FORMAT_LIST list{};
        list.numFormats = 2;
        list.formats = formats;
        clip->ClientFormatList(clip, &list);
    }
}

static UINT onClipMonitorReady(CliprdrClientContext* context, const CLIPRDR_MONITOR_READY* /*monitorReady*/) {
    if (!context) return CHANNEL_RC_OK;
    CLIPRDR_GENERAL_CAPABILITY_SET general{};
    general.capabilitySetType = CB_CAPSTYPE_GENERAL;
    general.capabilitySetLength = CB_CAPSTYPE_GENERAL_LEN;
    general.version = CB_CAPS_VERSION_2;
    general.generalFlags = CB_USE_LONG_FORMAT_NAMES |
                           CB_STREAM_FILECLIP_ENABLED |
                           CB_FILECLIP_NO_FILE_PATHS |
                           CB_CAN_LOCK_CLIPDATA |
                           CB_HUGE_FILE_SUPPORT_ENABLED;

    CLIPRDR_CAPABILITIES caps{};
    caps.cCapabilitiesSets = 1;
    caps.capabilitySets = reinterpret_cast<CLIPRDR_CAPABILITY_SET*>(&general);
    if (context->ClientCapabilities) {
        context->ClientCapabilities(context, &caps);
    }

    auto* holder = reinterpret_cast<RdpContextHolder*>(context->custom);
    bool hasPendingLocal = false;
    if (holder) {
        std::lock_guard<std::mutex> lock(holder->clipMutex);
        holder->clipReady = true;
        hasPendingLocal = (holder->localClipKind != 0);
    }
    if (hasPendingLocal) {
        sendClipClientFormatList(context, holder);
    }
    return CHANNEL_RC_OK;
}

static UINT onClipServerCapabilities(CliprdrClientContext* context, const CLIPRDR_CAPABILITIES* capabilities) {
    if (!context || !capabilities || !capabilities->capabilitySets) return CHANNEL_RC_OK;
    auto* holder = reinterpret_cast<RdpContextHolder*>(context->custom);
    if (!holder) return CHANNEL_RC_OK;
    bool supportsLock = false;
    for (UINT32 i = 0; i < capabilities->cCapabilitiesSets; ++i) {
        const auto* set = &capabilities->capabilitySets[i];
        if (set->capabilitySetType == CB_CAPSTYPE_GENERAL && set->capabilitySetLength >= CB_CAPSTYPE_GENERAL_LEN) {
            const auto* gen = reinterpret_cast<const CLIPRDR_GENERAL_CAPABILITY_SET*>(set);
            supportsLock = (gen->generalFlags & CB_CAN_LOCK_CLIPDATA) != 0;
        }
    }
    std::lock_guard<std::mutex> lock(holder->clipMutex);
    holder->clipServerSupportsLock = supportsLock;
    return CHANNEL_RC_OK;
}

static UINT onClipServerFormatList(CliprdrClientContext* context, const CLIPRDR_FORMAT_LIST* formatList) {
    if (!context) return CHANNEL_RC_OK;
    UINT32 bestTextId = 0;
    UINT32 pngId = 0;
    UINT32 dibId = 0;
    UINT32 fileGroupId = 0;
    UINT32 fileContentsId = 0;

    if (formatList && formatList->formats && formatList->numFormats > 0) {
        for (UINT32 i = 0; i < formatList->numFormats; ++i) {
            const UINT32 id = formatList->formats[i].formatId;
            const char* name = formatList->formats[i].formatName;
            if (name) {
                if (strcasecmp(name, "FileGroupDescriptorW") == 0) {
                    fileGroupId = id;
                } else if (strcasecmp(name, "FileContents") == 0) {
                    fileContentsId = id;
                } else if (strcasecmp(name, "PNG") == 0) {
                    pngId = id;
                }
            }
            if (id == RDP_CF_UNICODETEXT) {
                bestTextId = id;
            } else if ((id == RDP_CF_TEXT || id == RDP_CF_OEMTEXT) && bestTextId == 0) {
                bestTextId = id;
            } else if (id == RDP_CF_DIBV5) {
                dibId = id;
            } else if (id == RDP_CF_DIB && dibId == 0) {
                dibId = id;
            }
        }
    }

    CLIPRDR_FORMAT_LIST_RESPONSE resp{};
    resp.common.msgFlags = CB_RESPONSE_OK;
    if (context->ClientFormatListResponse) {
        context->ClientFormatListResponse(context, &resp);
    }

    auto* holder = reinterpret_cast<RdpContextHolder*>(context->custom);
    if (!holder) return CHANNEL_RC_OK;

    int scope = 0;
    UINT32 unlockId = 0;
    bool needUnlock = false;
    {
        std::lock_guard<std::mutex> lock(holder->clipMutex);
        scope = holder->clipboardScope;
        if (holder->remoteClipLocked) {
            unlockId = holder->remoteClipDataId;
            holder->remoteClipLocked = false;
            needUnlock = true;
        }
        holder->remotePngFormatId = pngId;
        holder->remoteDibFormatId = dibId;
        holder->remoteFileGroupFormatId = fileGroupId;
        holder->remoteFileContentsFormatId = fileContentsId;
    }
    if (needUnlock && context->ClientUnlockClipboardData) {
        CLIPRDR_UNLOCK_CLIPBOARD_DATA u{};
        u.clipDataId = unlockId;
        context->ClientUnlockClipboardData(context, &u);
    }

    if (scope >= 2 && fileGroupId != 0 && fileContentsId != 0) {
        {
            std::lock_guard<std::mutex> lock(holder->clipMutex);
            holder->clipRequestedFormatId = fileGroupId;
        }
        if (context->ClientFormatDataRequest) {
            CLIPRDR_FORMAT_DATA_REQUEST req{};
            req.requestedFormatId = fileGroupId;
            context->ClientFormatDataRequest(context, &req);
        }
    } else if (scope >= 1 && (pngId != 0 || dibId != 0)) {
        const bool isPng = (pngId != 0);
        const UINT32 imgFmtId = isPng ? pngId : dibId;
        notifyRemoteImageAvailable(holder, imgFmtId, isPng);
    } else if (bestTextId != 0) {
        {
            std::lock_guard<std::mutex> lock(holder->clipMutex);
            holder->clipRequestedFormatId = bestTextId;
        }
        if (context->ClientFormatDataRequest) {
            CLIPRDR_FORMAT_DATA_REQUEST req{};
            req.requestedFormatId = bestTextId;
            context->ClientFormatDataRequest(context, &req);
        }
    }
    return CHANNEL_RC_OK;
}

static UINT onClipServerLockClipboardData(CliprdrClientContext* context, const CLIPRDR_LOCK_CLIPBOARD_DATA* lockData) {
    if (!context || !lockData) return CHANNEL_RC_OK;
    auto* holder = reinterpret_cast<RdpContextHolder*>(context->custom);
    if (!holder) return CHANNEL_RC_OK;
    std::lock_guard<std::mutex> lock(holder->clipMutex);
    if (holder->localClipKind == 3 && !holder->localFiles.empty()) {
        auto& snap = holder->lockedLocalSnapshots[lockData->clipDataId];
        closeFileEntries(snap);
        for (const auto& entry : holder->localFiles) {
            RdpContextHolder::LocalFileEntry copy;
            copy.nameUtf8 = entry.nameUtf8;
            copy.size = entry.size;
            copy.fd = (entry.fd >= 0) ? dup(entry.fd) : -1;
            snap.push_back(std::move(copy));
        }
    }
    return CHANNEL_RC_OK;
}

static UINT onClipServerUnlockClipboardData(CliprdrClientContext* context, const CLIPRDR_UNLOCK_CLIPBOARD_DATA* unlockData) {
    if (!context || !unlockData) return CHANNEL_RC_OK;
    auto* holder = reinterpret_cast<RdpContextHolder*>(context->custom);
    if (!holder) return CHANNEL_RC_OK;
    std::lock_guard<std::mutex> lock(holder->clipMutex);
    auto it = holder->lockedLocalSnapshots.find(unlockData->clipDataId);
    if (it != holder->lockedLocalSnapshots.end()) {
        closeFileEntries(it->second);
        holder->lockedLocalSnapshots.erase(it);
    }
    return CHANNEL_RC_OK;
}

static UINT onClipServerFormatListResponse(CliprdrClientContext* /*context*/, const CLIPRDR_FORMAT_LIST_RESPONSE* /*response*/) {
    return CHANNEL_RC_OK;
}

static UINT onClipServerFormatDataRequest(CliprdrClientContext* context, const CLIPRDR_FORMAT_DATA_REQUEST* request) {
    if (!context || !context->ClientFormatDataResponse) return CHANNEL_RC_OK;
    auto* holder = reinterpret_cast<RdpContextHolder*>(context->custom);
    const UINT32 reqFmt = request ? request->requestedFormatId : 0;
    CLIPRDR_FORMAT_DATA_RESPONSE resp{};

    int kind = 0;
    std::string textCopy;
    std::vector<uint8_t> pngCopy;
    std::vector<FILEDESCRIPTORW> descriptors;
    if (holder) {
        std::lock_guard<std::mutex> lock(holder->clipMutex);
        kind = holder->localClipKind;
        if (kind == 1) {
            textCopy = holder->localClipTextUtf8;
        } else if (kind == 2) {
            pngCopy = holder->localImagePng;
        } else if (kind == 3 && reqFmt == CLIENT_FMT_FILE_GROUP_W) {
            descriptors.resize(holder->localFiles.size());
            for (size_t i = 0; i < holder->localFiles.size(); ++i) {
                FILEDESCRIPTORW fd{};
                fd.dwFlags = FD_ATTRIBUTES | FD_FILESIZE | FD_UNICODE;
                fd.dwFileAttributes = 0x80;
                const uint64_t sz = static_cast<uint64_t>(std::max<int64_t>(0, holder->localFiles[i].size));
                fd.nFileSizeHigh = static_cast<DWORD>((sz >> 32) & 0xFFFFFFFFULL);
                fd.nFileSizeLow = static_cast<DWORD>(sz & 0xFFFFFFFFULL);
                utf8ToWinFileName(holder->localFiles[i].nameUtf8, fd.cFileName, 260);
                descriptors[i] = fd;
            }
        }
    }

    if (kind == 1 && !textCopy.empty() && reqFmt == RDP_CF_UNICODETEXT) {
        std::vector<uint8_t> utf16 = utf8ToUtf16LeWithCrlfNull(textCopy);
        resp.common.msgFlags = CB_RESPONSE_OK;
        resp.common.dataLen = static_cast<UINT32>(utf16.size());
        resp.requestedFormatData = utf16.data();
        context->ClientFormatDataResponse(context, &resp);
    } else if (kind == 1 && !textCopy.empty() && (reqFmt == RDP_CF_TEXT || reqFmt == RDP_CF_OEMTEXT)) {
        std::string crlf = utf8WithCrlfNull(textCopy);
        resp.common.msgFlags = CB_RESPONSE_OK;
        resp.common.dataLen = static_cast<UINT32>(crlf.size());
        resp.requestedFormatData = reinterpret_cast<const BYTE*>(crlf.data());
        context->ClientFormatDataResponse(context, &resp);
    } else if (kind == 2 && !pngCopy.empty() && reqFmt == CLIENT_FMT_PNG) {
        resp.common.msgFlags = CB_RESPONSE_OK;
        resp.common.dataLen = static_cast<UINT32>(pngCopy.size());
        resp.requestedFormatData = pngCopy.data();
        context->ClientFormatDataResponse(context, &resp);
    } else if (kind == 3 && !descriptors.empty() && reqFmt == CLIENT_FMT_FILE_GROUP_W) {
        BYTE* serialized = nullptr;
        UINT32 serializedLen = 0;
        if (cliprdr_serialize_file_list_ex(FD_ATTRIBUTES | FD_FILESIZE | FD_UNICODE,
                                           descriptors.data(),
                                           static_cast<UINT32>(descriptors.size()),
                                           &serialized, &serializedLen) == CHANNEL_RC_OK && serialized) {
            resp.common.msgFlags = CB_RESPONSE_OK;
            resp.common.dataLen = serializedLen;
            resp.requestedFormatData = serialized;
            context->ClientFormatDataResponse(context, &resp);
            free(serialized);
        } else {
            resp.common.msgFlags = CB_RESPONSE_FAIL;
            context->ClientFormatDataResponse(context, &resp);
        }
    } else {
        resp.common.msgFlags = CB_RESPONSE_FAIL;
        resp.common.dataLen = 0;
        resp.requestedFormatData = nullptr;
        context->ClientFormatDataResponse(context, &resp);
    }
    return CHANNEL_RC_OK;
}

static UINT onClipServerFormatDataResponse(CliprdrClientContext* context, const CLIPRDR_FORMAT_DATA_RESPONSE* response) {
    if (!context || !response) return CHANNEL_RC_OK;
    if ((response->common.msgFlags & CB_RESPONSE_OK) == 0 || !response->requestedFormatData || response->common.dataLen == 0) {
        return CHANNEL_RC_OK;
    }
    auto* holder = reinterpret_cast<RdpContextHolder*>(context->custom);
    if (!holder) return CHANNEL_RC_OK;
    UINT32 fmtId = 0;
    UINT32 pngId = 0;
    UINT32 dibId = 0;
    UINT32 fgId = 0;
    bool isPng = false;
    bool supportsLock = false;
    UINT32 lockId = 0;
    {
        std::lock_guard<std::mutex> lock(holder->clipMutex);
        fmtId = holder->clipRequestedFormatId;
        pngId = holder->remotePngFormatId;
        dibId = holder->remoteDibFormatId;
        fgId = holder->remoteFileGroupFormatId;
        isPng = holder->remoteImageIsPng;
        supportsLock = holder->clipServerSupportsLock;
        lockId = ++holder->remoteClipDataId;
    }

    if (fgId != 0 && fmtId == fgId) {
        FILEDESCRIPTORW* descriptors = nullptr;
        UINT32 count = 0;
        if (cliprdr_parse_file_list(response->requestedFormatData, response->common.dataLen,
                                    &descriptors, &count) == CHANNEL_RC_OK && descriptors && count > 0) {
            std::vector<std::string> names;
            std::vector<int64_t> sizes;
            std::vector<bool> isDirs;
            names.reserve(count);
            sizes.reserve(count);
            isDirs.reserve(count);
            for (UINT32 i = 0; i < count; ++i) {
                names.push_back(winFileNameToUtf8(descriptors[i].cFileName, 260));
                const uint64_t sz = (static_cast<uint64_t>(descriptors[i].nFileSizeHigh) << 32) |
                                    static_cast<uint64_t>(descriptors[i].nFileSizeLow);
                sizes.push_back(static_cast<int64_t>(sz));
                const bool dir = ((descriptors[i].dwFlags & FD_ATTRIBUTES) != 0) &&
                                 ((descriptors[i].dwFileAttributes & WIN_FILE_ATTR_DIRECTORY) != 0);
                isDirs.push_back(dir);
            }
            free(descriptors);
            if (supportsLock && context->ClientLockClipboardData) {
                CLIPRDR_LOCK_CLIPBOARD_DATA lockMsg{};
                lockMsg.clipDataId = lockId;
                context->ClientLockClipboardData(context, &lockMsg);
                std::lock_guard<std::mutex> lock(holder->clipMutex);
                holder->remoteClipLocked = true;
            }
            notifyRemoteFileListAvailable(holder, names, sizes, isDirs);
        }
        return CHANNEL_RC_OK;
    }

    if ((pngId != 0 && fmtId == pngId) || (dibId != 0 && fmtId == dibId)) {
        notifyRemoteImageData(holder, response->requestedFormatData, response->common.dataLen, isPng || (fmtId == pngId));
        return CHANNEL_RC_OK;
    }

    std::string utf8;
    if (fmtId == RDP_CF_UNICODETEXT) {
        utf8 = utf16LeToUtf8(response->requestedFormatData, response->common.dataLen);
    } else if (fmtId == RDP_CF_TEXT || fmtId == RDP_CF_OEMTEXT) {
        const char* raw = reinterpret_cast<const char*>(response->requestedFormatData);
        const size_t rawLen = strnlen(raw, response->common.dataLen);
        utf8.reserve(rawLen);
        for (size_t i = 0; i < rawLen; ++i) {
            if (raw[i] != '\r') utf8.push_back(raw[i]);
        }
    }
    if (!utf8.empty()) {
        notifyRemoteClipboard(holder, utf8.c_str());
    }
    return CHANNEL_RC_OK;
}

static UINT onClipServerFileContentsRequest(CliprdrClientContext* context, const CLIPRDR_FILE_CONTENTS_REQUEST* request) {
    if (!context || !request || !context->ClientFileContentsResponse) return CHANNEL_RC_OK;
    auto* holder = reinterpret_cast<RdpContextHolder*>(context->custom);
    CLIPRDR_FILE_CONTENTS_RESPONSE resp{};
    resp.streamId = request->streamId;

    if (!holder) {
        resp.common.msgFlags = CB_RESPONSE_FAIL;
        context->ClientFileContentsResponse(context, &resp);
        return CHANNEL_RC_OK;
    }

    int fd = -1;
    int64_t fileSize = 0;
    {
        std::lock_guard<std::mutex> lock(holder->clipMutex);
        const std::vector<RdpContextHolder::LocalFileEntry>* listPtr = &holder->localFiles;
        if (request->haveClipDataId) {
            auto it = holder->lockedLocalSnapshots.find(request->clipDataId);
            if (it != holder->lockedLocalSnapshots.end()) {
                listPtr = &it->second;
            }
        }
        if (request->listIndex < listPtr->size()) {
            const auto& entry = (*listPtr)[request->listIndex];
            fileSize = entry.size;
            if (entry.fd >= 0) fd = dup(entry.fd);
        }
    }

    if (fd < 0 && (request->dwFlags & FILECONTENTS_RANGE)) {
        resp.common.msgFlags = CB_RESPONSE_FAIL;
        context->ClientFileContentsResponse(context, &resp);
        return CHANNEL_RC_OK;
    }

    if (request->dwFlags & FILECONTENTS_SIZE) {
        uint64_t sz = static_cast<uint64_t>(std::max<int64_t>(0, fileSize));
        uint8_t sizeBuf[8];
        for (int b = 0; b < 8; ++b) {
            sizeBuf[b] = static_cast<uint8_t>((sz >> (b * 8)) & 0xFF);
        }
        resp.common.msgFlags = CB_RESPONSE_OK;
        resp.cbRequested = 8;
        resp.requestedData = sizeBuf;
        context->ClientFileContentsResponse(context, &resp);
        if (fd >= 0) close(fd);
        return CHANNEL_RC_OK;
    }

    if (request->dwFlags & FILECONTENTS_RANGE) {
        const uint64_t offset = (static_cast<uint64_t>(request->nPositionHigh) << 32) |
                                static_cast<uint64_t>(request->nPositionLow);
        const UINT32 reqLen = std::min<UINT32>(request->cbRequested, 8U * 1024U * 1024U);
        std::vector<uint8_t> buf(reqLen);
        ssize_t nread = pread(fd, buf.data(), reqLen, static_cast<off_t>(offset));
        close(fd);
        if (nread < 0) {
            resp.common.msgFlags = CB_RESPONSE_FAIL;
            context->ClientFileContentsResponse(context, &resp);
        } else {
            resp.common.msgFlags = CB_RESPONSE_OK;
            resp.cbRequested = static_cast<UINT32>(nread);
            resp.requestedData = buf.data();
            context->ClientFileContentsResponse(context, &resp);
        }
        return CHANNEL_RC_OK;
    }

    if (fd >= 0) close(fd);
    resp.common.msgFlags = CB_RESPONSE_FAIL;
    context->ClientFileContentsResponse(context, &resp);
    return CHANNEL_RC_OK;
}

static UINT onClipServerFileContentsResponse(CliprdrClientContext* context, const CLIPRDR_FILE_CONTENTS_RESPONSE* response) {
    if (!context || !response) return CHANNEL_RC_OK;
    auto* holder = reinterpret_cast<RdpContextHolder*>(context->custom);
    if (!holder) return CHANNEL_RC_OK;
    const bool ok = (response->common.msgFlags & CB_RESPONSE_OK) != 0;
    notifyRemoteFileChunk(holder, response->streamId, ok, response->requestedData, response->cbRequested);
    return CHANNEL_RC_OK;
}

static void onChannelConnected(void* context, const ChannelConnectedEventArgs* e) {
    auto* custom = reinterpret_cast<CustomRdpContext*>(context);
    LOGI("onChannelConnected: name=%s holder=%p",
         (e && e->name) ? e->name : "NULL",
         (custom && custom->holder) ? (void*)custom->holder : (void*)0);
    if (!custom || !custom->holder || !e || !e->name) return;
    PERF_LOG("[RDP_PERF] stage=FREERDP_CHANNEL_CONNECTED t_ms=%lld channel=%s",
             elapsedMs(custom->holder), e->name);

    // 交给 client/common 标准处理器：内部会 gdi_graphics_pipeline_init(GFX)、
    // 记录 disp/rdpei/ainput 等接口，是官方 Android 客户端的推荐做法。
    freerdp_client_OnChannelConnectedEventHandler(context, e);

    if (strcmp(e->name, DISP_DVC_CHANNEL_NAME) == 0) {
        auto* dispCtx = reinterpret_cast<DispClientContext*>(e->pInterface);
        {
            std::lock_guard<std::mutex> lock(custom->holder->dispMutex);
            custom->holder->disp = dispCtx;
            custom->holder->dispCapsReady = false;
        }
        if (dispCtx) {
            dispCtx->custom = custom->holder;
            dispCtx->DisplayControlCaps = [](DispClientContext* context, UINT32 maxNumMonitors,
                                             UINT32 maxMonitorAreaFactorA, UINT32 maxMonitorAreaFactorB) -> UINT {
                auto* holder = context ? reinterpret_cast<RdpContextHolder*>(context->custom) : nullptr;
                LOGI("MS-RDPEDISP DisplayControlCaps: maxMonitors=%u factorA=%u factorB=%u",
                     maxNumMonitors, maxMonitorAreaFactorA, maxMonitorAreaFactorB);
                if (!holder) return CHANNEL_RC_OK;
                int pw = 0, ph = 0, pdpi = 100;
                bool flush = false;
                {
                    std::lock_guard<std::mutex> lock(holder->dispMutex);
                    holder->dispCapsReady = true;
                    if (holder->hasPendingDispResize) {
                        pw = holder->pendingDispWidth;
                        ph = holder->pendingDispHeight;
                        pdpi = holder->pendingDispDpi;
                        holder->hasPendingDispResize = false;
                        flush = true;
                    }
                }
                if (flush && context->SendMonitorLayout && pw > 0 && ph > 0) {
                    DISPLAY_CONTROL_MONITOR_LAYOUT layout{};
                    layout.Flags = DISPLAY_CONTROL_MONITOR_PRIMARY;
                    layout.Width = static_cast<UINT32>(pw);
                    layout.Height = static_cast<UINT32>(ph);
                    layout.PhysicalWidth = static_cast<UINT32>(std::clamp((pw * 254) / 960, 100, 2000));
                    layout.PhysicalHeight = static_cast<UINT32>(std::clamp((ph * 254) / 960, 100, 2000));
                    layout.Orientation = (pw >= ph) ? ORIENTATION_LANDSCAPE : 1;
                    layout.DesktopScaleFactor = static_cast<UINT32>(std::clamp(pdpi, 100, 500));
                    layout.DeviceScaleFactor = 100;
                    context->SendMonitorLayout(context, 1, &layout);
                    LOGI("Flushed pending SendMonitorLayout after caps: %dx%d @ %d%%", pw, ph, pdpi);
                }
                return CHANNEL_RC_OK;
            };
        }
        LOGI("MS-RDPEDISP Display Control channel connected (waiting for caps)");
    } else if (strcmp(e->name, RDPGFX_DVC_CHANNEL_NAME) == 0) {
        custom->holder->gfx = reinterpret_cast<RdpgfxClientContext*>(e->pInterface);
        LOGI("MS-RDPEGFX channel connected, gdi=%p gfx=%p",
             (void*)custom->common.context.gdi, (void*)custom->holder->gfx);
    } else if (strcmp(e->name, CLIPRDR_SVC_CHANNEL_NAME) == 0) {
        auto* clip = reinterpret_cast<CliprdrClientContext*>(e->pInterface);
        {
            std::lock_guard<std::mutex> lock(custom->holder->clipMutex);
            custom->holder->cliprdr = clip;
            custom->holder->clipReady = false;
            if (clip) {
                clip->custom = custom->holder;
                clip->MonitorReady = onClipMonitorReady;
                clip->ServerCapabilities = onClipServerCapabilities;
                clip->ServerFormatList = onClipServerFormatList;
                clip->ServerFormatListResponse = onClipServerFormatListResponse;
                clip->ServerFormatDataRequest = onClipServerFormatDataRequest;
                clip->ServerFormatDataResponse = onClipServerFormatDataResponse;
                clip->ServerLockClipboardData = onClipServerLockClipboardData;
                clip->ServerUnlockClipboardData = onClipServerUnlockClipboardData;
                clip->ServerFileContentsRequest = onClipServerFileContentsRequest;
                clip->ServerFileContentsResponse = onClipServerFileContentsResponse;
            }
        }
        LOGI("CLIPRDR Clipboard channel connected, clip=%p", (void*)clip);
    } else if (strcmp(e->name, RDPEI_DVC_CHANNEL_NAME) == 0) {
        custom->holder->rdpei = reinterpret_cast<RdpeiClientContext*>(e->pInterface);
        LOGI("MS-RDPEI Multi-Touch channel connected");
    }
}

static void onChannelDisconnected(void* context, const ChannelDisconnectedEventArgs* e) {
    auto* custom = reinterpret_cast<CustomRdpContext*>(context);
    LOGI("onChannelDisconnected: name=%s", (e && e->name) ? e->name : "NULL");
    if (!custom || !custom->holder || !e) return;
    freerdp_client_OnChannelDisconnectedEventHandler(context, e);
    if (strcmp(e->name, DISP_DVC_CHANNEL_NAME) == 0) {
        std::lock_guard<std::mutex> lock(custom->holder->dispMutex);
        custom->holder->disp = nullptr;
        custom->holder->dispCapsReady = false;
    } else if (strcmp(e->name, RDPGFX_DVC_CHANNEL_NAME) == 0) {
        if (custom->common.context.gdi && custom->holder->gfx) {
            gdi_graphics_pipeline_uninit(custom->common.context.gdi, custom->holder->gfx);
        }
        custom->holder->gfx = nullptr;
    } else if (strcmp(e->name, CLIPRDR_SVC_CHANNEL_NAME) == 0) {
        std::lock_guard<std::mutex> lock(custom->holder->clipMutex);
        if (custom->holder->cliprdr) {
            custom->holder->cliprdr->custom = nullptr;
        }
        custom->holder->cliprdr = nullptr;
        custom->holder->clipReady = false;
    } else if (strcmp(e->name, RDPEI_DVC_CHANNEL_NAME) == 0) {
        custom->holder->rdpei = nullptr;
    }
}

static BOOL onEndPaint(rdpContext* context) {
    auto* custom = reinterpret_cast<CustomRdpContext*>(context);
    if (!custom || !custom->holder || !context->gdi || !context->gdi->primary_buffer) return TRUE;
    rdpGdi* gdi = context->gdi;
    if (gdi->primary && gdi->primary->hdc && gdi->primary->hdc->hwnd && gdi->primary->hdc->hwnd->invalid) {
        if (gdi->primary->hdc->hwnd->invalid->null) return TRUE;
    }
    if (!custom->holder->firstFrameShown.load(std::memory_order_acquire)) {
        PERF_LOG("[RDP_PERF] stage=FREERDP_FIRST_PAINT t_ms=%lld size=%dx%d",
                 elapsedMs(custom->holder), gdi->width, gdi->height);
    }
    renderBufferToWindow(custom->holder, gdi->primary_buffer, gdi->width, gdi->height, gdi->stride);
    return TRUE;
}

static BOOL onDesktopResize(rdpContext* context) {
    auto* custom = reinterpret_cast<CustomRdpContext*>(context);
    if (!custom || !custom->holder || !context->gdi || !context->settings) return TRUE;
    UINT32 w = freerdp_settings_get_uint32(context->settings, FreeRDP_DesktopWidth);
    UINT32 h = freerdp_settings_get_uint32(context->settings, FreeRDP_DesktopHeight);
    if (gdi_resize(context->gdi, w, h)) {
        custom->holder->desktopWidth.store(static_cast<int>(w));
        custom->holder->desktopHeight.store(static_cast<int>(h));
        notifyDesktopResized(custom->holder, static_cast<int>(w), static_cast<int>(h));
        LOGI("Desktop resized to %ux%u", w, h);
    }
    return TRUE;
}

static DWORD onVerifyCertificateEx(freerdp* instance, const char* host, UINT16 port,
                                     const char* /*common_name*/, const char* /*subject*/,
                                     const char* /*issuer*/, const char* /*fingerprint*/,
                                     DWORD /*flags*/) {
    auto* custom = (instance && instance->context)
        ? reinterpret_cast<CustomRdpContext*>(instance->context)
        : nullptr;
    const bool ignoreCert = (custom && custom->holder) ? custom->holder->ignoreCert : false;
    LOGI("VerifyCertificateEx for %s:%u (ignoreCert=%d, elapsed=%.2fs)",
         host ? host : "", port, ignoreCert ? 1 : 0,
         custom ? elapsedSec(custom->holder) : 0.0);
    if (custom && custom->holder) {
        PERF_LOG("[RDP_PERF] stage=FREERDP_TLS_CERT_CB t_ms=%lld type=verify host=%s port=%u",
                 elapsedMs(custom->holder), host ? host : "", port);
        char buf[128];
        snprintf(buf, sizeof(buf), "[68%%] TLS 握手完成 (%.1fs)，正在进行 NLA 身份验证...",
                 elapsedSec(custom->holder));
        notifyState(custom->holder, 1, buf);
    }
    return ignoreCert ? 2 : 0;
}

static DWORD onVerifyChangedCertificateEx(freerdp* instance, const char* host, UINT16 port,
                                            const char* /*common_name*/, const char* /*subject*/,
                                            const char* /*issuer*/, const char* /*new_fp*/,
                                            const char* /*old_subject*/, const char* /*old_issuer*/,
                                            const char* /*old_fp*/, DWORD /*flags*/) {
    auto* custom = (instance && instance->context)
        ? reinterpret_cast<CustomRdpContext*>(instance->context)
        : nullptr;
    const bool ignoreCert = (custom && custom->holder) ? custom->holder->ignoreCert : false;
    LOGI("VerifyChangedCertificateEx for %s:%u (ignoreCert=%d, elapsed=%.2fs)",
         host ? host : "", port, ignoreCert ? 1 : 0,
         custom ? elapsedSec(custom->holder) : 0.0);
    if (custom && custom->holder) {
        PERF_LOG("[RDP_PERF] stage=FREERDP_TLS_CERT_CB t_ms=%lld type=changed host=%s port=%u",
                 elapsedMs(custom->holder), host ? host : "", port);
        char buf[128];
        snprintf(buf, sizeof(buf), "[68%%] TLS 握手完成 (%.1fs)，正在进行 NLA 身份验证...",
                 elapsedSec(custom->holder));
        notifyState(custom->holder, 1, buf);
    }
    return ignoreCert ? 2 : 0;
}

static void onConnectionStateChange(void* context, const ConnectionStateChangeEventArgs* e) {
    auto* custom = reinterpret_cast<CustomRdpContext*>(context);
    if (!custom || !custom->holder || !e || !custom->common.context.settings) return;
    rdpSettings* settings = custom->common.context.settings;
    // 在 MCS Connect Initial 发出前（<= MCS_CREATE_REQUEST，含重定向回到 NEGO 时）保持
    // FreeRDP_NetworkAutoDetect=FALSE，使 gcc_write_client_core_data 不发
    // RNS_UD_CS_SUPPORT_NETCHAR_AUTODETECT（跳过 Windows 11 建连期 5.1s 带宽探测干等）；
    // MCS Connect Initial 一旦发出进入 MCS_CREATE_RESPONSE（因 SupportHeartbeatPdu=TRUE
    // 已启用并随后加入 messageChannelId=1008），立即切换 FreeRDP_NetworkAutoDetect=TRUE，
    // 让 autodetect 模块在 1008 通道正常回复会话期 RDPEGFX 连续 RTT/带宽探测（SEC_AUTODETECT_RSP），
    // 消除 FreeRDP 3.9.0 autodetect.c:832 拒绝会话期 RTT 包引发的 ERRBASE_SUCCESS 断连（对应上游 8a6d36256）。
    if (e->state <= CONNECTION_STATE_MCS_CREATE_REQUEST) {
        if (freerdp_settings_get_bool(settings, FreeRDP_NetworkAutoDetect)) {
            freerdp_settings_set_bool(settings, FreeRDP_NetworkAutoDetect, FALSE);
        }
    } else if (e->state >= CONNECTION_STATE_MCS_CREATE_RESPONSE) {
        if (!freerdp_settings_get_bool(settings, FreeRDP_NetworkAutoDetect)) {
            freerdp_settings_set_bool(settings, FreeRDP_NetworkAutoDetect, TRUE);
            PERF_LOG("[RDP_PERF] stage=FREERDP_AUTODETECT_RUNTIME_ENABLED t_ms=%lld state=%d(%s)",
                     elapsedMs(custom->holder),
                     e->state,
                     freerdp_state_string(static_cast<CONNECTION_STATE>(e->state)));
        }
    }
}

static BOOL onPreConnect(freerdp* instance) {
    auto* custom = reinterpret_cast<CustomRdpContext*>(instance->context);
    if (custom && custom->holder) {
        PERF_LOG("[RDP_PERF] stage=FREERDP_PRE_CONNECT_BEGIN t_ms=%lld",
                 elapsedMs(custom->holder));
        notifyState(custom->holder, 1, "[30%] 正在加载协议通道...");
    }
    rdpContext* context = instance->context;
    rdpSettings* settings = context->settings;
    freerdp_settings_set_bool(settings, FreeRDP_SoftwareGdi, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_SupportDynamicChannels, TRUE);

    // 直接使用 freerdp_new()/freerdp_context_new() 时不会走 client/common
    // 的 ContextNew，必须手动注册静态通道提供者，否则 rdpdr 等静态通道会
    // 退化为查找外部 .so 并失败（ERRCONNECT_PRE_CONNECT_FAILED）。
    const int addinReg = freerdp_register_addin_provider(
        freerdp_channels_load_static_addin_entry, 0);
    if (addinReg != 0) {
        LOGE("freerdp_register_addin_provider failed: %d", addinReg);
        if (custom && custom->holder) {
            notifyState(custom->holder, 3, "静态通道注册失败");
        }
        return FALSE;
    }

    int rcConn = PubSub_SubscribeChannelConnected(context->pubSub, onChannelConnected);
    int rcDisc = PubSub_SubscribeChannelDisconnected(context->pubSub, onChannelDisconnected);
    int rcState = PubSub_SubscribeConnectionStateChange(context->pubSub, onConnectionStateChange);
    LOGI("PubSub subscribe: conn=%d disc=%d state=%d (0=OK)", rcConn, rcDisc, rcState);

    if (!freerdp_client_load_addins(context->channels, settings)) {
        LOGE("freerdp_client_load_addins failed");
        if (custom && custom->holder) {
            notifyState(custom->holder, 3, "通道插件加载失败");
        }
        return FALSE;
    }
    if (custom && custom->holder) {
        PERF_LOG("[RDP_PERF] stage=FREERDP_PRE_CONNECT_ADDINS_DONE t_ms=%lld",
                 elapsedMs(custom->holder));
        notifyState(custom->holder, 1, "[45%] 正在建立安全连接（TLS / NLA 鉴权）...");
    }
    return TRUE;
}

struct CustomPointer {
    rdpPointer common;
    uint8_t* rgba;
};

static BOOL onPointerNew(rdpContext* context, rdpPointer* pointer) {
    auto* cp = reinterpret_cast<CustomPointer*>(pointer);
    if (!cp) return FALSE;
    cp->rgba = nullptr;
    if (pointer->width == 0 || pointer->height == 0 || pointer->width > 256 || pointer->height > 256) {
        return TRUE;
    }
    size_t bufSize = static_cast<size_t>(pointer->width) * pointer->height * 4;
    cp->rgba = new uint8_t[bufSize]();
    const gdiPalette* palette = (context && context->gdi) ? &context->gdi->palette : nullptr;
    BOOL ok = freerdp_image_copy_from_pointer_data(
        cp->rgba, PIXEL_FORMAT_RGBA32, pointer->width * 4, 0, 0,
        pointer->width, pointer->height,
        pointer->xorMaskData, pointer->lengthXorMask,
        pointer->andMaskData, pointer->lengthAndMask,
        pointer->xorBpp, palette);
    if (!ok) {
        delete[] cp->rgba;
        cp->rgba = nullptr;
    }
    return TRUE;
}

static void onPointerFree(rdpContext* /*context*/, rdpPointer* pointer) {
    auto* cp = reinterpret_cast<CustomPointer*>(pointer);
    if (cp && cp->rgba) {
        delete[] cp->rgba;
        cp->rgba = nullptr;
    }
}

static BOOL onPointerSet(rdpContext* context, rdpPointer* pointer) {
    auto* custom = reinterpret_cast<CustomRdpContext*>(context);
    auto* cp = reinterpret_cast<CustomPointer*>(pointer);
    if (custom && custom->holder && cp && cp->rgba) {
        notifyPointerUpdated(custom->holder, 0,
                             static_cast<int>(pointer->width),
                             static_cast<int>(pointer->height),
                             static_cast<int>(pointer->xPos),
                             static_cast<int>(pointer->yPos),
                             cp->rgba,
                             static_cast<size_t>(pointer->width) * pointer->height * 4);
    }
    return TRUE;
}

static BOOL onPointerSetNull(rdpContext* context) {
    auto* custom = reinterpret_cast<CustomRdpContext*>(context);
    if (custom && custom->holder) {
        notifyPointerUpdated(custom->holder, 2, 0, 0, 0, 0, nullptr, 0);
    }
    return TRUE;
}

static BOOL onPointerSetDefault(rdpContext* context) {
    auto* custom = reinterpret_cast<CustomRdpContext*>(context);
    if (custom && custom->holder) {
        notifyPointerUpdated(custom->holder, 1, 0, 0, 0, 0, nullptr, 0);
    }
    return TRUE;
}

static BOOL onPointerSetPosition(rdpContext* context, UINT32 x, UINT32 y) {
    auto* custom = reinterpret_cast<CustomRdpContext*>(context);
    if (custom && custom->holder) {
        notifyPointerPosition(custom->holder, static_cast<int>(x), static_cast<int>(y));
    }
    return TRUE;
}

static BOOL onPostConnect(freerdp* instance) {
    auto* custom = reinterpret_cast<CustomRdpContext*>(instance->context);
    if (custom && custom->holder) {
        PERF_LOG("[RDP_PERF] stage=FREERDP_POST_CONNECT t_ms=%lld",
                 elapsedMs(custom->holder));
        char buf[128];
        snprintf(buf, sizeof(buf), "[75%%] NLA 认证通过 (%.1fs)，正在同步桌面配置...",
                 elapsedSec(custom->holder));
        notifyState(custom->holder, 1, buf);
    }
    rdpContext* context = instance->context;
    // GDI 已在 freerdp_context_new() 之后初始化（见 nativeConnect），
    // 这样 RDPGFX 通道连接时 onChannelConnected 能立即接管图形管线。
    if (!context->gdi) {
        LOGE("onPostConnect: gdi not initialized");
        return FALSE;
    }
    if (context->graphics) {
        rdpPointer pointer{};
        pointer.size = sizeof(CustomPointer);
        pointer.New = onPointerNew;
        pointer.Free = onPointerFree;
        pointer.Set = onPointerSet;
        pointer.SetNull = onPointerSetNull;
        pointer.SetDefault = onPointerSetDefault;
        pointer.SetPosition = onPointerSetPosition;
        graphics_register_pointer(context->graphics, &pointer);
    }
    context->update->EndPaint = onEndPaint;
    context->update->DesktopResize = onDesktopResize;
    rdpSettings* s = context->settings;
    if (!freerdp_settings_get_bool(s, FreeRDP_NetworkAutoDetect)) {
        freerdp_settings_set_bool(s, FreeRDP_NetworkAutoDetect, TRUE);
    }
    PERF_LOG("[RDP_PERF] stage=FREERDP_POST_CONNECT_SETTINGS t_ms=%lld autoDetect=%d heartbeat=%d gfxPipeline=%d connType=%u gfx=%p",
             custom && custom->holder ? elapsedMs(custom->holder) : -1LL,
             freerdp_settings_get_bool(s, FreeRDP_NetworkAutoDetect) ? 1 : 0,
             freerdp_settings_get_bool(s, FreeRDP_SupportHeartbeatPdu) ? 1 : 0,
             freerdp_settings_get_bool(s, FreeRDP_SupportGraphicsPipeline) ? 1 : 0,
             freerdp_settings_get_uint32(s, FreeRDP_ConnectionType),
             (void*)(custom && custom->holder ? custom->holder->gfx : nullptr));
    LOGI("PostConnect settings: GfxPipeline=%d GfxAVC444=%d GfxAVC444v2=%d GfxH264=%d "
         "RemoteFx=%d Progressive=%d ConnType=%u Compr=%d Depth=%u gfx=%p",
         freerdp_settings_get_bool(s, FreeRDP_SupportGraphicsPipeline),
         freerdp_settings_get_bool(s, FreeRDP_GfxAVC444),
         freerdp_settings_get_bool(s, FreeRDP_GfxAVC444v2),
         freerdp_settings_get_bool(s, FreeRDP_GfxH264),
         freerdp_settings_get_bool(s, FreeRDP_RemoteFxCodec),
         freerdp_settings_get_bool(s, FreeRDP_GfxProgressive),
         freerdp_settings_get_uint32(s, FreeRDP_ConnectionType),
         freerdp_settings_get_bool(s, FreeRDP_CompressionEnabled),
         freerdp_settings_get_uint32(s, FreeRDP_ColorDepth),
         (void*)(custom && custom->holder ? custom->holder->gfx : nullptr));
    return TRUE;
}

static void onPostDisconnect(freerdp* instance) {
    if (instance && instance->context) {
        gdi_free(instance);
    }
}
#endif

#if defined(USE_FREERDP_STUB)
static void runStubRenderLoop(RdpContextHolder* ctx) {
    notifyState(ctx, 2, "已连接（Phase 3 测试渲染模式）");
    int frame = 0;
    while (ctx->running.load()) {
        {
            std::lock_guard<std::mutex> lock(ctx->windowMutex);
            if (ctx->window) {
                int w = ctx->desktopWidth.load();
                int h = ctx->desktopHeight.load();
                int cx = ctx->stubCursorX.load();
                int cy = ctx->stubCursorY.load();
                ANativeWindow_setBuffersGeometry(ctx->window, w, h, WINDOW_FORMAT_RGBA_8888);
                ANativeWindow_Buffer buf;
                if (ANativeWindow_lock(ctx->window, &buf, nullptr) == 0) {
                    auto* pixels = static_cast<uint32_t*>(buf.bits);
                    for (int y = 0; y < buf.height; ++y) {
                        for (int x = 0; x < buf.width; ++x) {
                            bool crosshair = (std::abs(x - cx) <= 12 && std::abs(y - cy) <= 2) ||
                                             (std::abs(y - cy) <= 12 && std::abs(x - cx) <= 2);
                            bool grid = ((x + frame) % 80 == 0) || (y % 80 == 0);
                            if (crosshair) {
                                pixels[y * buf.stride + x] = 0xFF79F2C0;
                            } else {
                                pixels[y * buf.stride + x] = grid ? 0xFF2B4C7E : 0xFF0F1620;
                            }
                        }
                    }
                    ANativeWindow_unlockAndPost(ctx->window);
                }
            }
        }
        frame++;
        std::this_thread::sleep_for(std::chrono::milliseconds(33));
    }
}
#endif

extern "C" {

JNIEXPORT jlong JNICALL
Java_com_carriez_flutter_1hbb_rdp_FreeRdpBridge_nativeCreateContext(
        JNIEnv* env, jobject /*thiz*/, jobject callback) {
    auto* ctx = new RdpContextHolder();
    env->GetJavaVM(&ctx->jvm);
    ctx->callbackObj = env->NewGlobalRef(callback);
#if !defined(USE_FREERDP_STUB)
    if (!ensureContext(ctx)) {
        env->DeleteGlobalRef(ctx->callbackObj);
        ctx->callbackObj = nullptr;
        delete ctx;
        return 0;
    }
#endif
    return reinterpret_cast<jlong>(ctx);
}

JNIEXPORT jboolean JNICALL
Java_com_carriez_flutter_1hbb_rdp_FreeRdpBridge_nativeConnect(
        JNIEnv* env, jobject /*thiz*/, jlong handle,
        jstring jhost, jint port, jstring juser, jstring jpass, jstring jdomain,
        jstring /*jgwHost*/, jint /*gwPort*/,
        jint width, jint height, jint dpiScale,
        jint graphicsMode, jint bandwidthProfile, jboolean avc420Only, jint colorDepth,
        jboolean fontSmoothing, jboolean showWallpaper,
        jboolean fullWindowDrag, jboolean menuAnimations,
        jboolean clipboardSync, jint clipboardScope, jint audioMode,
        jboolean audioCapture,
        jboolean nlaEnabled, jboolean ignoreCert, jboolean isRetry) {
    auto* ctx = reinterpret_cast<RdpContextHolder*>(handle);
    if (!ctx) return JNI_FALSE;
    if (ctx->worker.joinable()) {
        ctx->running.store(false);
#if !defined(USE_FREERDP_STUB)
        {
            std::lock_guard<std::mutex> lock(ctx->instanceMutex);
            if (ctx->instance && ctx->instance->context) {
                freerdp_abort_connect_context(ctx->instance->context);
            }
        }
#endif
        ctx->worker.join();
#if !defined(USE_FREERDP_STUB)
        releaseContext(ctx);
#endif
    }

    ctx->desktopWidth.store(width);
    ctx->desktopHeight.store(height);
    ctx->stubCursorX.store(width / 2);
    ctx->stubCursorY.store(height / 2);
    ctx->codecFallbackRequested.store(false);
    ctx->desiredOutputSuppressed.store(false);
    {
        std::lock_guard<std::mutex> lock(ctx->dispMutex);
        ctx->dispCapsReady = false;
        ctx->hasPendingDispResize = false;
    }
#if !defined(USE_FREERDP_STUB)
    {
        std::lock_guard<std::mutex> lock(ctx->clipMutex);
        ctx->clipboardScope = clipboardScope;
        ctx->remoteClipLocked = false;
    }
#endif
    ctx->running.store(true);

#if defined(USE_FREERDP_STUB)
    const char* hostStr = env->GetStringUTFChars(jhost, nullptr);
    LOGI("Stub connecting %s:%d (%dx%d @ %d%%, audioMode=%d)", hostStr, port, width, height, dpiScale, audioMode);
    env->ReleaseStringUTFChars(jhost, hostStr);
    ctx->worker = std::thread([ctx]() { runStubRenderLoop(ctx); });
    return JNI_TRUE;
#else
    ctx->connectStart = std::chrono::steady_clock::now();
    PERF_LOG("[RDP_PERF] stage=JNI_CONNECT_ENTER size=%dx%d dpi=%d gfx=%d bw=%d nla=%d",
             width, height, dpiScale, graphicsMode, bandwidthProfile, nlaEnabled ? 1 : 0);
    static std::once_flag s_osslLegacyOnce;
    std::call_once(s_osslLegacyOnce, []() {
        LOGI("ENV HOME=%s OPENSSL_MODULES=%s OPENSSL_CONF=%s",
             getenv("HOME") ? getenv("HOME") : "NULL",
             getenv("OPENSSL_MODULES") ? getenv("OPENSSL_MODULES") : "NULL",
             getenv("OPENSSL_CONF") ? getenv("OPENSSL_CONF") : "NULL");
        const char* modulesDir = getenv("OPENSSL_MODULES");
        ERR_clear_error();
        if (modulesDir) {
            OSSL_PROVIDER_set_default_search_path(nullptr, modulesDir);
            char legacyPath[512] = { 0 };
            snprintf(legacyPath, sizeof(legacyPath), "%s/legacy.so", modulesDir);
            void* probe = dlopen(legacyPath, RTLD_NOW | RTLD_LOCAL);
            if (probe) {
                LOGI("dlopen(%s) OK", legacyPath);
                auto init = reinterpret_cast<OSSL_provider_init_fn*>(
                    dlsym(probe, "OSSL_provider_init"));
                if (init && OSSL_PROVIDER_add_builtin(nullptr, "legacy", init)) {
                    LOGI("registered legacy provider via OSSL_PROVIDER_add_builtin");
                } else {
                    LOGE("register legacy builtin failed: %s",
                         init ? "add_builtin returned false" : dlerror());
                }
                // 故意不 dlclose：provider 回调需要模块常驻
            } else {
                LOGE("dlopen(%s) failed: %s", legacyPath, dlerror());
            }
        }

        OSSL_PROVIDER* legacyProvider = OSSL_PROVIDER_load(nullptr, "legacy");
        if (legacyProvider) {
            LOGI("OpenSSL legacy provider loaded");
        } else {
            unsigned long osslErr = 0;
            while ((osslErr = ERR_get_error()) != 0) {
                char osslErrBuf[256] = { 0 };
                ERR_error_string_n(osslErr, osslErrBuf, sizeof(osslErrBuf) - 1);
                LOGE("OpenSSL legacy provider load error: %s", osslErrBuf);
            }
        }
    });

    ctx->firstFrameShown.store(false, std::memory_order_release);
    notifyState(ctx, 1, "[15%] 正在初始化 RDP 会话...");
    ctx->ignoreCert = ignoreCert;
    if (!ensureContext(ctx)) {
        notifyState(ctx, 3, "FreeRDP context 创建失败");
        return JNI_FALSE;
    }
    // instance/context 由 client/common 创建，回调在 rdpClientNew() 中设置。
    auto* customCtx = reinterpret_cast<CustomRdpContext*>(ctx->instance->context);
    customCtx->holder = ctx;

    rdpSettings* settings = ctx->instance->context->settings;
    const char* hostStr = env->GetStringUTFChars(jhost, nullptr);
    const char* userStr = env->GetStringUTFChars(juser, nullptr);
    const char* passStr = env->GetStringUTFChars(jpass, nullptr);
    const char* domStr = env->GetStringUTFChars(jdomain, nullptr);

    freerdp_settings_set_string(settings, FreeRDP_ServerHostname, hostStr);
    freerdp_settings_set_uint32(settings, FreeRDP_ServerPort, static_cast<UINT32>(port));
    if (strlen(userStr) > 0) freerdp_settings_set_string(settings, FreeRDP_Username, userStr);
    if (strlen(passStr) > 0) freerdp_settings_set_string(settings, FreeRDP_Password, passStr);
    if (strlen(domStr) > 0) freerdp_settings_set_string(settings, FreeRDP_Domain, domStr);

    const bool isLocalTunnel =
        (hostStr != nullptr && (strcmp(hostStr, "127.0.0.1") == 0 || strcmp(hostStr, "localhost") == 0));

    env->ReleaseStringUTFChars(jhost, hostStr);
    env->ReleaseStringUTFChars(juser, userStr);
    env->ReleaseStringUTFChars(jpass, passStr);
    env->ReleaseStringUTFChars(jdomain, domStr);

    const int clampedDpi = std::clamp(static_cast<int>(dpiScale), 100, 500);
    const int physW = std::clamp((static_cast<int>(width) * 254) / 960, 100, 2000);
    const int physH = std::clamp((static_cast<int>(height) * 254) / 960, 100, 2000);
    freerdp_settings_set_uint32(settings, FreeRDP_DesktopWidth, static_cast<UINT32>(width));
    freerdp_settings_set_uint32(settings, FreeRDP_DesktopHeight, static_cast<UINT32>(height));
    freerdp_settings_set_uint32(settings, FreeRDP_DesktopPhysicalWidth, static_cast<UINT32>(physW));
    freerdp_settings_set_uint32(settings, FreeRDP_DesktopPhysicalHeight, static_cast<UINT32>(physH));
    freerdp_settings_set_uint32(settings, FreeRDP_DesktopScaleFactor, static_cast<UINT32>(clampedDpi));
    freerdp_settings_set_uint32(settings, FreeRDP_DeviceScaleFactor, 100);
    freerdp_settings_set_uint32(settings, FreeRDP_ColorDepth, static_cast<UINT32>(colorDepth));
    const UINT32 tcpConnTimeoutMs = isRetry ? 4500 : (isLocalTunnel ? 7500 : 7000);
    // TcpAckTimeout 作用于整个会话（TCP_USER_TIMEOUT），直连保持 10s 以免弱网误断；本地隧道回环可缩短。
    const UINT32 tcpAckTimeoutMs = isRetry ? 7500 : 15000;
    const long long nudgeWaitMs = isRetry ? 1800 : 2000;
    const long long firstFrameTimeoutMs = isRetry ? 10000 : 8000;
    freerdp_settings_set_uint32(settings, FreeRDP_TcpConnectTimeout, tcpConnTimeoutMs);
    freerdp_settings_set_uint32(settings, FreeRDP_TcpAckTimeout, tcpAckTimeoutMs);

    // graphicsMode: 0=HYBRID, 1=OFFICE_SHARP_RFX, 2=VIDEO_AVC444, 3=LEGACY_GDI
    // bandwidthProfile: 0=AUTO, 1=LOW_DATA, 2=BALANCED, 3=HIGH_QUALITY
    const BOOL useGfx = graphicsMode != 3;
    const BOOL useRfxProg = (graphicsMode == 0 || graphicsMode == 1);
    const BOOL useH264 = (graphicsMode == 0 || graphicsMode == 2);
    const BOOL useAvc444V1 = (graphicsMode == 2) && !avc420Only;
    const BOOL useAvc444V2 = (graphicsMode == 0 || graphicsMode == 2) && !avc420Only;
    UINT32 connType;
    if (bandwidthProfile == 1) {
        connType = CONNECTION_TYPE_BROADBAND_LOW;
    } else if (bandwidthProfile == 2) {
        connType = CONNECTION_TYPE_BROADBAND_HIGH;
    } else if (bandwidthProfile == 3) {
        connType = CONNECTION_TYPE_LAN;
    } else {
        connType = (graphicsMode == 2) ? CONNECTION_TYPE_LAN
                 : (graphicsMode == 1) ? CONNECTION_TYPE_WAN
                                       : CONNECTION_TYPE_BROADBAND_HIGH;
    }

    freerdp_settings_set_bool(settings, FreeRDP_SupportGraphicsPipeline, useGfx);
    freerdp_settings_set_bool(settings, FreeRDP_RemoteFxCodec, useRfxProg);
    freerdp_settings_set_bool(settings, FreeRDP_GfxProgressive, useRfxProg);
    freerdp_settings_set_bool(settings, FreeRDP_GfxProgressiveV2, useRfxProg);
    freerdp_settings_set_bool(settings, FreeRDP_GfxPlanar, useRfxProg);
    freerdp_settings_set_bool(settings, FreeRDP_GfxH264, useH264);
    freerdp_settings_set_bool(settings, FreeRDP_GfxAVC444, useAvc444V1);
    freerdp_settings_set_bool(settings, FreeRDP_GfxAVC444v2, useAvc444V2);
    freerdp_settings_set_bool(settings, FreeRDP_SupportVideoOptimized, graphicsMode == 2);

    // 两阶段 AutoDetect：
    // 1) MCS Connect Initial 前设为 FALSE，不宣告 RNS_UD_CS_SUPPORT_NETCHAR_AUTODETECT，消除建连期 5.1s 干等；
    // 2) 同时保持 SupportHeartbeatPdu=TRUE 以建立并加入 messageChannelId=1008，并在 MCS_CREATE_RESPONSE
    //    状态回调（onConnectionStateChange）立即恢复 NetworkAutoDetect=TRUE，正常应答 1008 通道会话期连续 RTT/BW 探测。
    freerdp_settings_set_bool(settings, FreeRDP_SupportMultitransport, FALSE);
    freerdp_settings_set_uint32(settings, FreeRDP_MultitransportFlags, 0);
    freerdp_settings_set_bool(settings, FreeRDP_SupportHeartbeatPdu, TRUE);
    freerdp_settings_set_uint32(settings, FreeRDP_ConnectionType, connType);
    freerdp_settings_set_bool(settings, FreeRDP_NetworkAutoDetect, FALSE);
    freerdp_settings_set_bool(settings, FreeRDP_CompressionEnabled, TRUE);
    freerdp_settings_set_uint32(settings, FreeRDP_CompressionLevel, PACKET_COMPR_TYPE_RDP8);
    freerdp_settings_set_bool(settings, FreeRDP_GfxSmallCache, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_BitmapCacheEnabled, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_BitmapCacheV3Enabled, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_SuppressOutput, TRUE);

    LOGI("graphicsMode=%d bw=%d avc420Only=%d useGfx=%d rfxProg=%d h264=%d avc444=%d avc444v2=%d connType=%u",
         graphicsMode, bandwidthProfile, avc420Only ? 1 : 0, useGfx, useRfxProg, useH264, useAvc444V1, useAvc444V2, connType);

    freerdp_settings_set_bool(settings, FreeRDP_AudioPlayback, audioMode == 0);
    freerdp_settings_set_bool(settings, FreeRDP_RemoteConsoleAudio, audioMode == 1);
    freerdp_settings_set_bool(settings, FreeRDP_AudioCapture, audioCapture ? TRUE : FALSE);

    freerdp_settings_set_bool(settings, FreeRDP_SupportDisplayControl, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_MultiTouchInput, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_MultiTouchGestures, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_AllowFontSmoothing, fontSmoothing);
    freerdp_settings_set_bool(settings, FreeRDP_DisableWallpaper, !showWallpaper);
    freerdp_settings_set_bool(settings, FreeRDP_DisableFullWindowDrag, !fullWindowDrag);
    freerdp_settings_set_bool(settings, FreeRDP_DisableMenuAnims, !menuAnimations);
    freerdp_settings_set_bool(settings, FreeRDP_RedirectClipboard, clipboardSync);
    freerdp_settings_set_bool(settings, FreeRDP_NlaSecurity, nlaEnabled);
    // 设为 FALSE 以触发 onVerifyCertificateEx 回调上报 [68%] TLS 完成进度；
    // 当 ctx->ignoreCert == true 时回调仍直接返回 2（静默信任，无需弹窗）。
    freerdp_settings_set_bool(settings, FreeRDP_IgnoreCertificate, FALSE);
    // 仅使用 NTLM，跳过 Kerberos / PKU2U 查找，避免非域环境下超时
    freerdp_settings_set_string(settings, FreeRDP_AuthenticationPackageList, "ntlm");
    freerdp_settings_set_string(settings, FreeRDP_ClientHostname, "Android");

    // 在连接前、所有 settings 就绪后初始化 GDI，使 RDPGFX 动态通道连上时
    // onChannelConnected 可立即调用 gdi_graphics_pipeline_init 接管 AVC/H.264
    // 帧（由 FreeRDP 内建 MediaCodec 后端硬件解码）。此前放在 PostConnect 太晚，
    // GFX 通道连接时 gdi 仍为空，图形管线从未启用，服务端回退为全屏 GDI 位图
    // 更新（约 5.6MB/s、一页一页刷）。
    if (!gdi_init(ctx->instance, PIXEL_FORMAT_RGBA32)) {
        LOGE("gdi_init failed (before connect)");
        releaseContext(ctx);
        notifyState(ctx, 3, "GDI 初始化失败");
        return JNI_FALSE;
    }
    LOGI("GDI initialized before connect (%dx%d, depth=%d)", width, height, colorDepth);
    PERF_LOG("[RDP_PERF] stage=JNI_GDI_INIT_DONE t_ms=%lld", elapsedMs(ctx));
    PERF_LOG("[RDP_PERF] stage=JNI_SETTINGS_VERIFY t_ms=%lld multi=%d multiFlags=0x%x autoDetectInit=%d heartbeat=%d connType=%u nla=%d ext=%d tls=%d authPkg=%s tcpConn=%u tcpAck=%u isRetry=%d ffTimeout=%lld",
             elapsedMs(ctx),
             freerdp_settings_get_bool(settings, FreeRDP_SupportMultitransport) ? 1 : 0,
             freerdp_settings_get_uint32(settings, FreeRDP_MultitransportFlags),
             freerdp_settings_get_bool(settings, FreeRDP_NetworkAutoDetect) ? 1 : 0,
             freerdp_settings_get_bool(settings, FreeRDP_SupportHeartbeatPdu) ? 1 : 0,
             freerdp_settings_get_uint32(settings, FreeRDP_ConnectionType),
             freerdp_settings_get_bool(settings, FreeRDP_NlaSecurity) ? 1 : 0,
             freerdp_settings_get_bool(settings, FreeRDP_ExtSecurity) ? 1 : 0,
             freerdp_settings_get_bool(settings, FreeRDP_TlsSecurity) ? 1 : 0,
             freerdp_settings_get_string(settings, FreeRDP_AuthenticationPackageList)
                 ? freerdp_settings_get_string(settings, FreeRDP_AuthenticationPackageList)
                 : "NULL",
             freerdp_settings_get_uint32(settings, FreeRDP_TcpConnectTimeout),
             freerdp_settings_get_uint32(settings, FreeRDP_TcpAckTimeout),
             isRetry ? 1 : 0,
             firstFrameTimeoutMs);

    ctx->worker = std::thread([ctx, nudgeWaitMs, firstFrameTimeoutMs]() {
        static const char* kConnectLoggers[] = {
            "com.freerdp.core.connection",
            "com.freerdp.core.nla",
            "com.freerdp.core.nego",
            "com.freerdp.core.rdp",
            "com.freerdp.core.autodetect",
            "com.winpr.sspi",
        };
        auto setConnectLogLevel = [](DWORD lvl) {
            for (const char* name : kConnectLoggers) {
                wLog* l = WLog_Get(name);
                if (l) WLog_SetLogLevel(l, lvl);
            }
        };
        setConnectLogLevel(WLOG_DEBUG);
        PERF_LOG("[RDP_PERF] stage=FREERDP_CONNECT_BEGIN t_ms=%lld", elapsedMs(ctx));
        if (!freerdp_connect(ctx->instance)) {
            setConnectLogLevel(WLOG_WARN);
            UINT32 err = freerdp_get_last_error(ctx->instance->context);
            const char* errName = freerdp_get_last_error_name(err);
            const char* errDesc = freerdp_get_last_error_string(err);
            PERF_LOG("[RDP_PERF] stage=FREERDP_CONNECT_RETURNED t_ms=%lld ok=0 err=%s(0x%08X)",
                     elapsedMs(ctx), errName ? errName : "UNKNOWN", err);
            char msg[256];
            snprintf(msg, sizeof(msg), "连接失败: %s (0x%08X)",
                     errName ? errName : "UNKNOWN", err);
            LOGE("freerdp_connect failed: %s - %s", msg, errDesc ? errDesc : "");
            notifyState(ctx, 3, msg);
            return;
        }
        setConnectLogLevel(WLOG_WARN);
        PERF_LOG("[RDP_PERF] stage=FREERDP_CONNECT_RETURNED t_ms=%lld ok=1 firstFrameShown=%d gfx=%p",
                 elapsedMs(ctx),
                 ctx->firstFrameShown.load(std::memory_order_acquire) ? 1 : 0,
                 (void*)ctx->gfx);
        // 保持加载提示直到首帧真正通过 onEndPaint 渲染上屏，不再提前刷出空白 primary_buffer（消除白屏卡顿）
        if (!ctx->firstFrameShown.load(std::memory_order_acquire)) {
            char buf[128];
            snprintf(buf, sizeof(buf), "[90%%] 已登录 (%.1fs)，正在等待 Windows 首帧画面...",
                     elapsedSec(ctx));
            notifyState(ctx, 1, buf);
        } else {
            notifyState(ctx, 2, "已连接");
        }
        bool lastSuppressed = false;
        const auto postConnectTime = std::chrono::steady_clock::now();
        long long lastNudgeMs = -100000;
        while (ctx->running.load() && !freerdp_shall_disconnect_context(ctx->instance->context)) {
            if (!ctx->firstFrameShown.load(std::memory_order_acquire)) {
                const auto waitMs = std::chrono::duration_cast<std::chrono::milliseconds>(
                    std::chrono::steady_clock::now() - postConnectTime).count();
                if (waitMs >= nudgeWaitMs && waitMs - lastNudgeMs >= 2500) {
                    lastNudgeMs = waitMs;
                    RECTANGLE_16 rect{};
                    rect.left = 0;
                    rect.top = 0;
                    rect.right = static_cast<UINT16>(ctx->desktopWidth.load());
                    rect.bottom = static_cast<UINT16>(ctx->desktopHeight.load());
                    if (ctx->instance->context->update && ctx->instance->context->update->SuppressOutput) {
                        ctx->instance->context->update->SuppressOutput(ctx->instance->context, 0, nullptr);
                        ctx->instance->context->update->SuppressOutput(ctx->instance->context, 1, &rect);
                    }
                    if (ctx->instance->context->update && ctx->instance->context->update->RefreshRect) {
                        ctx->instance->context->update->RefreshRect(ctx->instance->context, 1, &rect);
                    }
                    {
                        DispClientContext* dispCtx = nullptr; bool dispReady = false;
                        { std::lock_guard<std::mutex> lk(ctx->dispMutex); dispCtx = ctx->disp; dispReady = (dispCtx != nullptr && dispCtx->SendMonitorLayout != nullptr && ctx->dispCapsReady); }
                        if (dispReady) {
                            DISPLAY_CONTROL_MONITOR_LAYOUT layout{};
                            layout.Flags = DISPLAY_CONTROL_MONITOR_PRIMARY;
                            layout.Width = static_cast<UINT32>(ctx->desktopWidth.load());
                            layout.Height = static_cast<UINT32>(ctx->desktopHeight.load());
                            layout.PhysicalWidth = static_cast<UINT32>(std::clamp((ctx->desktopWidth.load() * 254) / 960, 100, 2000));
                            layout.PhysicalHeight = static_cast<UINT32>(std::clamp((ctx->desktopHeight.load() * 254) / 960, 100, 2000));
                            layout.Orientation = (layout.Width >= layout.Height) ? ORIENTATION_LANDSCAPE : 1;
                            layout.DesktopScaleFactor = 200;
                            layout.DeviceScaleFactor = 100;
                            dispCtx->SendMonitorLayout(dispCtx, 1, &layout);
                            PERF_LOG("[RDP_PERF] stage=FREERDP_DISP_LAYOUT_NUDGE wait_ms=%lld %ux%u", static_cast<long long>(waitMs), layout.Width, layout.Height);
                        }
                    }
                    void* winPtr = nullptr;
                    {
                        std::lock_guard<std::mutex> lk(ctx->windowMutex);
                        winPtr = (void*)ctx->window;
                    }
                    PERF_LOG("[RDP_PERF] stage=FREERDP_REFRESH_RECT_NUDGE t_ms=%lld wait_ms=%lld gfx=%p gdi=%p win=%p frames=%llu",
                             elapsedMs(ctx), static_cast<long long>(waitMs),
                             (void*)ctx->gfx,
                             (void*)ctx->instance->context->gdi,
                             winPtr,
                             static_cast<unsigned long long>(g_rdp_frame_count.load(std::memory_order_relaxed)));
                } else if (waitMs >= firstFrameTimeoutMs) {
                    void* winPtr = nullptr;
                    {
                        std::lock_guard<std::mutex> lk(ctx->windowMutex);
                        winPtr = (void*)ctx->window;
                    }
                    PERF_LOG("[RDP_PERF] stage=FREERDP_FIRST_FRAME_TIMEOUT t_ms=%lld wait_ms=%lld gfx=%p gdi=%p win=%p frames=%llu",
                             elapsedMs(ctx), static_cast<long long>(waitMs),
                             (void*)ctx->gfx,
                             (void*)ctx->instance->context->gdi,
                             winPtr,
                             static_cast<unsigned long long>(g_rdp_frame_count.load(std::memory_order_relaxed)));
                    notifyState(ctx, 3, "等待首帧画面超时 (FIRST_FRAME_TIMEOUT)");
                    freerdp_disconnect(ctx->instance);
                    return;
                }
            }
            bool wantSuppressed = ctx->desiredOutputSuppressed.load();
            if (wantSuppressed != lastSuppressed && ctx->instance->context->update &&
                ctx->instance->context->update->SuppressOutput) {
                RECTANGLE_16 rect{};
                rect.left = 0;
                rect.top = 0;
                rect.right = static_cast<UINT16>(ctx->desktopWidth.load());
                rect.bottom = static_cast<UINT16>(ctx->desktopHeight.load());
                BYTE allow = wantSuppressed ? 0 : 1;
                if (ctx->instance->context->update->SuppressOutput(
                        ctx->instance->context, allow, allow ? &rect : nullptr)) {
                    lastSuppressed = wantSuppressed;
                    LOGI("SuppressOutput sent: allow=%d (%ux%u)", allow, rect.right, rect.bottom);
                }
            }
            HANDLE handles[64];
            DWORD count = freerdp_get_event_handles(ctx->instance->context, handles, 64);
            if (count == 0) break;
            WaitForMultipleObjects(count, handles, FALSE, 50);
            if (!freerdp_check_event_handles(ctx->instance->context)) {
                UINT32 err = freerdp_get_last_error(ctx->instance->context);
                const char* errName = freerdp_get_last_error_name(err);
                char msg[256];
                snprintf(msg, sizeof(msg), "会话中断: %s (0x%08X)", errName ? errName : "UNKNOWN", err);
                notifyState(ctx, 3, msg);
                freerdp_disconnect(ctx->instance);
                return;
            }
        }
        freerdp_disconnect(ctx->instance);
        notifyState(ctx, 0, "已断开");
    });
    return JNI_TRUE;
#endif
}

JNIEXPORT void JNICALL
Java_com_carriez_flutter_1hbb_rdp_FreeRdpBridge_nativeAttachSurface(
        JNIEnv* env, jobject /*thiz*/, jlong handle, jobject surface, jint width, jint height) {
    auto* ctx = reinterpret_cast<RdpContextHolder*>(handle);
    if (!ctx) return;
    {
        std::lock_guard<std::mutex> lock(ctx->windowMutex);
        if (ctx->window) {
            ANativeWindow_release(ctx->window);
            ctx->window = nullptr;
        }
        if (surface) {
            ctx->window = ANativeWindow_fromSurface(env, surface);
            ctx->surfaceWidth = width;
            ctx->surfaceHeight = height;
            ctx->desiredOutputSuppressed.store(false);
            LOGI("nativeAttachSurface: win=%p %dx%d", (void*)ctx->window, width, height);
        }
    }
#if !defined(USE_FREERDP_STUB)
    if (ctx->firstFrameShown.load(std::memory_order_acquire)) {
        std::lock_guard<std::mutex> lock(ctx->instanceMutex);
        if (ctx->instance && ctx->instance->context && ctx->instance->context->gdi &&
            ctx->instance->context->gdi->primary_buffer) {
            rdpGdi* gdi = ctx->instance->context->gdi;
            renderBufferToWindow(ctx, gdi->primary_buffer, gdi->width, gdi->height, gdi->stride);
        }
    }
#endif
}

JNIEXPORT void JNICALL
Java_com_carriez_flutter_1hbb_rdp_FreeRdpBridge_nativeDetachSurface(
        JNIEnv* /*env*/, jobject /*thiz*/, jlong handle) {
    auto* ctx = reinterpret_cast<RdpContextHolder*>(handle);
    if (!ctx) return;
    ctx->desiredOutputSuppressed.store(true);
    std::lock_guard<std::mutex> lock(ctx->windowMutex);
    if (ctx->window) {
        LOGI("nativeDetachSurface: release win=%p", (void*)ctx->window);
        ANativeWindow_release(ctx->window);
        ctx->window = nullptr;
    }
}

JNIEXPORT void JNICALL
Java_com_carriez_flutter_1hbb_rdp_FreeRdpBridge_nativeUpdateResolution(
        JNIEnv* /*env*/, jobject /*thiz*/, jlong handle, jint width, jint height, jint dpiScale) {
    auto* ctx = reinterpret_cast<RdpContextHolder*>(handle);
    if (!ctx) return;
    ctx->desktopWidth.store(width);
    ctx->desktopHeight.store(height);
#if !defined(USE_FREERDP_STUB)
    DispClientContext* dispCtx = nullptr;
    bool ready = false;
    {
        std::lock_guard<std::mutex> lock(ctx->dispMutex);
        dispCtx = ctx->disp;
        ready = (dispCtx != nullptr && dispCtx->SendMonitorLayout != nullptr && ctx->dispCapsReady);
        if (ready) {
            ctx->hasPendingDispResize = false;
        } else {
            ctx->pendingDispWidth = width;
            ctx->pendingDispHeight = height;
            ctx->pendingDispDpi = dpiScale;
            ctx->hasPendingDispResize = true;
        }
    }
    if (ready) {
        DISPLAY_CONTROL_MONITOR_LAYOUT layout{};
        layout.Flags = DISPLAY_CONTROL_MONITOR_PRIMARY;
        layout.Width = static_cast<UINT32>(width);
        layout.Height = static_cast<UINT32>(height);
        layout.PhysicalWidth = static_cast<UINT32>(std::clamp((static_cast<int>(width) * 254) / 960, 100, 2000));
        layout.PhysicalHeight = static_cast<UINT32>(std::clamp((static_cast<int>(height) * 254) / 960, 100, 2000));
        layout.Orientation = (width >= height) ? ORIENTATION_LANDSCAPE : 1;
        layout.DesktopScaleFactor = static_cast<UINT32>(std::clamp(static_cast<int>(dpiScale), 100, 500));
        layout.DeviceScaleFactor = 100;
        dispCtx->SendMonitorLayout(dispCtx, 1, &layout);
        LOGI("SendMonitorLayout: %dx%d @ %d%%", width, height, dpiScale);
    } else {
        LOGI("Queued pending SendMonitorLayout: %dx%d @ %d%%", width, height, dpiScale);
    }
#endif
}

JNIEXPORT void JNICALL
Java_com_carriez_flutter_1hbb_rdp_FreeRdpBridge_nativeNotifyCodecFallback(
        JNIEnv* /*env*/, jobject /*thiz*/, jlong handle) {
    auto* ctx = reinterpret_cast<RdpContextHolder*>(handle);
    if (!ctx) return;
    ctx->codecFallbackRequested.store(true);
}

JNIEXPORT void JNICALL
Java_com_carriez_flutter_1hbb_rdp_FreeRdpBridge_nativeSendMouseEvent(
        JNIEnv* /*env*/, jobject /*thiz*/, jlong handle, jint flags, jint x, jint y) {
    auto* ctx = reinterpret_cast<RdpContextHolder*>(handle);
    if (!ctx) return;
    ctx->stubCursorX.store(x);
    ctx->stubCursorY.store(y);
#if !defined(USE_FREERDP_STUB)
    if (ctx->instance && ctx->instance->context && ctx->instance->context->input) {
        freerdp_input_send_mouse_event(ctx->instance->context->input,
                                       static_cast<UINT16>(flags),
                                       static_cast<UINT16>(x),
                                       static_cast<UINT16>(y));
    }
#endif
}

JNIEXPORT void JNICALL
Java_com_carriez_flutter_1hbb_rdp_FreeRdpBridge_nativeSendKeyEvent(
        JNIEnv* /*env*/, jobject /*thiz*/, jlong handle, jboolean down, jint scanCode, jboolean extended) {
    auto* ctx = reinterpret_cast<RdpContextHolder*>(handle);
    if (!ctx) return;
#if !defined(USE_FREERDP_STUB)
    if (ctx->instance && ctx->instance->context && ctx->instance->context->input) {
        UINT16 flags = (down ? KBD_FLAGS_DOWN : KBD_FLAGS_RELEASE) |
                       (extended ? KBD_FLAGS_EXTENDED : 0);
        freerdp_input_send_keyboard_event(ctx->instance->context->input, flags, static_cast<UINT8>(scanCode));
    }
#endif
}

JNIEXPORT void JNICALL
Java_com_carriez_flutter_1hbb_rdp_FreeRdpBridge_nativeSendUnicodeEvent(
        JNIEnv* /*env*/, jobject /*thiz*/, jlong handle, jboolean down, jint unicodeChar) {
    auto* ctx = reinterpret_cast<RdpContextHolder*>(handle);
    if (!ctx) return;
#if !defined(USE_FREERDP_STUB)
    if (ctx->instance && ctx->instance->context && ctx->instance->context->input) {
        UINT16 flags = down ? KBD_FLAGS_DOWN : KBD_FLAGS_RELEASE;
        freerdp_input_send_unicode_keyboard_event(ctx->instance->context->input,
                                                  flags,
                                                  static_cast<UINT16>(unicodeChar));
    }
#endif
}

JNIEXPORT void JNICALL
Java_com_carriez_flutter_1hbb_rdp_FreeRdpBridge_nativeSendClipboardText(
        JNIEnv* env, jobject /*thiz*/, jlong handle, jstring jtext) {
    auto* ctx = reinterpret_cast<RdpContextHolder*>(handle);
    if (!ctx || !jtext) return;
    const char* txt = env->GetStringUTFChars(jtext, nullptr);
    if (!txt) return;
    std::string textStr(txt);
    env->ReleaseStringUTFChars(jtext, txt);
#if !defined(USE_FREERDP_STUB)
    CliprdrClientContext* clip = nullptr;
    bool ready = false;
    {
        std::lock_guard<std::mutex> lock(ctx->clipMutex);
        clearAllClipboardData(ctx);
        ctx->localClipTextUtf8 = std::move(textStr);
        ctx->localClipKind = 1;
        clip = ctx->cliprdr;
        ready = ctx->clipReady;
    }
    if (clip && ready) {
        sendClipClientFormatList(clip, ctx);
    }
#endif
}

JNIEXPORT void JNICALL
Java_com_carriez_flutter_1hbb_rdp_FreeRdpBridge_nativeSendClipboardImage(
        JNIEnv* env, jobject /*thiz*/, jlong handle, jbyteArray jpng) {
    auto* ctx = reinterpret_cast<RdpContextHolder*>(handle);
    if (!ctx || !jpng) return;
    const jsize len = env->GetArrayLength(jpng);
    if (len <= 0) return;
    std::vector<uint8_t> bytes(static_cast<size_t>(len));
    env->GetByteArrayRegion(jpng, 0, len, reinterpret_cast<jbyte*>(bytes.data()));
#if !defined(USE_FREERDP_STUB)
    CliprdrClientContext* clip = nullptr;
    bool ready = false;
    {
        std::lock_guard<std::mutex> lock(ctx->clipMutex);
        clearAllClipboardData(ctx);
        ctx->localImagePng = std::move(bytes);
        ctx->localClipKind = 2;
        clip = ctx->cliprdr;
        ready = ctx->clipReady;
    }
    if (clip && ready) {
        sendClipClientFormatList(clip, ctx);
    }
#endif
}

JNIEXPORT void JNICALL
Java_com_carriez_flutter_1hbb_rdp_FreeRdpBridge_nativeSendClipboardFiles(
        JNIEnv* env, jobject /*thiz*/, jlong handle,
        jobjectArray jnames, jlongArray jsizes, jintArray jfds) {
    auto* ctx = reinterpret_cast<RdpContextHolder*>(handle);
    if (!ctx || !jnames || !jsizes || !jfds) return;
    const jsize count = env->GetArrayLength(jnames);
    if (count <= 0) return;
    std::vector<jlong> sizes(static_cast<size_t>(count));
    std::vector<jint> fds(static_cast<size_t>(count));
    env->GetLongArrayRegion(jsizes, 0, count, sizes.data());
    env->GetIntArrayRegion(jfds, 0, count, fds.data());
    std::vector<RdpContextHolder::LocalFileEntry> entries;
    entries.reserve(static_cast<size_t>(count));
    for (jsize i = 0; i < count; ++i) {
        auto jname = static_cast<jstring>(env->GetObjectArrayElement(jnames, i));
        const char* cstr = jname ? env->GetStringUTFChars(jname, nullptr) : nullptr;
        RdpContextHolder::LocalFileEntry e;
        e.nameUtf8 = cstr ? cstr : "file";
        e.size = sizes[static_cast<size_t>(i)];
        e.fd = fds[static_cast<size_t>(i)];
        if (cstr) env->ReleaseStringUTFChars(jname, cstr);
        if (jname) env->DeleteLocalRef(jname);
        entries.push_back(std::move(e));
    }
#if !defined(USE_FREERDP_STUB)
    CliprdrClientContext* clip = nullptr;
    bool ready = false;
    {
        std::lock_guard<std::mutex> lock(ctx->clipMutex);
        closeFileEntries(ctx->localFiles);
        ctx->localClipTextUtf8.clear();
        ctx->localImagePng.clear();
        ctx->localFiles = std::move(entries);
        ctx->localClipKind = 3;
        clip = ctx->cliprdr;
        ready = ctx->clipReady;
    }
    if (clip && ready) {
        sendClipClientFormatList(clip, ctx);
    }
#endif
}

JNIEXPORT void JNICALL
Java_com_carriez_flutter_1hbb_rdp_FreeRdpBridge_nativeRequestRemoteImage(
        JNIEnv* /*env*/, jobject /*thiz*/, jlong handle, jint formatId) {
    auto* ctx = reinterpret_cast<RdpContextHolder*>(handle);
    if (!ctx) return;
#if !defined(USE_FREERDP_STUB)
    CliprdrClientContext* clip = nullptr;
    {
        std::lock_guard<std::mutex> lock(ctx->clipMutex);
        ctx->clipRequestedFormatId = static_cast<UINT32>(formatId);
        ctx->remoteImageIsPng = (static_cast<UINT32>(formatId) == ctx->remotePngFormatId);
        clip = ctx->cliprdr;
    }
    if (clip && clip->ClientFormatDataRequest) {
        CLIPRDR_FORMAT_DATA_REQUEST req{};
        req.requestedFormatId = static_cast<UINT32>(formatId);
        clip->ClientFormatDataRequest(clip, &req);
    }
#endif
}

JNIEXPORT void JNICALL
Java_com_carriez_flutter_1hbb_rdp_FreeRdpBridge_nativeRequestRemoteFileChunk(
        JNIEnv* /*env*/, jobject /*thiz*/, jlong handle,
        jint streamId, jint listIndex, jlong offset, jint length) {
    auto* ctx = reinterpret_cast<RdpContextHolder*>(handle);
    if (!ctx) return;
#if !defined(USE_FREERDP_STUB)
    CliprdrClientContext* clip = nullptr;
    bool locked = false;
    UINT32 lockId = 0;
    {
        std::lock_guard<std::mutex> lock(ctx->clipMutex);
        clip = ctx->cliprdr;
        locked = ctx->remoteClipLocked;
        lockId = ctx->remoteClipDataId;
    }
    if (clip && clip->ClientFileContentsRequest) {
        const uint64_t pos = static_cast<uint64_t>(std::max<jlong>(0, offset));
        CLIPRDR_FILE_CONTENTS_REQUEST req{};
        req.streamId = static_cast<UINT32>(streamId);
        req.listIndex = static_cast<UINT32>(listIndex);
        req.dwFlags = FILECONTENTS_RANGE;
        req.nPositionLow = static_cast<UINT32>(pos & 0xFFFFFFFFULL);
        req.nPositionHigh = static_cast<UINT32>((pos >> 32) & 0xFFFFFFFFULL);
        req.cbRequested = static_cast<UINT32>(length);
        req.haveClipDataId = locked ? TRUE : FALSE;
        req.clipDataId = lockId;
        clip->ClientFileContentsRequest(clip, &req);
    }
#endif
}

JNIEXPORT void JNICALL
Java_com_carriez_flutter_1hbb_rdp_FreeRdpBridge_nativeReleaseRemoteFileLock(
        JNIEnv* /*env*/, jobject /*thiz*/, jlong handle) {
    auto* ctx = reinterpret_cast<RdpContextHolder*>(handle);
    if (!ctx) return;
#if !defined(USE_FREERDP_STUB)
    CliprdrClientContext* clip = nullptr;
    bool needUnlock = false;
    UINT32 lockId = 0;
    {
        std::lock_guard<std::mutex> lock(ctx->clipMutex);
        clip = ctx->cliprdr;
        if (ctx->remoteClipLocked) {
            ctx->remoteClipLocked = false;
            needUnlock = true;
            lockId = ctx->remoteClipDataId;
        }
    }
    if (needUnlock && clip && clip->ClientUnlockClipboardData) {
        CLIPRDR_UNLOCK_CLIPBOARD_DATA u{};
        u.clipDataId = lockId;
        clip->ClientUnlockClipboardData(clip, &u);
    }
#endif
}

JNIEXPORT jboolean JNICALL
Java_com_carriez_flutter_1hbb_rdp_FreeRdpBridge_nativeSendTouchEvent(
        JNIEnv* /*env*/, jobject /*thiz*/, jlong handle,
        jint action, jint pointerId, jint x, jint y) {
    auto* ctx = reinterpret_cast<RdpContextHolder*>(handle);
    if (!ctx) return JNI_FALSE;
#if !defined(USE_FREERDP_STUB)
    RdpeiClientContext* rdpei = ctx->rdpei;
    if (!rdpei) return JNI_FALSE;
    INT32 contactId = -1;
    switch (action) {
        case 0:
            if (rdpei->TouchBegin) {
                rdpei->TouchBegin(rdpei, static_cast<INT32>(pointerId), x, y, &contactId);
                return JNI_TRUE;
            }
            break;
        case 1:
            if (rdpei->TouchUpdate) {
                rdpei->TouchUpdate(rdpei, static_cast<INT32>(pointerId), x, y, &contactId);
                return JNI_TRUE;
            }
            break;
        case 2:
            if (rdpei->TouchEnd) {
                rdpei->TouchEnd(rdpei, static_cast<INT32>(pointerId), x, y, &contactId);
                return JNI_TRUE;
            }
            break;
        case 3:
            if (rdpei->TouchCancel) {
                rdpei->TouchCancel(rdpei, static_cast<INT32>(pointerId), x, y, &contactId);
                return JNI_TRUE;
            } else if (rdpei->TouchEnd) {
                rdpei->TouchEnd(rdpei, static_cast<INT32>(pointerId), x, y, &contactId);
                return JNI_TRUE;
            }
            break;
        default:
            break;
    }
#endif
    return JNI_FALSE;
}

JNIEXPORT void JNICALL
Java_com_carriez_flutter_1hbb_rdp_FreeRdpBridge_nativeDisconnect(
        JNIEnv* /*env*/, jobject /*thiz*/, jlong handle) {
    auto* ctx = reinterpret_cast<RdpContextHolder*>(handle);
    if (!ctx) return;
    ctx->running.store(false);
#if !defined(USE_FREERDP_STUB)
    {
        std::lock_guard<std::mutex> lock(ctx->instanceMutex);
        if (ctx->instance && ctx->instance->context) {
            freerdp_abort_connect_context(ctx->instance->context);
        }
    }
#endif
    if (ctx->worker.joinable()) ctx->worker.join();
}

JNIEXPORT void JNICALL
Java_com_carriez_flutter_1hbb_rdp_FreeRdpBridge_nativeDestroyContext(
        JNIEnv* env, jobject /*thiz*/, jlong handle) {
    auto* ctx = reinterpret_cast<RdpContextHolder*>(handle);
    if (!ctx) return;
    ctx->running.store(false);
#if !defined(USE_FREERDP_STUB)
    {
        std::lock_guard<std::mutex> lock(ctx->instanceMutex);
        if (ctx->instance && ctx->instance->context) {
            freerdp_abort_connect_context(ctx->instance->context);
        }
    }
#endif
    if (ctx->worker.joinable()) ctx->worker.join();
    {
        std::lock_guard<std::mutex> lock(ctx->windowMutex);
        if (ctx->window) {
            ANativeWindow_release(ctx->window);
            ctx->window = nullptr;
        }
    }
    if (ctx->callbackObj) {
        env->DeleteGlobalRef(ctx->callbackObj);
        ctx->callbackObj = nullptr;
    }
#if !defined(USE_FREERDP_STUB)
    {
        std::lock_guard<std::mutex> lock(ctx->clipMutex);
        clearAllClipboardData(ctx);
    }
    releaseContext(ctx);
#endif
    delete ctx;
}

JNIEXPORT jlong JNICALL
Java_com_carriez_flutter_1hbb_rdp_FreeRdpBridge_nativeGetFrameCount(
        JNIEnv* /*env*/, jobject /*thiz*/) {
    return static_cast<jlong>(g_rdp_frame_count.load(std::memory_order_relaxed));
}

} // extern "C"

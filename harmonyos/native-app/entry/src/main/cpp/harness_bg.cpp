// Harness 深海流体背景：XComponent(surface) + EGL/GLES3 实时渲染。
// 逐行忠实移植 iOS dsh-mobile HarnessBackground.metal 的 harnessFluid（工作模式手机/平板构图）：
//   - 空间 FBM 场（q/r/fluid/swirl）逐像素计算：顶部深黑斑块、雾蓝高光、
//     暗角与光带 fbm 扭曲全部还原（iOS 顶部近黑 = 黑色 mix + 暗角，非均匀底色）
//   - 连续单向漂移（t*0.25/0.42/0.65/0.7），无整屏明暗呼吸、无 ping-pong 往返
//   - 全屏幕分辨率单 pass 渲染（无低分辨率 FBO 放大，无插值波纹；8bit 输出
//     由 iOS 同款逐像素 dither 抑制色带）
//   - 输出裸 RAW 数值（早期 1.85× 曝光校准实测放大斑块对比导致波纹更明显，
//     已撤回，待 iPhone 真机截图逐像素拟合后再定补偿曲线）
//   - fp32 哈希与 iPhone GPU 同精度；时钟复刻 HarnessBackgroundAnimationClock：
//     shaderTime = fmod(appleReferenceDateWallClock - pausedDuration, 4096)
// 暂停期间时钟冻结、恢复后接着走，与 iOS 同一时刻呈现一致的流体相位。
#include "napi/native_api.h"
// hilog：app 类型日志 domain 必须在 [0x0,0xFFFF]（超出被 hilogd 静默丢弃）
#undef LOG_DOMAIN
#undef LOG_TAG
#define LOG_DOMAIN 0x0090
#define LOG_TAG "harness_bg"
#include "hilog/log.h"
#include <ace/xcomponent/native_interface_xcomponent.h>
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES3/gl3.h>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <thread>

namespace {

constexpr char kXComponentId[] = "harness_bg";
// 2001-01-01 00:00:00 UTC 距 Unix 纪元的秒数（iOS timeIntervalSinceReferenceDate 基准）
constexpr double kSecondsFromUnixToAppleReferenceDate = 978307200.0;
constexpr double kShaderTimeCycle = 4096.0;
constexpr double kTargetFrameInterval = 1.0 / 30.0;

OH_NativeXComponent* g_component = nullptr;
OH_NativeXComponent_Callback g_xcomponentCallback;

std::mutex g_surfaceMutex;
OHNativeWindow* g_window = nullptr;
std::thread g_renderThread;
std::atomic<bool> g_threadActive{false};

std::mutex g_clockMutex;
double g_pausedDuration = 0.0;
std::chrono::steady_clock::time_point g_pauseStart{};
std::atomic<bool> g_paused{false};
std::atomic<bool> g_tablet{false};

std::mutex g_statsMutex;
uint64_t g_frameCount = 0;
double g_lastFrameMs = 0.0;
double g_avgFrameMs = 0.0;
EGLint g_surfaceWidth = 0;
EGLint g_surfaceHeight = 0;

constexpr char kVertexShader[] = R"GLSL(#version 300 es
in vec2 aPos;
void main() {
    gl_Position = vec4(aPos, 0.0, 1.0);
}
)GLSL";

// HarnessBackground.metal harnessFluid 直译：
//  - position 改为左上原点（gl_FragCoord 翻转 y）
//  - half/float → float；saturate → clamp；pow(x, 2.0) → x*x（GLSL pow 负底数未定义）
//  - 反向 smoothstep(0.90, 0.18, x) → 1.0 - smoothstep(0.18, 0.90, x)（数学恒等，规避 GLSL 未定义行为）
constexpr char kFragmentShader[] = R"GLSL(#version 300 es
precision highp float;

uniform vec2 uSize;
uniform float uTime;
uniform float uTablet;
uniform float uOpenArcs;
uniform float uLavender;
out vec4 outColor;

float sq(float x) { return x * x; }
float sat1(float x) { return clamp(x, 0.0, 1.0); }

float harnessHash(vec2 p) {
    p = fract(p * vec2(123.34, 456.21));
    p += dot(p, p + 45.32);
    return fract(p.x * p.y);
}

float harnessNoise(vec2 p) {
    vec2 i = floor(p);
    vec2 f = fract(p);
    vec2 u = f * f * (3.0 - 2.0 * f);
    return mix(
        mix(harnessHash(i), harnessHash(i + vec2(1.0, 0.0)), u.x),
        mix(harnessHash(i + vec2(0.0, 1.0)), harnessHash(i + 1.0), u.x),
        u.y
    );
}

float harnessFBM(vec2 p) {
    float value = 0.0;
    float amplitude = 0.56;
    mat2 rotation = mat2(0.80, -0.60, 0.60, 0.80);
    for (int octave = 0; octave < 4; ++octave) {
        value += amplitude * harnessNoise(p);
        p = rotation * p * 2.03 + 17.17;
        amplitude *= 0.46;
    }
    return value;
}

// 手机光带：q/r 域扭曲的圆环（metal 原版，保留 fbm 扭曲）。
// iPhone 实机：Metal pow(负底数, 2.0)=NaN → exp(-NaN)=NaN → saturate(NaN)=0，
// 任一环有符号距离为负（环内侧）时整项之和归零。内环可见弧段全部落在外环
// 圆内，故 iPhone 从不显示内环（清晰圆环=波纹），仅剩外环外侧一条光带。
float harnessPhoneRibbons(vec2 uv, float aspect, float t, vec2 q, vec2 r) {
    vec2 warpedUV = vec2(uv.x * aspect, uv.y) + (q - 0.5) * 0.085 + (r - 0.5) * 0.045;
    vec2 waveCenterA = vec2(aspect * 0.58, 0.16);
    vec2 waveCenterB = vec2(aspect * -0.20, 0.13);
    float radiusA = length(warpedUV - waveCenterA);
    float radiusB = length(warpedUV - waveCenterB);
    float dA = (radiusA - (0.35 + 0.025 * sin(t * 1.5))) / 0.042;
    float dB = (radiusB - (0.83 + 0.020 * cos(t * 1.15))) / 0.065;
    if (dA < 0.0 || dB < 0.0) {
        return 0.0;
    }
    return sat1(exp(-dA * dA) * 0.78 + exp(-dB * dB) * 0.62);
}

// 平板光带：主光弧 + 下方宽光晕，均含 fbm distortion 扭曲（metal 原版）
float harnessPadRibbons(vec2 uv, vec2 safeSize, float t, vec2 distortion) {
    vec2 waveExtent = safeSize / min(safeSize.x, safeSize.y);
    vec2 warpedUV = uv * waveExtent + distortion;
    vec2 arcEntry = vec2(waveExtent.x * 0.04, 0.0);
    vec2 arcExit = waveExtent * vec2(1.0, 0.56);
    float centerX = max(waveExtent.x * 1.10,
        waveExtent.x * 0.52 + 0.14 * waveExtent.y * waveExtent.y / waveExtent.x);
    float entryDX = centerX - arcEntry.x;
    float exitDX = centerX - arcExit.x;
    float centerY = (arcExit.y * arcExit.y - entryDX * entryDX + exitDX * exitDX)
        / (2.0 * arcExit.y);
    vec2 waveCenter = vec2(centerX, centerY);
    float waveRadius = length(waveCenter - arcEntry) + 0.020 * sin(t * 1.5);
    float radius = length(warpedUV - waveCenter);
    float arcMask = 1.0 - smoothstep(0.65, 0.90, uv.y);
    float upperWidth = mix(0.070, 0.0875, smoothstep(0.02, 0.56, uv.y));
    float upperDistance = radius - waveRadius;

    vec2 outerEntry = waveExtent * vec2(-0.05, 1.02);
    vec2 outerExit = waveExtent * vec2(1.02, 0.80);
    float outerCenterX = -waveExtent.x * 0.18;
    float outerEntryDX = outerEntry.x - outerCenterX;
    float outerExitDX = outerExit.x - outerCenterX;
    float outerCenterY = (outerExitDX * outerExitDX - outerEntryDX * outerEntryDX
        + outerExit.y * outerExit.y - outerEntry.y * outerEntry.y)
        / (2.0 * (outerExit.y - outerEntry.y));
    vec2 outerCenter = vec2(outerCenterX, outerCenterY);
    float outerRadius = length(outerEntry - outerCenter) + 0.018 * cos(t * 1.15);
    float outerMask = smoothstep(0.38, 0.66, uv.y)
        * smoothstep(0.0, 0.12, warpedUV.y - outerCenterY);
    outerMask *= smoothstep(upperWidth * 2.0 + 0.02, upperWidth * 2.0 + 0.10,
        radius - waveRadius);
    float outerDistance = length(warpedUV - outerCenter) - outerRadius;
    // 同手机光带：复刻 Metal pow(负底数,2.0)→NaN→saturate→0，任一有符号距离
    // 为负（弧内侧）时整段光带归零，仅保留主光弧/外光晕的外侧。
    if (upperDistance < 0.0 || outerDistance < 0.0) {
        return 0.0;
    }
    float upperCore = exp(-sq(upperDistance / upperWidth));
    float upperBloom = exp(-sq(upperDistance / (upperWidth * 2.0)));
    float ribbonA = (upperCore * 0.55 + upperBloom * 0.45) * arcMask;
    float outerCore = exp(-sq(outerDistance / 0.105));
    float outerBloom = exp(-sq(outerDistance / 0.189));
    float ribbonB = (outerCore * 0.55 + outerBloom * 0.45) * outerMask;
    return sat1(ribbonA * 0.72 + ribbonB * 0.86);
}

void main() {
    vec2 position = vec2(gl_FragCoord.x, uSize.y - gl_FragCoord.y);
    vec2 safeSize = max(uSize, vec2(1.0));
    vec2 uv = position / safeSize;
    float aspect = safeSize.x / safeSize.y;
    float t = uTime * 0.075;

    // 宽屏扩展视野，同时按短边放大光带，保持圆弧形状与流动尺度。
    float sceneScale = mix(1.0, 1.6, smoothstep(0.65, 1.6, aspect));
    vec2 fieldUV = uTablet > 0.5
        ? (uv - 0.5) * vec2(aspect, 1.0) / sceneScale + vec2(0.30, 0.5)
        : vec2(uv.x * aspect, uv.y);
    vec2 p = fieldUV * 2.05 + vec2(-0.30, -0.08);
    vec2 q = vec2(
        harnessFBM(p * 0.62 + vec2(0.0, t)),
        harnessFBM(p * 0.62 + vec2(5.2, 1.3 - t))
    );
    vec2 r = vec2(
        harnessFBM(p * 0.72 + q * 0.62 + vec2(1.7, 3.1 + t * 0.7)),
        harnessFBM(p * 0.72 + q * 0.62 + vec2(9.2, 5.7 - t * 0.65))
    );
    float fluid = harnessFBM((p + q * 0.76 + r * 0.52) * 0.72 + t * 0.25);
    float swirl = harnessNoise(p * 1.25 + r * 2.1 - t * 0.42);

    vec3 black = vec3(0.002, 0.008, 0.018);
    vec3 deepBlue = vec3(0.102, 0.220, 0.439);
    vec3 oceanBlue = vec3(0.125, 0.290, 0.494);
    vec3 mistBlue = vec3(0.325, 0.553, 0.790);
    vec3 warmLight = vec3(0.933, 0.847, 0.667);

    vec3 color = mix(black, deepBlue, smoothstep(0.14, 0.63, fluid));
    color = mix(color, oceanBlue, smoothstep(0.42, 0.82, fluid + swirl * 0.18));
    color = mix(color, mistBlue, smoothstep(0.74, 0.98, swirl) * 0.18);

    vec2 distortion = (q - 0.5) * 0.085 + (r - 0.5) * 0.045;
    float ribbon = (uTablet > 0.5 || uOpenArcs > 0.5)
        ? harnessPadRibbons(uv, safeSize, t, distortion)
        : harnessPhoneRibbons(uv, aspect, t, q, r);
    color = mix(color, warmLight, ribbon * (0.48 + 0.24 * swirl));

    float glow = 1.0 - smoothstep(0.18, 0.90, length((uv - vec2(0.58, 0.32)) * vec2(0.82, 1.0)));
    color += deepBlue * glow * 0.22;

    float vignette = 1.0 - smoothstep(0.23, 0.95, length((uv - 0.5) * vec2(0.86, 1.0)));
    color *= 0.38 + 0.72 * vignette;
    color += (harnessHash(position + floor(uTime * 12.0)) - 0.5) * 0.010;

    if (uLavender > 0.5) {
        float luminance = dot(max(color, vec3(0.0)), vec3(0.2126, 0.7152, 0.0722));
        float tone = sat1(luminance / 0.50);
        color = uLavender > 1.5
            ? mix(vec3(0.20, 0.17, 0.24), vec3(0.34, 0.30, 0.37), tone)
            : mix(vec3(0.79, 0.70, 0.89), vec3(0.99, 0.97, 1.0), tone);
    }
    // 输出裸 RAW metal 数值（逐行忠实 harnessFluid）；1.85× 曝光校准已实测
    // 错误（把斑块对比放大 1.85 倍导致波纹更明显）并撤回，待 iPhone 真机
    // 截图逐像素拟合后再定补偿曲线。
    outColor = vec4(max(color, vec3(0.0)), 1.0);
}
)GLSL";

// 全屏幕分辨率单 pass 直渲：无低分辨率 FBO 放大（无插值波纹/等高线），
// fbm 空间斑块与暗部层次按 iOS 原生质感呈现；dither 已并入流体着色器。

double WallSecondsSinceAppleReferenceDate()
{
    const auto now = std::chrono::system_clock::now();
    const double unixSeconds = std::chrono::duration<double>(now.time_since_epoch()).count();
    return unixSeconds + kSecondsFromUnixToAppleReferenceDate;
}

// iOS HarnessBackgroundAnimationClock.elapsed(at:)：暂停期间时钟冻结，恢复后接着走。
double EffectiveShaderClock()
{
    std::lock_guard<std::mutex> clockLock(g_clockMutex);
    double pausedTotal = g_pausedDuration;
    if (g_paused.load()) {
        pausedTotal += std::chrono::duration<double>(std::chrono::steady_clock::now() - g_pauseStart).count();
    }
    return WallSecondsSinceAppleReferenceDate() - pausedTotal;
}

GLuint CompileShader(GLenum type, const char* source)
{
    GLuint shader = glCreateShader(type);
    if (shader == 0) {
        OH_LOG_ERROR(LOG_APP, "harness_bg glCreateShader failed");
        return 0;
    }
    glShaderSource(shader, 1, &source, nullptr);
    glCompileShader(shader);
    GLint compiled = 0;
    glGetShaderiv(shader, GL_COMPILE_STATUS, &compiled);
    if (compiled == GL_FALSE) {
        char log[1024] = {0};
        GLsizei length = 0;
        glGetShaderInfoLog(shader, sizeof(log) - 1, &length, log);
        OH_LOG_ERROR(LOG_APP, "harness_bg shader compile failed: %{public}s", log);
        glDeleteShader(shader);
        return 0;
    }
    return shader;
}

GLuint LinkProgram(GLuint vertexShader, GLuint fragmentShader)
{
    GLuint program = glCreateProgram();
    if (program == 0) {
        OH_LOG_ERROR(LOG_APP, "harness_bg glCreateProgram failed");
        return 0;
    }
    glAttachShader(program, vertexShader);
    glAttachShader(program, fragmentShader);
    glLinkProgram(program);
    GLint linked = 0;
    glGetProgramiv(program, GL_LINK_STATUS, &linked);
    if (linked == GL_FALSE) {
        char log[1024] = {0};
        GLsizei length = 0;
        glGetProgramInfoLog(program, sizeof(log) - 1, &length, log);
        OH_LOG_ERROR(LOG_APP, "harness_bg program link failed: %{public}s", log);
        glDeleteProgram(program);
        return 0;
    }
    return program;
}

void RenderLoop()
{
    OHNativeWindow* window = nullptr;
    {
        std::lock_guard<std::mutex> lock(g_surfaceMutex);
        window = g_window;
    }
    if (window == nullptr || !g_threadActive.load()) {
        return;
    }

    EGLDisplay display = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    if (display == EGL_NO_DISPLAY) {
        OH_LOG_ERROR(LOG_APP, "harness_bg eglGetDisplay failed");
        return;
    }
    if (!eglInitialize(display, nullptr, nullptr)) {
        OH_LOG_ERROR(LOG_APP, "harness_bg eglInitialize failed");
        return;
    }
    const EGLint configAttribs[] = {
        EGL_SURFACE_TYPE, EGL_WINDOW_BIT,
        EGL_RENDERABLE_TYPE, EGL_OPENGL_ES3_BIT,
        EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8,
        EGL_NONE
    };
    EGLConfig config = nullptr;
    EGLint numConfigs = 0;
    if (!eglChooseConfig(display, configAttribs, &config, 1, &numConfigs) || numConfigs < 1 || config == nullptr) {
        OH_LOG_ERROR(LOG_APP, "harness_bg eglChooseConfig failed");
        eglTerminate(display);
        return;
    }
    const EGLint contextAttribs[] = { EGL_CONTEXT_CLIENT_VERSION, 3, EGL_NONE };
    EGLContext context = eglCreateContext(display, config, EGL_NO_CONTEXT, contextAttribs);
    EGLSurface surface = eglCreateWindowSurface(display, config,
        reinterpret_cast<EGLNativeWindowType>(window), nullptr);
    if (context == EGL_NO_CONTEXT || surface == EGL_NO_SURFACE) {
        OH_LOG_ERROR(LOG_APP, "harness_bg EGL context/surface creation failed");
        if (context != EGL_NO_CONTEXT) {
            eglDestroyContext(display, context);
        }
        if (surface != EGL_NO_SURFACE) {
            eglDestroySurface(display, surface);
        }
        eglTerminate(display);
        return;
    }
    if (!eglMakeCurrent(display, surface, surface, context)) {
        OH_LOG_ERROR(LOG_APP, "harness_bg eglMakeCurrent failed");
        eglDestroySurface(display, surface);
        eglDestroyContext(display, context);
        eglTerminate(display);
        return;
    }
    eglSwapInterval(display, 1);

    const GLuint vertexShader = CompileShader(GL_VERTEX_SHADER, kVertexShader);
    const GLuint fluidFragmentShader = CompileShader(GL_FRAGMENT_SHADER, kFragmentShader);
    GLuint program = 0;
    if (vertexShader != 0 && fluidFragmentShader != 0) {
        program = LinkProgram(vertexShader, fluidFragmentShader);
    }
    glDeleteShader(vertexShader);
    glDeleteShader(fluidFragmentShader);
    if (program == 0) {
        eglMakeCurrent(display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
        eglDestroySurface(display, surface);
        eglDestroyContext(display, context);
        eglTerminate(display);
        return;
    }
    glUseProgram(program);

    // 覆盖全屏的大三角形（3 顶点，避免四边形双三角拼接缝）
    static const GLfloat vertices[] = { -1.0f, -1.0f, 3.0f, -1.0f, -1.0f, 3.0f };
    GLuint vbo = 0;
    glGenBuffers(1, &vbo);
    glBindBuffer(GL_ARRAY_BUFFER, vbo);
    glBufferData(GL_ARRAY_BUFFER, sizeof(vertices), vertices, GL_STATIC_DRAW);
    const GLint aPos = glGetAttribLocation(program, "aPos");

    const GLint uSize = glGetUniformLocation(program, "uSize");
    const GLint uTime = glGetUniformLocation(program, "uTime");
    const GLint uTablet = glGetUniformLocation(program, "uTablet");
    const GLint uOpenArcs = glGetUniformLocation(program, "uOpenArcs");
    const GLint uLavender = glGetUniformLocation(program, "uLavender");

    OH_LOG_INFO(LOG_APP, "harness_bg render loop started");

    double lastDrawClock = -1.0;
    while (g_threadActive.load()) {
        if (g_paused.load()) {
            lastDrawClock = -1.0;
            std::this_thread::sleep_for(std::chrono::milliseconds(8));
            continue;
        }
        const double clockNow = EffectiveShaderClock();
        if (lastDrawClock >= 0.0 && clockNow - lastDrawClock < kTargetFrameInterval) {
            std::this_thread::sleep_for(std::chrono::milliseconds(2));
            continue;
        }
        const auto frameStart = std::chrono::steady_clock::now();

        EGLint width = 0;
        EGLint height = 0;
        eglQuerySurface(display, surface, EGL_WIDTH, &width);
        eglQuerySurface(display, surface, EGL_HEIGHT, &height);
        if (width <= 0 || height <= 0) {
            std::this_thread::sleep_for(std::chrono::milliseconds(8));
            continue;
        }
        const float timeValue = static_cast<float>(std::fmod(clockNow, kShaderTimeCycle));

        // 单 pass：忠实 harnessFluid 直渲屏幕（含 iOS 同款逐像素 dither）
        glViewport(0, 0, width, height);
        glUseProgram(program);
        if (aPos >= 0) {
            glEnableVertexAttribArray(static_cast<GLuint>(aPos));
            glVertexAttribPointer(static_cast<GLuint>(aPos), 2, GL_FLOAT, GL_FALSE, 0, nullptr);
        }
        glUniform2f(uSize, static_cast<float>(width), static_cast<float>(height));
        glUniform1f(uTime, timeValue);
        glUniform1f(uTablet, g_tablet.load() ? 1.0f : 0.0f);
        glUniform1f(uOpenArcs, 0.0f);
        glUniform1f(uLavender, 0.0f);
        glClear(GL_COLOR_BUFFER_BIT);
        glDrawArrays(GL_TRIANGLES, 0, 3);
        eglSwapBuffers(display, surface);
        lastDrawClock = clockNow;

        const double frameMs = std::chrono::duration<double, std::milli>(
            std::chrono::steady_clock::now() - frameStart).count();
        std::lock_guard<std::mutex> lock(g_statsMutex);
        g_frameCount += 1;
        g_lastFrameMs = frameMs;
        g_avgFrameMs = g_avgFrameMs <= 0.0 ? frameMs : g_avgFrameMs * 0.9 + frameMs * 0.1;
        g_surfaceWidth = width;
        g_surfaceHeight = height;
        if (g_frameCount % 600 == 0) {
            OH_LOG_INFO(LOG_APP,
                "harness_bg frames=%{public}llu size=%{public}d*%{public}d avgCs=%{public}d phase=%{public}d",
                static_cast<unsigned long long>(g_frameCount), width, height,
                static_cast<int>(g_avgFrameMs * 100.0), static_cast<int>(timeValue * 10.0));
        }
    }

    glDeleteBuffers(1, &vbo);
    glDeleteProgram(program);
    eglMakeCurrent(display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
    eglDestroySurface(display, surface);
    eglDestroyContext(display, context);
    eglTerminate(display);
    OH_LOG_INFO(LOG_APP, "harness_bg render loop stopped");
}

void OnSurfaceCreated(OH_NativeXComponent* component, void* window)
{
    (void)component;
    OH_LOG_INFO(LOG_APP, "harness_bg surface created");
    std::lock_guard<std::mutex> lock(g_surfaceMutex);
    if (g_threadActive.load()) {
        return;
    }
    if (g_renderThread.joinable()) {
        g_renderThread.join();
    }
    g_window = static_cast<OHNativeWindow*>(window);
    g_threadActive.store(true);
    try {
        g_renderThread = std::thread(RenderLoop);
    } catch (...) {
        g_threadActive.store(false);
        g_window = nullptr;
        OH_LOG_ERROR(LOG_APP, "harness_bg render thread spawn failed");
    }
}

void OnSurfaceChanged(OH_NativeXComponent* component, void* window)
{
    (void)component;
    (void)window;
}

void OnSurfaceDestroyed(OH_NativeXComponent* component, void* window)
{
    (void)component;
    (void)window;
    OH_LOG_INFO(LOG_APP, "harness_bg surface destroyed");
    g_threadActive.store(false);
    if (g_renderThread.joinable()) {
        g_renderThread.join();
    }
    std::lock_guard<std::mutex> lock(g_surfaceMutex);
    g_window = nullptr;
}

napi_value SetFluidPaused(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc < 1) {
        napi_throw_type_error(env, nullptr, "setFluidPaused requires a boolean");
        return nullptr;
    }
    bool paused = false;
    if (napi_get_value_bool(env, args[0], &paused) != napi_ok) {
        napi_throw_type_error(env, nullptr, "setFluidPaused requires a boolean");
        return nullptr;
    }
    {
        std::lock_guard<std::mutex> clockLock(g_clockMutex);
        const bool was = g_paused.load();
        if (paused != was) {
            g_paused.store(paused);
            if (paused) {
                g_pauseStart = std::chrono::steady_clock::now();
            } else {
                g_pausedDuration += std::chrono::duration<double>(
                    std::chrono::steady_clock::now() - g_pauseStart).count();
            }
        }
    }
    return nullptr;
}

napi_value SetFluidTablet(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc < 1) {
        napi_throw_type_error(env, nullptr, "setFluidTablet requires a boolean");
        return nullptr;
    }
    bool tablet = false;
    if (napi_get_value_bool(env, args[0], &tablet) != napi_ok) {
        napi_throw_type_error(env, nullptr, "setFluidTablet requires a boolean");
        return nullptr;
    }
    g_tablet.store(tablet);
    return nullptr;
}

napi_value GetFluidStatus(napi_env env, napi_callback_info info)
{
    (void)info;
    uint64_t frames = 0;
    EGLint width = 0;
    EGLint height = 0;
    double avgMs = 0.0;
    {
        std::lock_guard<std::mutex> lock(g_statsMutex);
        frames = g_frameCount;
        width = g_surfaceWidth;
        height = g_surfaceHeight;
        avgMs = g_avgFrameMs;
    }
    char buffer[160] = {0};
    std::snprintf(buffer, sizeof(buffer), "active=%d paused=%d size=%dx%d frames=%llu avgMs=%.2f",
        g_threadActive.load() ? 1 : 0, g_paused.load() ? 1 : 0, width, height,
        static_cast<unsigned long long>(frames), avgMs);
    napi_value result = nullptr;
    napi_create_string_utf8(env, buffer, NAPI_AUTO_LENGTH, &result);
    return result;
}

} // namespace

EXTERN_C_START
static napi_value Init(napi_env env, napi_value exports)
{
    OH_LOG_INFO(LOG_APP, "harness_bg Init enter");
    napi_value exportedInstance = nullptr;
    if (napi_get_named_property(env, exports, OH_NATIVE_XCOMPONENT_OBJ, &exportedInstance) != napi_ok
        || exportedInstance == nullptr) {
        OH_LOG_INFO(LOG_APP, "harness_bg Init: no OH_NATIVE_XCOMPONENT_OBJ in exports");
    } else {
        OH_NativeXComponent* xcomponent = nullptr;
        if (napi_unwrap(env, exportedInstance, reinterpret_cast<void**>(&xcomponent)) != napi_ok
            || xcomponent == nullptr) {
            // 首次 Init 来自 ArkTS import 路径，exports 里是 JS 包装对象而非原生 XComponent，属预期
            OH_LOG_INFO(LOG_APP, "harness_bg Init: import path without native XComponent");
        } else {
            char id[OH_XCOMPONENT_ID_LEN_MAX + 1] = {0};
            uint64_t idSize = OH_XCOMPONENT_ID_LEN_MAX + 1;
            if (OH_NativeXComponent_GetXComponentId(xcomponent, id, &idSize) != 0) {
                OH_LOG_ERROR(LOG_APP, "harness_bg Init: GetXComponentId failed");
            } else if (std::strcmp(id, kXComponentId) != 0) {
                OH_LOG_ERROR(LOG_APP, "harness_bg Init: id mismatch got=%{public}s", id);
            } else {
                g_component = xcomponent;
                g_xcomponentCallback.OnSurfaceCreated = OnSurfaceCreated;
                g_xcomponentCallback.OnSurfaceChanged = OnSurfaceChanged;
                g_xcomponentCallback.OnSurfaceDestroyed = OnSurfaceDestroyed;
                g_xcomponentCallback.DispatchTouchEvent = nullptr;
                OH_NativeXComponent_RegisterCallback(g_component, &g_xcomponentCallback);
                OH_LOG_INFO(LOG_APP, "harness_bg XComponent callback registered (id=%{public}s)", id);
            }
        }
    }
    napi_property_descriptor descriptors[] = {
        {"setFluidPaused", nullptr, SetFluidPaused, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setFluidTablet", nullptr, SetFluidTablet, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getFluidStatus", nullptr, GetFluidStatus, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    napi_define_properties(env, exports, sizeof(descriptors) / sizeof(descriptors[0]), descriptors);
    return exports;
}
EXTERN_C_END

static napi_module g_harnessModule = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = Init,
    .nm_modname = "harness_bg",
    .nm_priv = nullptr,
    .reserved = {0},
};

extern "C" __attribute__((constructor)) void RegisterHarnessBgModule(void)
{
    napi_module_register(&g_harnessModule);
}


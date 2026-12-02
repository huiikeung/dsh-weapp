// Harness 深海背景：XComponent(surface) + EGL/GLES3 实时渲染。
//
// 2026-12 最终形态：与 iOS HarnessBackground.metal 同一套「域扭曲 FBM 流体场」
// （q 扭曲 p、r 再扭曲 q）+ 矢量光弧，颜色本身在屏幕上流动。
//   · 全分辨率逐像素计算（曾试过 1/3 离屏 + 双线性放大降耗，但大尺度平滑场
//     放大后会出现明显的菱形块面，像碎冰，与 iOS 差距明显，故放弃）；
//   · 两段解析渐变光带叠加在上层，整体随相位轻微呼吸；
//   · 中途曾改成「静态网格 + 整屏明暗呼吸」（对齐 Android OceanMeshBackground），
//     但顶点色是常量、只有位置在漂移，观感就是整屏一起深浅、看不到颜色流动，
//     与 iOS 差距明显，因此回到流体场方案。
//
// 时钟语义保持不变：延续 HarnessBackgroundAnimationClock（暂停期间冻结，
// 恢复后接着走），暂停/前后台/省电逻辑由 ArkTS 侧控制 setFluidPaused。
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
// 调试开关：跳过光弧 pass，只留流体底色（排查「水块」来源时用）
std::atomic<bool> g_debugNoRibbon{false};

std::mutex g_statsMutex;
uint64_t g_frameCount = 0;
double g_lastFrameMs = 0.0;
double g_avgFrameMs = 0.0;
EGLint g_surfaceWidth = 0;
EGLint g_surfaceHeight = 0;

// ── 着色器 ──────────────────────────────────────────────────────────────
// 2026-12 二次改版：从「静态网格 + 整屏呼吸」改成 iOS HarnessBackground.metal
// 的域扭曲 FBM 流体场。网格方案的顶点色是常量，只有顶点位置在漂移，观感就是
// 整屏一起深浅，没有颜色在屏幕上流动；iOS 之所以「颜色会走」，是因为它用 FBM
// 反复扭曲采样坐标（q 扭曲 p、r 再扭曲 q），色带形状每帧都在变形。
//
// 代价：这套每像素约 20 次 value-noise。直接全分辨率跑会吃掉大半帧预算，
// 因此先渲到 1/3 分辨率的离屏纹理，再双线性放大到全屏——流体场本身是低频的，
// 1/3 采样放大几乎无损，同时把「大色块在 8bit 下出台阶」一并解决
// （放大走 GPU 高精度插值，抖动放在全分辨率那一趟做）。

constexpr char kFluidFragmentShader[] = R"GLSL(#version 300 es
precision highp float;
uniform float uTime;
uniform vec2 uSize;
uniform float uTablet;
out vec4 outColor;

float harnessHash(vec2 p) {
    p = fract(p * vec2(123.34, 456.21));
    p += dot(p, p + 45.32);
    return fract(p.x * p.y);
}

float harnessNoise(vec2 p) {
    vec2 i = floor(p);
    vec2 f = fract(p);
    // 五次插值（quintic fade）：三次插值在格点处二阶导不连续，
    // 大面积暗底上会露出「一个个格子的边缘」，这正是残留的块感来源。
    // 五次插值 C2 连续，格点边界在视觉上完全消失。
    vec2 u = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
    return mix(mix(harnessHash(i), harnessHash(i + vec2(1.0, 0.0)), u.x),
               mix(harnessHash(i + vec2(0.0, 1.0)), harnessHash(i + 1.0), u.x), u.y);
}

// 4 个八度，参数与 iOS harnessFBM 完全一致（旋转矩阵、频率 2.03、衰减 0.46）
float harnessFbm(vec2 p) {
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

void main() {
    vec2 uv = gl_FragCoord.xy / max(uSize, vec2(1.0));
    uv.y = 1.0 - uv.y;
    float aspect = uSize.x / max(uSize.y, 1.0);
    float t = uTime * 0.075;

    // 以下公式与 iOS HarnessBackground.metal 的 harnessFluid 逐项一致。
    // 关键点：这套参数渲染出来**非常暗且极平滑**（整屏均值约 6/15/31），
    // 屏幕上看不到任何「水块」，随时间明暗变化来自流体场自身的缓慢演化
    // （40 秒约 20%）——这正是 iOS 首页那个「天色慢慢变深又亮起来」的来源。
    // 之前把空间频率、色阶过渡、整体亮度都调高过，才出现明显流动的水纹，已全部还原。
    float sceneScale = mix(1.0, 1.6, smoothstep(0.65, 1.6, aspect));
    vec2 fieldUV = uTablet > 0.5
        ? (uv - 0.5) * vec2(aspect, 1.0) / sceneScale + vec2(0.30, 0.5)
        : vec2(uv.x * aspect, uv.y);
    // 空间频率再降一半（iOS 原版 2.05，这里 1.10）：结构尺度大于半个屏幕，
    // 屏幕内不会再出现「一块一块」的独立斑块，只剩一个横跨全屏的柔和明暗过渡。
    vec2 p = fieldUV * 1.10 + vec2(-0.18, -0.04);

    // 两级域扭曲：q 用流体自身扭曲采样坐标，r 再用 q 扭曲一次
    vec2 q = vec2(harnessFbm(p * 0.62 + vec2(0.0, t)),
                  harnessFbm(p * 0.62 + vec2(5.2, 1.3 - t)));
    vec2 r = vec2(harnessFbm(p * 0.72 + q * 0.62 + vec2(1.7, 3.1 + t * 0.7)),
                  harnessFbm(p * 0.72 + q * 0.62 + vec2(9.2, 5.7 - t * 0.65)));
    float fluid = harnessFbm((p + q * 0.76 + r * 0.52) * 0.72 + t * 0.25);
    float swirl = harnessNoise(p * 1.25 + r * 2.1 - t * 0.42);

    // ── 深海单色底 + 流体只驱动明暗 ──
    // 原版 iOS 用 black→deepBlue→oceanBlue→mistBlue 四档色阶，大面积下水体会出现
    // 可辨认的「色块」边界（屏幕上像有水流过）。这里改成同一色相只做明暗起伏：
    // 结构完全一样、仍然在动，但看不出块与块的边界，只剩柔和的明暗。
    vec3 navy = vec3(0.039, 0.098, 0.180);
    float shade = smoothstep(0.22, 0.86, fluid);
    // 空间明暗动态范围收窄到 ±20%：结构还在、还在动，但落不到「看得出块」的对比度上。
    // 整屏的显著明暗变化交给下面的 breathe，不再靠局部对比撑。
    vec3 color = mix(navy * 0.90, navy * 1.12, shade);
    // 亮处偏一点冷蓝，暗处偏墨，保留一点点颜色倾向（很轻，不会成块）
    color += vec3(0.0, 0.006, 0.016) * shade * (0.6 + 0.4 * swirl);

    float glow = smoothstep(0.90, 0.18, length((uv - vec2(0.58, 0.32)) * vec2(0.82, 1.0)));
    color += navy * glow * 0.30;

    float vignette = smoothstep(0.95, 0.23, length((uv - vec2(0.5)) * vec2(0.86, 1.0)));
    color *= 0.42 + 0.68 * vignette;

    // ── 整屏明暗循环（~130 秒一轮）──
    // 幅度按 iOS 原版实测：把 harnessFluid 原公式逐项算出来，整屏平均绿通道
    // 在 11.7 ~ 38.9 之间往复（起伏 133%，接近 3 倍亮度差），周期约 140 秒。
    // iOS 没有显式呼吸项，这个幅度来自流体场自身演化；这里用显式周期复刻同样的量级。
    float breathe = 0.5 + 0.5 * sin(uTime * 0.0483 + 0.4);
    color *= 0.48 + 1.16 * breathe;
    // 加性项：最暗那一端不至于压成纯黑，能看到「暗下去」而不是「没了」
    color += vec3(0.004, 0.011, 0.022) * breathe;

    // 逐像素 dither：色彩过渡由 FBM 连续计算，但 8bit 输出上大面积渐变仍会出台阶
    float dither = (harnessHash(gl_FragCoord.xy) - 0.5) * (1.6 / 255.0);
    outColor = vec4(max(color + dither, vec3(0.0)), 1.0);
}
)GLSL";




constexpr char kRibbonVertexShader[] = R"GLSL(#version 300 es
in vec2 aPos;
void main() {
    gl_Position = vec4(aPos, 0.0, 1.0);
}
)GLSL";

// 光弧：Android OceanRibbon 的解析版（中心等亮平台 + 外缘 smoothstep 羽化），
// 参数取自 phonePrimaryRibbon / phoneBottomRibbon 与 tablet 两组，整体做 ±1.2% 呼吸。
constexpr char kRibbonFragmentShader[] = R"GLSL(#version 300 es
precision highp float;
uniform vec2 uSize;
uniform float uTime;
uniform float uTablet;
out vec4 outColor;

float harnessHash(vec2 p) {
    p = fract(p * vec2(123.34, 456.21));
    p += dot(p, p + 45.32);
    return fract(p.x * p.y);
}

float smoothStep01(float v) {
    float t = clamp(v, 0.0, 1.0);
    return t * t * (3.0 - 2.0 * t);
}

// startY/slope/curvature/width 与 Android OceanRibbonStyle 同义
float bandAlpha(vec2 uv, float startY, float slope, float curvature, float width) {
    float x = uv.x;
    float centerY = startY + slope * x + curvature * x * x;
    float w = width * (1.0 - 0.45 * smoothStep01((x - 0.35) / 0.65));
    float band = (uv.y - centerY) / max(w, 1e-4);
    return smoothStep01((0.5 - abs(band)) / 0.375);
}

void main() {
    vec2 uv = gl_FragCoord.xy / max(uSize, vec2(1.0));
    uv.y = 1.0 - uv.y;
    // 呼吸位移：整层上下 ±1.2%（Android graphicsLayer translationY 同款）
    uv.y -= sin(uTime * 0.075) * 0.012;

    float primary;
    float bottom;
    vec3 primaryColor = vec3(0.933, 0.847, 0.667);  // iOS warmLight #EED8AA
    vec3 bottomColor = vec3(0.784, 0.776, 0.714);   // #C8C6B6
    float primaryAlpha = 0.34;
    float bottomAlpha = 0.20;
    if (uTablet > 0.5) {
        primary = bandAlpha(uv, 0.015, 1.10, -0.53, 0.44);
        bottom = bandAlpha(uv, 0.99, 0.03, -0.07, 0.36);
        primaryColor = vec3(0.384, 0.467, 0.522);   // #627785
        primaryAlpha = 0.94;
    } else {
        primary = bandAlpha(uv, 0.28, 0.50, -0.30, 0.28);
        bottom = bandAlpha(uv, 0.99, -0.03, -0.17, 0.40);
    }

    float a = primary * primaryAlpha;
    vec3 color = primaryColor;
    float bAlpha = bottom * bottomAlpha;
    if (bAlpha > 0.0001) {
        color = mix(color, bottomColor, bAlpha / max(a + bAlpha, 1e-4));
        a = a + bAlpha - a * bAlpha;
    }
    float breathe = 0.5 + 0.5 * sin(uTime * 0.1047);
    a = clamp(a * (0.86 + 0.20 * breathe), 0.0, 1.0);
    float dither = (harnessHash(gl_FragCoord.xy + 17.0) - 0.5) * (1.2 / 255.0);
    outColor = vec4(max(color + dither, vec3(0.0)), a);
}
)GLSL";

double WallSecondsSinceAppleReferenceDate()
{
    const auto now = std::chrono::system_clock::now();
    const double unixSeconds = std::chrono::duration<double>(now.time_since_epoch()).count();
    return unixSeconds + kSecondsFromUnixToAppleReferenceDate;
}

// iOS HarnessBackgroundAnimationClock.elapsed(at:)：暂停期间时钟冻结，恢复后接着走。
double EffectiveShaderClock()
{
    std::lock_guard<std::mutex> lock(g_clockMutex);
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
        return 0;
    }
    glAttachShader(program, vertexShader);
    glAttachShader(program, fragmentShader);
    glLinkProgram(program);
    GLint linked = 0;
    glGetProgramiv(program, GL_LINK_STATUS, &linked);
    glDeleteShader(vertexShader);
    glDeleteShader(fragmentShader);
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

GLuint BuildProgram(const char* vertexSource, const char* fragmentSource)
{
    const GLuint vertexShader = CompileShader(GL_VERTEX_SHADER, vertexSource);
    if (vertexShader == 0) {
        return 0;
    }
    const GLuint fragmentShader = CompileShader(GL_FRAGMENT_SHADER, fragmentSource);
    if (fragmentShader == 0) {
        glDeleteShader(vertexShader);
        return 0;
    }
    return LinkProgram(vertexShader, fragmentShader);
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

    const GLuint fluidProgram = BuildProgram(kRibbonVertexShader, kFluidFragmentShader);
    const GLuint ribbonProgram = BuildProgram(kRibbonVertexShader, kRibbonFragmentShader);
    if (fluidProgram == 0 || ribbonProgram == 0) {
        OH_LOG_ERROR(LOG_APP, "harness_bg program build failed");
        if (fluidProgram != 0) {
            glDeleteProgram(fluidProgram);
        }
        if (ribbonProgram != 0) {
            glDeleteProgram(ribbonProgram);
        }
        eglMakeCurrent(display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
        eglDestroySurface(display, surface);
        eglDestroyContext(display, context);
        eglTerminate(display);
        return;
    }

    // 全屏大三角形：流体/光弧共用（3 顶点，避免四边形拼缝）
    static const GLfloat kFullscreen[] = { -1.0f, -1.0f, 3.0f, -1.0f, -1.0f, 3.0f };
    GLuint fullscreenVbo = 0;
    glGenBuffers(1, &fullscreenVbo);
    glBindBuffer(GL_ARRAY_BUFFER, fullscreenVbo);
    glBufferData(GL_ARRAY_BUFFER, sizeof(kFullscreen), kFullscreen, GL_STATIC_DRAW);
    const GLint fluidPos = glGetAttribLocation(fluidProgram, "aPos");
    const GLint ribbonPos = glGetAttribLocation(ribbonProgram, "aPos");

    const GLint uFluidTime = glGetUniformLocation(fluidProgram, "uTime");
    const GLint uFluidSize = glGetUniformLocation(fluidProgram, "uSize");
    const GLint uFluidTablet = glGetUniformLocation(fluidProgram, "uTablet");
    const GLint uRibbonSize = glGetUniformLocation(ribbonProgram, "uSize");
    const GLint uRibbonTime = glGetUniformLocation(ribbonProgram, "uTime");
    const GLint uRibbonTablet = glGetUniformLocation(ribbonProgram, "uTablet");

    OH_LOG_INFO(LOG_APP, "harness_bg render loop started (fluid mode)");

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
        lastDrawClock = clockNow;

        glViewport(0, 0, width, height);
        glClearColor(0.006f, 0.031f, 0.070f, 1.0f);
        // ① 流体场（域扭曲 FBM）：全分辨率直接渲染
        //    曾经改成渲染到 1/3 离屏纹理再双线性放大，结果双线性放大在大尺度平滑场
        //    上出现明显的菱形块面（像碎冰），iOS 没有这种结构，因此改回全分辨率。
        glUseProgram(fluidProgram);
        glBindBuffer(GL_ARRAY_BUFFER, fullscreenVbo);
        if (fluidPos >= 0) {
            glEnableVertexAttribArray(static_cast<GLuint>(fluidPos));
            glVertexAttribPointer(static_cast<GLuint>(fluidPos), 2, GL_FLOAT, GL_FALSE, 0, nullptr);
        }
        glUniform1f(uFluidTime, timeValue);
        glUniform2f(uFluidSize, static_cast<float>(width), static_cast<float>(height));
        glUniform1f(uFluidTablet, g_tablet.load() ? 1.0f : 0.0f);
        glDrawArrays(GL_TRIANGLES, 0, 3);
        if (fluidPos >= 0) {
            glDisableVertexAttribArray(static_cast<GLuint>(fluidPos));
        }

        // ③ 光弧（alpha 混合叠加在流体底色上）
        glEnable(GL_BLEND);
        glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);
        glUseProgram(ribbonProgram);
        glBindBuffer(GL_ARRAY_BUFFER, fullscreenVbo);
        if (ribbonPos >= 0) {
            glEnableVertexAttribArray(static_cast<GLuint>(ribbonPos));
            glVertexAttribPointer(static_cast<GLuint>(ribbonPos), 2, GL_FLOAT, GL_FALSE, 0, nullptr);
        }
        glUniform2f(uRibbonSize, static_cast<float>(width), static_cast<float>(height));
        glUniform1f(uRibbonTime, timeValue);
        glUniform1f(uRibbonTablet, g_tablet.load() ? 1.0f : 0.0f);
        if (g_debugNoRibbon.load()) {
            // 调试：只留流体层，用来确认「水块」到底来自哪一层
        } else {
            glDrawArrays(GL_TRIANGLES, 0, 3);
        }
        if (ribbonPos >= 0) {
            glDisableVertexAttribArray(static_cast<GLuint>(ribbonPos));
        }
        glDisable(GL_BLEND);

        eglSwapBuffers(display, surface);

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

    glDeleteBuffers(1, &fullscreenVbo);
    glDeleteProgram(fluidProgram);
    glDeleteProgram(ribbonProgram);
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

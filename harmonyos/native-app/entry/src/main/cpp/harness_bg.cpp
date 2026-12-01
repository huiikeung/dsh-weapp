// Harness 深海背景：XComponent(surface) + EGL/GLES3 实时渲染。
//
// 2026-12 改版：放弃「逐像素 value-noise FBM」方案，改为与 Android
// OceanMeshBackground 相同的做法——纯几何网格 + 矢量光弧：
//   · 5×5 控制点网格（顶点色插值），只让内部控制点随时间轻微漂移；
//   · 两段解析渐变光带（中心平台 + 外缘羽化），整体随相位轻微上下呼吸；
//   · 8bit 输出仍加逐像素 dither，抑制大面积渐变的色阶台阶。
//
// 之所以换掉 FBM：iOS 端用半精度浮点 render target，低对比渐变不会出现台阶；
// 鸿蒙这里是 RGBA8，逐像素值噪声的大色块在 8bit 下会呈现明显的「块状层次」，
// 且全屏噪声每帧 ~14ms。网格方案色彩过渡由 GPU 顶点插值完成，观感平滑、
// 帧耗时降到 1-2ms，与 Android 端一致。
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

std::mutex g_statsMutex;
uint64_t g_frameCount = 0;
double g_lastFrameMs = 0.0;
double g_avgFrameMs = 0.0;
EGLint g_surfaceWidth = 0;
EGLint g_surfaceHeight = 0;

// ── 网格 ────────────────────────────────────────────────────────────────
// 5×5 控制点 = 4×4 个四边形单元，与 Android MeshGradientPainter(rows=4, columns=4) 对齐
constexpr int kMeshCols = 5;
constexpr int kMeshRows = 5;
constexpr int kMeshCells = (kMeshCols - 1) * (kMeshRows - 1);
constexpr int kMeshVertices = kMeshCells * 6;

struct Rgb {
    float r;
    float g;
    float b;
};

// Android oceanMeshColors 同款（手机）
constexpr Rgb kPhoneMesh[kMeshCols * kMeshRows] = {
    {0x04 / 255.0f, 0x10 / 255.0f, 0x20 / 255.0f}, {0x06 / 255.0f, 0x1A / 255.0f, 0x34 / 255.0f},
    {0x08 / 255.0f, 0x23 / 255.0f, 0x44 / 255.0f}, {0x06 / 255.0f, 0x1D / 255.0f, 0x38 / 255.0f},
    {0x04 / 255.0f, 0x13 / 255.0f, 0x29 / 255.0f},
    {0x03 / 255.0f, 0x0A / 255.0f, 0x13 / 255.0f}, {0x06 / 255.0f, 0x15 / 255.0f, 0x2A / 255.0f},
    {0x08 / 255.0f, 0x23 / 255.0f, 0x44 / 255.0f}, {0x08 / 255.0f, 0x2A / 255.0f, 0x50 / 255.0f},
    {0x06 / 255.0f, 0x20 / 255.0f, 0x3C / 255.0f},
    {0x02 / 255.0f, 0x07 / 255.0f, 0x0D / 255.0f}, {0x03 / 255.0f, 0x0C / 255.0f, 0x18 / 255.0f},
    {0x04 / 255.0f, 0x12 / 255.0f, 0x27 / 255.0f}, {0x06 / 255.0f, 0x1D / 255.0f, 0x3A / 255.0f},
    {0x08 / 255.0f, 0x27 / 255.0f, 0x4A / 255.0f},
    {0x01 / 255.0f, 0x05 / 255.0f, 0x08 / 255.0f}, {0x02 / 255.0f, 0x07 / 255.0f, 0x0D / 255.0f},
    {0x03 / 255.0f, 0x0D / 255.0f, 0x1A / 255.0f}, {0x07 / 255.0f, 0x16 / 255.0f, 0x2B / 255.0f},
    {0x0A / 255.0f, 0x20 / 255.0f, 0x38 / 255.0f},
    {0x08 / 255.0f, 0x09 / 255.0f, 0x09 / 255.0f}, {0x0B / 255.0f, 0x0E / 255.0f, 0x10 / 255.0f},
    {0x0B / 255.0f, 0x16 / 255.0f, 0x21 / 255.0f}, {0x0A / 255.0f, 0x1C / 255.0f, 0x30 / 255.0f},
    {0x07 / 255.0f, 0x21 / 255.0f, 0x3B / 255.0f},
};

// Android oceanTabletMeshColors 同款（平板/大窗口）
constexpr Rgb kTabletMesh[kMeshCols * kMeshRows] = {
    {0x09 / 255.0f, 0x23 / 255.0f, 0x3D / 255.0f}, {0x0D / 255.0f, 0x3F / 255.0f, 0x72 / 255.0f},
    {0x0D / 255.0f, 0x44 / 255.0f, 0x7B / 255.0f}, {0x0B / 255.0f, 0x3B / 255.0f, 0x6D / 255.0f},
    {0x08 / 255.0f, 0x2B / 255.0f, 0x50 / 255.0f},
    {0x0D / 255.0f, 0x3A / 255.0f, 0x64 / 255.0f}, {0x12 / 255.0f, 0x4B / 255.0f, 0x7F / 255.0f},
    {0x12 / 255.0f, 0x4D / 255.0f, 0x84 / 255.0f}, {0x10 / 255.0f, 0x49 / 255.0f, 0x7F / 255.0f},
    {0x0B / 255.0f, 0x3E / 255.0f, 0x6F / 255.0f},
    {0x0B / 255.0f, 0x31 / 255.0f, 0x55 / 255.0f}, {0x10 / 255.0f, 0x43 / 255.0f, 0x71 / 255.0f},
    {0x12 / 255.0f, 0x47 / 255.0f, 0x7A / 255.0f}, {0x14 / 255.0f, 0x47 / 255.0f, 0x74 / 255.0f},
    {0x10 / 255.0f, 0x37 / 255.0f, 0x5C / 255.0f},
    {0x07 / 255.0f, 0x1A / 255.0f, 0x30 / 255.0f}, {0x0B / 255.0f, 0x2B / 255.0f, 0x49 / 255.0f},
    {0x12 / 255.0f, 0x3B / 255.0f, 0x5F / 255.0f}, {0x17 / 255.0f, 0x3C / 255.0f, 0x5B / 255.0f},
    {0x18 / 255.0f, 0x35 / 255.0f, 0x46 / 255.0f},
    {0x09 / 255.0f, 0x15 / 255.0f, 0x21 / 255.0f}, {0x10 / 255.0f, 0x23 / 255.0f, 0x32 / 255.0f},
    {0x1B / 255.0f, 0x30 / 255.0f, 0x3A / 255.0f}, {0x24 / 255.0f, 0x3B / 255.0f, 0x43 / 255.0f},
    {0x11 / 255.0f, 0x2A / 255.0f, 0x3D / 255.0f},
};

struct MeshVertex {
    float x;
    float y;
    float r;
    float g;
    float b;
};

constexpr char kMeshVertexShader[] = R"GLSL(#version 300 es
in vec2 aPos;
in vec3 aColor;
out vec3 vColor;
void main() {
    gl_Position = vec4(aPos, 0.0, 1.0);
    vColor = aColor;
}
)GLSL";

constexpr char kMeshFragmentShader[] = R"GLSL(#version 300 es
precision highp float;
uniform float uTime;
uniform vec2 uSize;
in vec3 vColor;
out vec4 outColor;

float harnessHash(vec2 p) {
    p = fract(p * vec2(123.34, 456.21));
    p += dot(p, p + 45.32);
    return fract(p.x * p.y);
}

void main() {
    vec2 uv = gl_FragCoord.xy / max(uSize, vec2(1.0));
    uv.y = 1.0 - uv.y;

    // 整屏呼吸（~60s）：统一深浅，幅度用绝对色差（背景很暗时乘性变化看不出来）
    float breathe = 0.5 + 0.5 * sin(uTime * 0.1047);
    vec3 color = vColor * (0.86 + 0.30 * breathe);
    color += vec3(0.006, 0.016, 0.032) * breathe;

    // 色调缓慢循环（~150s）：在深海军蓝与偏暖的蓝紫之间来回
    float tint = 0.5 + 0.5 * sin(uTime * 0.0419 + 1.3);
    color = mix(color, color * 1.28 + vec3(0.014, 0.010, 0.024), tint * 0.55);

    // 一团很慢移动的柔光（~3 分钟绕一圈）：让「颜色在变」这件事肉眼可辨
    vec2 glowCenter = vec2(0.5 + 0.32 * sin(uTime * 0.031), 0.34 + 0.18 * cos(uTime * 0.023));
    float glow = 1.0 - smoothstep(0.0, 0.95, length((uv - glowCenter) * vec2(0.82, 1.0)));
    color += vec3(0.022, 0.048, 0.095) * glow * (0.45 + 0.55 * breathe);

    // 逐像素 dither：网格渐变在 8bit 输出上会有台阶，1 LSB 上下的抖动可以打散
    float dither = (harnessHash(gl_FragCoord.xy) - 0.5) * (1.2 / 255.0);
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

// 单个控制点：位置按 row/column 均分并给内部点加轻微漂移（外缘固定，避免露底）。
void FillMeshVertexAt(int row, int col, float driftTime, bool tablet, MeshVertex* out)
{
    const bool interior = row >= 1 && row <= 3 && col >= 1 && col <= 3;
    const float phase = row * 1.7f + col * 1.3f;
    const float x = col * 0.25f + (interior ? std::sin(driftTime + phase) * 0.055f : 0.0f);
    const float y = row * 0.25f + (interior ? std::cos(driftTime * 0.83f + phase) * 0.045f : 0.0f);
    const Rgb color = tablet ? kTabletMesh[row * kMeshCols + col] : kPhoneMesh[row * kMeshCols + col];
    out->x = x * 2.0f - 1.0f;
    out->y = 1.0f - y * 2.0f;
    out->r = color.r;
    out->g = color.g;
    out->b = color.b;
}

void BuildMeshVertices(MeshVertex* out, float driftTime, bool tablet)
{
    int write = 0;
    for (int row = 0; row < kMeshRows - 1; ++row) {
        for (int col = 0; col < kMeshCols - 1; ++col) {
            MeshVertex topLeft{};
            MeshVertex topRight{};
            MeshVertex bottomLeft{};
            MeshVertex bottomRight{};
            FillMeshVertexAt(row, col, driftTime, tablet, &topLeft);
            FillMeshVertexAt(row, col + 1, driftTime, tablet, &topRight);
            FillMeshVertexAt(row + 1, col, driftTime, tablet, &bottomLeft);
            FillMeshVertexAt(row + 1, col + 1, driftTime, tablet, &bottomRight);
            out[write++] = topLeft;
            out[write++] = topRight;
            out[write++] = bottomRight;
            out[write++] = topLeft;
            out[write++] = bottomRight;
            out[write++] = bottomLeft;
        }
    }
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

    const GLuint meshProgram = BuildProgram(kMeshVertexShader, kMeshFragmentShader);
    const GLuint ribbonProgram = BuildProgram(kRibbonVertexShader, kRibbonFragmentShader);
    if (meshProgram == 0 || ribbonProgram == 0) {
        OH_LOG_ERROR(LOG_APP, "harness_bg program build failed");
        if (meshProgram != 0) {
            glDeleteProgram(meshProgram);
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

    // 全屏大三角形：光弧 pass 用（3 顶点，避免四边形拼缝）
    static const GLfloat kFullscreen[] = { -1.0f, -1.0f, 3.0f, -1.0f, -1.0f, 3.0f };
    GLuint fullscreenVbo = 0;
    glGenBuffers(1, &fullscreenVbo);
    glBindBuffer(GL_ARRAY_BUFFER, fullscreenVbo);
    glBufferData(GL_ARRAY_BUFFER, sizeof(kFullscreen), kFullscreen, GL_STATIC_DRAW);
    const GLint ribbonPos = glGetAttribLocation(ribbonProgram, "aPos");

    // 网格 VBO：每帧 96 个顶点（位置 + 顶点色）
    GLuint meshVbo = 0;
    glGenBuffers(1, &meshVbo);
    glBindBuffer(GL_ARRAY_BUFFER, meshVbo);
    glBufferData(GL_ARRAY_BUFFER, sizeof(MeshVertex) * kMeshVertices, nullptr, GL_DYNAMIC_DRAW);
    const GLint meshPos = glGetAttribLocation(meshProgram, "aPos");
    const GLint meshColor = glGetAttribLocation(meshProgram, "aColor");

    MeshVertex meshVertices[kMeshVertices];
    const GLint uMeshTime = glGetUniformLocation(meshProgram, "uTime");
    const GLint uMeshSize = glGetUniformLocation(meshProgram, "uSize");
    const GLint uRibbonSize = glGetUniformLocation(ribbonProgram, "uSize");
    const GLint uRibbonTime = glGetUniformLocation(ribbonProgram, "uTime");
    const GLint uRibbonTablet = glGetUniformLocation(ribbonProgram, "uTablet");

    OH_LOG_INFO(LOG_APP, "harness_bg render loop started (mesh mode)");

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
        glClear(GL_COLOR_BUFFER_BIT);

        // ① 网格底色（顶点色插值，不写深度）
        BuildMeshVertices(meshVertices, timeValue * 0.10f, g_tablet.load());
        glUseProgram(meshProgram);
        glBindBuffer(GL_ARRAY_BUFFER, meshVbo);
        glBufferSubData(GL_ARRAY_BUFFER, 0, sizeof(meshVertices), meshVertices);
        if (meshPos >= 0) {
            glEnableVertexAttribArray(static_cast<GLuint>(meshPos));
            glVertexAttribPointer(static_cast<GLuint>(meshPos), 2, GL_FLOAT, GL_FALSE,
                sizeof(MeshVertex), reinterpret_cast<const void*>(0));
        }
        if (meshColor >= 0) {
            glEnableVertexAttribArray(static_cast<GLuint>(meshColor));
            glVertexAttribPointer(static_cast<GLuint>(meshColor), 3, GL_FLOAT, GL_FALSE,
                sizeof(MeshVertex), reinterpret_cast<const void*>(sizeof(float) * 2));
        }
        glUniform1f(uMeshTime, timeValue);
        glUniform2f(uMeshSize, static_cast<float>(width), static_cast<float>(height));
        glDrawArrays(GL_TRIANGLES, 0, kMeshVertices);
        if (meshPos >= 0) {
            glDisableVertexAttribArray(static_cast<GLuint>(meshPos));
        }
        if (meshColor >= 0) {
            glDisableVertexAttribArray(static_cast<GLuint>(meshColor));
        }

        // ② 光弧（alpha 混合叠加在网格上）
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
        glDrawArrays(GL_TRIANGLES, 0, 3);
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

    glDeleteBuffers(1, &meshVbo);
    glDeleteBuffers(1, &fullscreenVbo);
    glDeleteProgram(meshProgram);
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

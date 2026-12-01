#ifndef EASYTIER_OHOS_H
#define EASYTIER_OHOS_H

// 内嵌 EasyTier 引擎的 C ABI（与 Tailscale 的 libtailscale_go.so 同一套集成方式）。
//
// 真实实现由 Rust 侧（libeasytier_ohos.so）提供；引擎尚未构建时由
// libeasytier_ohos_stub.c 提供同名桩实现，保证 HAP 始终可编译、可安装。
//
// 所有返回 char* 的函数都由引擎分配，调用方必须用 ETEngineFreeString 释放。

#ifdef __cplusplus
extern "C" {
#endif

// 引擎自检：'OK | easytier <版本>' 或 'MISSING | <原因>'。
char* ETEngineInfo(void);

// 启动内核节点。peers 为逗号/空格分隔的对端地址；listenPort <= 0 表示用默认 11010；
// hostname 是节点名（按客户端区分，例如 dsh-easytier-win / dsh-easytier-Mate60），可为 NULL/空。
// 返回 'OK | ...' 或 'FAILED | <原因>'。
char* ETEngineStart(const char* network, const char* secret, const char* ipv4,
                    const char* peers, int listenPort, const char* hostname);

// 节点状态（JSON）：{"state":"running|starting|failed|stopped","ipv4":"...","peers":N,"error":"..."}
char* ETEngineStatus(void);

// 让本机 127.0.0.1:<localPort> 的 TCP 连接经虚拟网转发到 <targetHost>:<targetPort>。
// 端口/目标变化时内部会重建转发。返回 'OK | ...' 或 'FAILED | <原因>'。
char* ETEngineForward(int localPort, const char* targetHost, int targetPort);

// 停止节点并释放转发。
char* ETEngineStop(void);

void ETEngineFreeString(char* value);

#ifdef __cplusplus
}
#endif

#endif // EASYTIER_OHOS_H
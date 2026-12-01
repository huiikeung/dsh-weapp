// EasyTier 引擎桩：真实引擎（libeasytier_ohos.so）不存在时编译进 HAP。
// 所有入口都返回明确状态码，ArkTS 侧据此显示「引擎未构建」，而不是崩溃。
#include "libeasytier_ohos.h"
#include <stdlib.h>
#include <string.h>

static char* EtDup(const char* text)
{
    if (text == NULL) {
        return NULL;
    }
    size_t size = strlen(text) + 1;
    char* copy = (char*)malloc(size);
    if (copy != NULL) {
        memcpy(copy, text, size);
    }
    return copy;
}

char* ETEngineInfo(void)
{
    return EtDup("MISSING | libeasytier_ohos.so 未打包（引擎尚未构建）");
}

char* ETEngineStart(const char* network, const char* secret, const char* ipv4,
                    const char* peers, int listenPort, const char* hostname)
{
    (void)network;
    (void)secret;
    (void)ipv4;
    (void)peers;
    (void)listenPort;
    (void)hostname;
    return EtDup("FAILED | engine-not-built");
}

char* ETEngineStatus(void)
{
    return EtDup("{\"state\":\"stopped\",\"ipv4\":\"\",\"peers\":0,\"error\":\"engine-not-built\"}");
}

char* ETEngineForward(int localPort, const char* targetHost, int targetPort)
{
    (void)localPort;
    (void)targetHost;
    (void)targetPort;
    return EtDup("FAILED | engine-not-built");
}

char* ETEngineStop(void)
{
    return EtDup("OK | stopped");
}

void ETEngineFreeString(char* value)
{
    free(value);
}
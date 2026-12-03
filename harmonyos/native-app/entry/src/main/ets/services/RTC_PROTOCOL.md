# negotiate-v1 协议要点（手机端实现依据）

## 入口（RTC 独立 WS，不与业务连接共用）

> 实测：网关 `rtc.attach` 会接管整条连接的 `message` 事件，只接受 `transport-*` 帧；
> 同一连接上的业务帧会被判为 `transport/bootstrap-only` 并直接 close 4003。
> 因此 RTC 必须新开一条独立连接，业务 WS 保持 `x-dsh-channel: mobile`。

独立 RTC WS 建连头：
- `x-dsh-channel: control`
- `x-dsh-transport-intent: negotiate-v1`
- 认证与业务连接相同：`Authorization: Bearer <device token>` + `x-dsh-device-id` / `x-dsh-device-name` / `x-dsh-client-type`

## 时序
1. 手机发 `{type:'transport-negotiate', version:1, requestId, preferred:['webrtc','websocket'], receiveLimits}`
2. 网关回 `{kind:'transport-offered', transportSessionId, iceServers, channels:['control','conversation'], bindTickets:{control,conversation}}`
3. 手机对每个 channel 建一个 PC：createDataChannel(名字须为 'control'/'conversation')
4. 手机 createOffer → setLocalDescription → 发 `{type:'transport-signal', kind:'transport-signal', channel, signalType:'offer', sdp, transportSessionId}`
5. 网关回 `{kind:'transport-signal', channel, signalType:'answer', sdp}`
6. 双向 trickle：`signalType:'candidate'` 带 `candidate` 字段
7. DC open 后，手机在 DC 上发文本 `{type:'transport-bind', version:1, gatewayId, transportSessionId, channel, ticket}`
8. 网关回 `{kind:'transport-bound'}`
9. 两个 channel 都 bound → 网关发 `{kind:'transport-ready'}`
10. 手机发 `{type:'transport-select', requestId, transportSessionId, mode:'webrtc'|'websocket'}`
11. 网关回 `{kind:'transport-selected', mode}`，并在该连接上激活业务适配器（hello 等业务帧经 DataChannel 下发）

## 手机侧接管
- 选中 `webrtc` 后：业务帧改走 DataChannel；主业务 WS **静默关闭**（不触发断开/重连），连接状态保持 connected；
- RTC 心跳：每 20s 经 DC 发 ping，60s 无帧则判定失效；
- DC/信令异常：自动 `dropRtcTransport` → 重新建普通业务 WS（业务不受影响）。

## 约束
- 网关只接受手机发 offer（不接受手机发 answer）
- 网关拒绝含 `typ relay` 的候选
- 每个 channel 必须使用网关下发的对应 ticket
- 失败时网关发 `{kind:'transport-failed', code, recoverable}`；recoverable=true 时网关退回 ws-offered 阶段，手机可直接发 transport-select{mode:'websocket'}
- 超时：negotiationTimeoutMs / rtcConnectTimeoutMs / bindTimeoutMs
- 不要重试 RTC（网关会 close 4003/1011 当 security 失败或已 selected）

## 网关配置前提
- `transport-config.mjs` 的 `TRANSPORT_DEFAULTS.enabled` 必须为 `true`（默认 false），`mode` 建议 `prefer-webrtc`；
- 状态文件 `webrtc.mode` 不能是 `ws-only`。
- 手机 App 侧开关：`webRtcTransportEnabled`（设置 → 实验特性），需要 `webRtcProbe = ok`。

# negotiate-v1 协议要点（手机端实现依据）

## 入口
WS 建连时带 header: `x-dsh-transport-intent: negotiate-v1`
还需 `x-dsh-channel: control`（缺少则 channel 为 legacy，不会进 RTC 分支）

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
11. 网关回 `{kind:'transport-selected', mode}`，之后业务帧走 DC

## 约束
- 网关只接受手机发 offer（不接受手机发 answer）
- 网关拒绝含 `typ relay` 的候选
- 每个 channel 必须使用网关下发的对应 ticket
- 失败时网关发 `{kind:'transport-failed', code, recoverable}`；
  recoverable=true 时网关退回 ws-offered 阶段，手机可直接发 transport-select{mode:'websocket'}
- 超时：negotiationTimeoutMs / rtcConnectTimeoutMs / bindTimeoutMs

## 降级
- 任何阶段失败 → 发 transport-select{mode:'websocket'} 走原 WS 通路
- 不要重试 RTC（网关会 close 4003/1011 当 security 失败或已 selected）
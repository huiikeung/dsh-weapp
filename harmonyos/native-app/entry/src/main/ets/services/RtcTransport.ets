import { Logger } from 'nativecore';
import { webSocket } from '@kit.NetworkKit';
import type { RtcSocketPlan } from 'nativecore';
import webrtc from '@ohos/webrtc';
import type { RTCPeerConnection, RTCDataChannel, RTCIceServer, RTCConfiguration,
  RTCSessionDescriptionInit, RTCIceCandidateInit, RTCIceCandidate,
  PeerConnectionFactory } from 'libohos_webrtc.so';

/**
 * 创建 RTCPeerConnection。
 * 用 PeerConnectionFactory.getDefault().createPeerConnection —— 这是该库的正规入口，
 * 比直接 new 更安全（原生侧需要 factory 初始化才能在子线程跑网络/编解码线程）。
 */
function createPeerConnection(config: RTCConfiguration): RTCPeerConnection {
  const factoryHolder: Record<string, Object> = webrtc as Record<string, Object>;
  const factoryClass: Object = factoryHolder['PeerConnectionFactory'];
  const factory: PeerConnectionFactory =
    (factoryClass as PeerConnectionFactoryStatic).getDefault();
  return factory.createPeerConnection(config);
}

/** PeerConnectionFactory 的静态侧（getDefault）。 */
interface PeerConnectionFactoryStatic {
  getDefault(): PeerConnectionFactory;
}

/** 网关要求的两个数据通道（顺序固定，ticket 一一对应）。 */
const RTC_CHANNELS: string[] = ['control', 'conversation'];

/** 协商各阶段超时（毫秒）。网关侧 negotiationTimeoutMs / rtcConnectTimeoutMs / bindTimeoutMs 同量级。 */
const OFFER_TIMEOUT_MS: number = 8000;
const CONNECT_TIMEOUT_MS: number = 12000;
const BIND_TIMEOUT_MS: number = 6000;

/** 收发上限（网关 transport-offered 会回同样的结构，数值会被夹到网关上限内）。 */
class RtcLimits {
  maxFrameBytes: number = 16384;
  maxLogicalMessageBytes: number = 32768;

  constructor(frameBytes: number, logicalBytes: number) {
    this.maxFrameBytes = frameBytes;
    this.maxLogicalMessageBytes = logicalBytes;
  }
}

/** 单个通道的协商状态。 */
class ChannelState {
  name: string = '';
  ticket: string = '';
  pc: RTCPeerConnection | null = null;
  dc: RTCDataChannel | null = null;
  bound: boolean = false;
  sentSeq: number = 0;
  receivedSeq: number = 0;

  constructor(name: string) {
    this.name = name;
  }
}

/** 手机端对外暴露的 RTC 传输回调。 */
export interface RtcTransportCallbacks {
  /** 协商出结果：true 表示已切到 DataChannel，false 表示放弃（调用方继续用 WS） */
  onSettled: (ok: boolean, reason: string) => void;
  /** 业务数据（一个完整 WS 文本帧）经 DataChannel 到达 */
  onMessage: (text: string) => void;
}

/**
 * 手机端 WebRTC 传输（negotiate-v1）。
 *
 * 设计原则（对应四项要求）：
 *  1) 信令：独立 RTC WS 连接（control + negotiate-v1）收发 transport-* 帧；
 *     业务 WS 保持 channel=mobile，两者互不影响；
 *  2) 生命周期：每个 channel 一个 PC，createOffer → setLocalDescription → 等 answer → addIceCandidate；
 *  3) 接管线：两个通道都 bound 后 select webrtc，业务帧改走 DataChannel；
 *  4) 降级：任何阶段失败都回调 onSettled(false)，由调用方保持 WS，绝不阻断连接。
 *
 * 为什么独立成类：传输层替换风险高，先做到「失败也完全不影响现有 WS 通路」。
 */
export class RtcTransport {
  private callbacks: RtcTransportCallbacks;
  /** 独立 RTC 信令连接参数（由 GatewayClient 生成） */
  private plan: RtcSocketPlan;
  /** 独立 RTC WS 连接 */
  private ws: webSocket.WebSocket | null = null;
  private channels: Map<string, ChannelState> = new Map<string, ChannelState>();
  private sessionId: string = '';
  private requestId: string = '';
  private settled: boolean = false;
  private activeMode: string = 'none';
  private iceServers: RTCIceServer[] = [];
  private offerTimer: number = -1;
  private connectTimer: number = -1;
  private bindTimers: Map<string, number> = new Map<string, number>();
  /** 网关实例 id（transport-bind 要校验，取自 hello 帧） */
  private gatewayId: string = '';

  constructor(plan: RtcSocketPlan, callbacks: RtcTransportCallbacks) {
    this.plan = plan;
    this.callbacks = callbacks;
    this.gatewayId = plan.gatewayId;
  }

  /** 当前是否已跑在 DataChannel 上 */
  isActive(): boolean {
    return this.activeMode === 'webrtc';
  }

  isSettled(): boolean {
    return this.settled;
  }

  /** 发起协商：对应网关要求的 transport-negotiate 帧。 */
  start(): void {
    this.requestId = 'rtc-' + Date.now().toString();
    const frame: Record<string, Object> = {
      'type': 'transport-negotiate',
      'version': 1,
      'requestId': this.requestId,
      'preferred': ['webrtc', 'websocket'],
      'receiveLimits': new RtcLimits(16384, 32768)
    };
    this.offerTimer = setTimeout(() => this.fail('offered-timeout'), OFFER_TIMEOUT_MS);
    this.openSocket();
  }

  /** 建立独立 RTC WS：control 通道 + negotiate-v1 intent；打开后立刻发 negotiate。 */
  private openSocket(): void {
    try {
      const ws: webSocket.WebSocket = webSocket.createWebSocket();
      this.ws = ws;
      ws.on('open', () => {
        if (this.ws !== ws) {
          return;
        }
        Logger.info('rtc: signal socket open url=' + this.plan.url);
        const frame: Record<string, Object> = {
          'type': 'transport-negotiate',
          'version': 1,
          'requestId': this.requestId,
          'preferred': ['webrtc', 'websocket'],
          'receiveLimits': new RtcLimits(16384, 32768)
        };
        this.wsSend(JSON.stringify(frame));
        Logger.info('rtc: transport-negotiate sent requestId=' + this.requestId);
      });
      ws.on('message', (err: BusinessError, data: string | ArrayBuffer) => {
        if (this.ws !== ws || err) {
          return;
        }
        if (typeof data !== 'string') {
          return;
        }
        this.handleSocketText(data);
      });
      ws.on('close', (err: BusinessError, result: webSocket.CloseResult) => {
        if (this.ws !== ws) {
          return;
        }
        this.ws = null;
        Logger.warn('rtc: signal socket closed ' + JSON.stringify(result));
        // 已选中 webrtc 后信令 socket 关闭不致命：业务走 DataChannel，由 DC 事件负责降级。
        if (this.activeMode !== 'webrtc') {
          this.fail('signal-socket-closed');
        }
      });
      ws.on('error', (err: BusinessError) => {
        if (this.ws !== ws) {
          return;
        }
        Logger.warn('rtc: signal socket error ' + JSON.stringify(err));
        this.fail('signal-socket-error');
      });
      ws.connect(this.plan.url, { header: this.plan.headers, protocol: this.plan.protocol }, (err: BusinessError) => {
        if (this.ws !== ws) {
          return;
        }
        if (err) {
          Logger.warn('rtc: signal connect failed ' + JSON.stringify(err));
          this.fail('signal-connect-failed');
        }
      });
    } catch (err) {
      this.fail('signal-socket-create-failed:' + ((err as Error).message ?? '').slice(0, 60));
    }
  }

  /** 独立信令 socket 收到文本：transport-* 自己处理，选中 webrtc 后的业务帧回调出去。 */
  private handleSocketText(text: string): void {
    if (this.handleRawFrame(text)) {
      return;
    }
    // 协商阶段收到 hello：RTC 已启用时网关会先发一条带 transport.bootstrap=true 的 hello，
    // 这是正常引导帧（不是业务连接）；没有 transport 字段的 hello 才说明网关未启用 RTC。
    if (!this.settled && this.activeMode === 'none') {
      let bootstrapHello: boolean = false;
      try {
        const frame: Record<string, Object> = JSON.parse(text) as Record<string, Object>;
        if (frame.kind === 'hello') {
          const transportField: Object = frame.transport;
          if (transportField !== undefined && transportField !== null) {
            const info: Record<string, Object> = transportField as Record<string, Object>;
            bootstrapHello = info.bootstrap === true;
          }
        }
      } catch (parseErr) {
      }
      if (bootstrapHello) {
        Logger.info('rtc: bootstrap hello received, waiting transport-offered');
        return;
      }
      this.fail('gateway-rtc-not-enabled');
      return;
    }
    if (this.activeMode === 'webrtc') {
      this.callbacks.onMessage(text);
    }
  }

  /** 经独立信令 socket 发送 JSON。 */
  private wsSend(json: string): boolean {
    const ws: webSocket.WebSocket | null = this.ws;
    if (ws === null) {
      Logger.warn('rtc: signal socket not ready');
      return false;
    }
    try {
      ws.send(json);
      return true;
    } catch (err) {
      Logger.warn('rtc: signal send failed ' + ((err as Error).message ?? ''));
      return false;
    }
  }
  /**
   * 处理网关下发的 transport-* 帧。返回 true 表示已消费（调用方不应再当业务帧处理）。
   */
  handleRawFrame(rawText: string): boolean {
    let frame: Record<string, Object>;
    try {
      frame = JSON.parse(rawText) as Record<string, Object>;
    } catch (err) {
      return false;
    }
    const kind: string = typeof frame.kind === 'string' ? frame.kind as string : '';
    if (kind.indexOf('transport-') !== 0) {
      return false;
    }
    if (kind === 'transport-offered') {
      this.onOffered(frame);
      return true;
    }
    if (kind === 'transport-signal') {
      this.onSignal(frame);
      return true;
    }
    if (kind === 'transport-bound') {
      this.onBound(frame);
      return true;
    }
    if (kind === 'transport-ready') {
      this.onReady();
      return true;
    }
    if (kind === 'transport-selected') {
      this.onSelected(frame);
      return true;
    }
    if (kind === 'transport-failed') {
      const code: string = typeof frame.code === 'string' ? frame.code as string : 'unknown';
      this.fail('gateway:' + code);
      return true;
    }
    // 其它 transport-* 帧一律当已消费，避免污染业务处理
    return true;
  }

  /** 收到 transport-offered：为每个 channel 建 PC 并发 offer。 */
  private onOffered(frame: Record<string, Object>): void {
    this.clearOfferTimer();
    this.sessionId = typeof frame.transportSessionId === 'string'
      ? frame.transportSessionId as string : '';
    const tickets: Record<string, Object> | undefined =
      frame.bindTickets as Record<string, Object> | undefined;
    const servers: Object[] = frame.iceServers !== undefined ? frame.iceServers as Object[] : [];
    this.iceServers = [];
    for (const one of servers) {
      const rec: Record<string, Object> = one as Record<string, Object>;
      const urls: Object = rec.urls;
      const server: RTCIceServer = { urls: urls as string | string[] };
      this.iceServers.push(server);
    }
    Logger.info('rtc: offered session=' + this.sessionId.slice(0, 8) +
      ' ice=' + String(this.iceServers.length));
    this.connectTimer = setTimeout(() => this.fail('connect-timeout'), CONNECT_TIMEOUT_MS);
    for (const name of RTC_CHANNELS) {
      const ticket: string = tickets !== undefined && typeof tickets[name] === 'string'
        ? tickets[name] as string : '';
      if (ticket.length === 0) {
        this.fail('missing-ticket:' + name);
        return;
      }
      const state: ChannelState = new ChannelState(name);
      state.ticket = ticket;
      this.channels.set(name, state);
      this.startChannel(state);
    }
  }
  /** 单通道：建 PC → 建 DC → createOffer → setLocalDescription → 发 offer。 */
  private startChannel(state: ChannelState): void {
    try {
      const pc: RTCPeerConnection = createPeerConnection({ iceServers: this.iceServers });
      state.pc = pc;
      const dc: RTCDataChannel = pc.createDataChannel(state.name, { ordered: true });
      state.dc = dc;

      dc.onopen = () => {
        Logger.info('rtc: dc open channel=' + state.name);
        this.sendBind(state);
      };
      dc.onmessage = (event: Object) => {
        const data: Object = (event as Record<string, Object>).data;
        if (state.bound && typeof data === 'string') {
          this.callbacks.onMessage(data as string);
        }
      };
      dc.onclose = () => {
        Logger.warn('rtc: dc closed channel=' + state.name);
        // 已切到 RTC 后 DC 断了：必须降级回 WS，不能让用户连不上
        if (this.activeMode === 'webrtc') {
          this.fail('dc-closed:' + state.name);
        }
      };

      pc.onicecandidate = (event: Object) => {
        const candidate: RTCIceCandidate | undefined =
          (event as Record<string, RTCIceCandidate | undefined>).candidate;
        if (candidate === undefined || candidate === null) {
          this.signal(state, { 'signalType': 'end-of-candidates' });
          return;
        }
        // 网关拒绝 typ relay 的候选，这里提前过滤，省一次往返
        const text: string = candidate.candidate !== undefined ? candidate.candidate : '';
        if (text.indexOf('typ relay') >= 0) {
          return;
        }
        const init: Record<string, Object> = {
          'candidate': text,
          'sdpMid': candidate.sdpMid !== undefined ? candidate.sdpMid as string : '',
          'sdpMLineIndex': candidate.sdpMLineIndex !== undefined ? candidate.sdpMLineIndex as number : 0
        };
        this.signal(state, { 'signalType': 'candidate', 'candidate': init });
      };

      this.createOfferFor(state);
    } catch (err) {
      this.fail('create-pc-failed:' + ((err as Error).message ?? '').slice(0, 60));
    }
  }

  private createOfferFor(state: ChannelState): void {
    const pc: RTCPeerConnection | null = state.pc;
    if (pc === null) {
      this.fail('no-pc:' + state.name);
      return;
    }
    pc.createOffer().then((offer: RTCSessionDescriptionInit): void => {
      this.applyLocalOffer(state, offer);
    }).catch((err: Error): void => {
      this.fail('create-offer-failed:' + (err.message ?? '').slice(0, 60));
    });
  }

  /** 把本地 offer 写进 PC 并把 SDP 发给网关（拆出来避免嵌套 promise 导致类型推断失败）。 */
  private applyLocalOffer(state: ChannelState, offer: RTCSessionDescriptionInit): void {
    const pc: RTCPeerConnection | null = state.pc;
    if (pc === null) {
      return;
    }
    pc.setLocalDescription(offer).then((): void => {
      this.signal(state, {
        'signalType': 'offer',
        'sdp': offer.sdp !== undefined ? offer.sdp as string : ''
      });
      Logger.info('rtc: offer sent channel=' + state.name);
    }).catch((err: Error): void => {
      this.fail('set-local-offer-failed:' + (err.message ?? '').slice(0, 60));
    });
  }
  /** 收到 answer 或 candidate。 */
  private onSignal(frame: Record<string, Object>): void {
    const channel: string = typeof frame.channel === 'string' ? frame.channel as string : '';
    const state: ChannelState | undefined = this.channels.get(channel);
    if (state === undefined || state.pc === null) {
      return;
    }
    const signalType: string = typeof frame.signalType === 'string'
      ? frame.signalType as string : '';
    if (signalType === 'answer') {
      const sdp: string = typeof frame.sdp === 'string' ? frame.sdp as string : '';
      if (sdp.length === 0) {
        this.fail('empty-answer:' + channel);
        return;
      }
      const desc: RTCSessionDescriptionInit = { 'type': 'answer', 'sdp': sdp };
      (state.pc as RTCPeerConnection).setRemoteDescription(desc).catch((err: Error) => {
        this.fail('set-answer-failed:' + (err.message ?? '').slice(0, 60));
      });
      return;
    }
    if (signalType === 'candidate') {
      const raw: Record<string, Object> | undefined =
        frame.candidate as Record<string, Object> | undefined;
      if (raw === undefined) {
        return;
      }
      const init: RTCIceCandidateInit = {
        'candidate': typeof raw.candidate === 'string' ? raw.candidate as string : '',
        'sdpMid': typeof raw.sdpMid === 'string' ? raw.sdpMid as string : undefined,
        'sdpMLineIndex': typeof raw.sdpMLineIndex === 'number' ? raw.sdpMLineIndex as number : undefined
      };
      (state.pc as RTCPeerConnection).addIceCandidate(init).catch(() => {
        // 单个候选失败不致命：后续候选或已连上的链路仍可工作
      });
      return;
    }
    // end-of-candidates 无需处理
  }

  /** DC open 后在 DataChannel 上发 transport-bind（带网关下发的 ticket）。 */
  private sendBind(state: ChannelState): void {
    const bind: Record<string, Object> = {
      'type': 'transport-bind',
      'version': 1,
      'gatewayId': this.gatewayId,
      'transportSessionId': this.sessionId,
      'channel': state.name,
      'ticket': state.ticket
    };
    const timer: number = setTimeout(() => this.fail('bind-timeout:' + state.name), BIND_TIMEOUT_MS);
    this.bindTimers.set(state.name, timer);
    try {
      if (state.dc !== null) {
        (state.dc as RTCDataChannel).send(JSON.stringify(bind));
      }
    } catch (err) {
      this.fail('bind-send-failed:' + state.name);
    }
  }

  private onBound(frame: Record<string, Object>): void {
    const channel: string = typeof frame.channel === 'string' ? frame.channel as string : '';
    const state: ChannelState | undefined = this.channels.get(channel);
    if (state === undefined) {
      return;
    }
    state.bound = true;
    const timer: number | undefined = this.bindTimers.get(state.name);
    if (timer !== undefined) {
      clearTimeout(timer);
      this.bindTimers.delete(state.name);
    }
    Logger.info('rtc: bound channel=' + channel);
  }
  /** 两个通道都 bound 后，网关发 transport-ready：发 transport-select 切到 webrtc。 */
  private onReady(): void {
    const select: Record<string, Object> = {
      'type': 'transport-select',
      'requestId': this.requestId,
      'transportSessionId': this.sessionId,
      'mode': 'webrtc'
    };
    this.wsSend(JSON.stringify(select));
    Logger.info('rtc: transport-select webrtc');
  }

  private onSelected(frame: Record<string, Object>): void {
    const mode: string = typeof frame.mode === 'string' ? frame.mode as string : '';
    this.clearAllTimers();
    if (mode === 'webrtc') {
      this.activeMode = 'webrtc';
      this.settled = true;
      Logger.info('rtc: selected webrtc, business frames now over DataChannel');
      this.callbacks.onSettled(true, 'webrtc');
    } else {
      this.activeMode = 'websocket';
      this.settled = true;
      this.closePeers();
      Logger.info('rtc: selected websocket, keep using WS');
      this.callbacks.onSettled(false, 'websocket');
    }
  }

  /**
   * 任何阶段失败：清理 PC 并回调 onSettled(false)。
   * 关键：这里绝不重试 RTC（网关 security 失败会 close 4003），
   * 调用方应继续用 WS，保证「打洞失败也不会连不上」。
   */
  private fail(reason: string): void {
    if (this.settled && this.activeMode === 'websocket') {
      return;
    }
    const wasActive: boolean = this.activeMode === 'webrtc';
    this.clearAllTimers();
    this.closeSocket();
    this.closePeers();
    if (this.settled && !wasActive) {
      return;
    }
    this.activeMode = wasActive ? 'degraded' : 'websocket';
    this.settled = true;
    Logger.warn('rtc: failed reason=' + reason + ' active=' + String(wasActive));
    this.callbacks.onSettled(false, reason);
  }

  /** 主动升级为 WS（网关回退到 ws-offered 阶段时用）。 */
  selectWebsocket(): void {
    if (this.sessionId.length === 0) {
      return;
    }
    this.wsSend(JSON.stringify({
      'type': 'transport-select',
      'requestId': this.requestId,
      'transportSessionId': this.sessionId,
      'mode': 'websocket'
    }));
  }

  /** 主动收尾（连接断开/切主机时调用）。 */
  dispose(): void {
    this.clearAllTimers();
    this.closeSocket();
    this.closePeers();
  }

  /** 关闭独立信令 socket（失败/降级/销毁时调用）。 */
  private closeSocket(): void {
    const ws: webSocket.WebSocket | null = this.ws;
    this.ws = null;
    if (ws !== null) {
      try {
        ws.close({ code: 1000, reason: 'rtc dispose' });
      } catch (err) {
      }
    }
  }

  /** 已切到 webrtc 后，业务文本帧走哪个通道发送。 */
  sendText(text: string): boolean {
    if (this.activeMode !== 'webrtc') {
      return false;
    }
    const state: ChannelState | undefined = this.channels.get('control');
    if (state === undefined || state.dc === null || !state.bound) {
      return false;
    }
    try {
      (state.dc as RTCDataChannel).send(text);
      return true;
    } catch (err) {
      return false;
    }
  }
  private signal(state: ChannelState, payload: Record<string, Object>): void {
    if (this.sessionId.length === 0) {
      return;
    }
    state.sentSeq += 1;
    const frame: Record<string, Object> = {
      'type': 'transport-signal',
      'transportSessionId': this.sessionId,
      'channel': state.name,
      'signalSeq': state.sentSeq
    };
    const keys: string[] = Object.keys(payload);
    for (const key of keys) {
      frame[key] = payload[key];
    }
    this.wsSend(JSON.stringify(frame));
  }

  private closePeers(): void {
    this.channels.forEach((state: ChannelState) => {
      try {
        if (state.dc !== null) {
          (state.dc as RTCDataChannel).close();
        }
      } catch (dcErr) {
      }
      try {
        if (state.pc !== null) {
          (state.pc as RTCPeerConnection).close();
        }
      } catch (pcErr) {
      }
      state.dc = null;
      state.pc = null;
      state.bound = false;
    });
    this.channels.clear();
  }

  private clearOfferTimer(): void {
    if (this.offerTimer !== -1) {
      clearTimeout(this.offerTimer);
      this.offerTimer = -1;
    }
  }

  private clearAllTimers(): void {
    this.clearOfferTimer();
    if (this.connectTimer !== -1) {
      clearTimeout(this.connectTimer);
      this.connectTimer = -1;
    }
    this.bindTimers.forEach((timer: number) => clearTimeout(timer));
    this.bindTimers.clear();
  }


  setGatewayId(id: string): void {
    this.gatewayId = id;
  }
}

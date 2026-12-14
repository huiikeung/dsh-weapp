import { webSocket, connection, socket } from '@kit.NetworkKit';
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { Logger } from '../common/Logger';
import { NotificationService } from '../common/NotificationService';
import { KEY_CONNECTION } from '../common/AppState';
import { GatewayFrame, GatewayQuestionAnswer } from '../protocol/GatewayDtos';
import { decodeFrame } from '../protocol/GatewayFrameCodec';
import { GatewayRequests } from '../protocol/GatewayRequests';
import { GatewayRequest, GatewayRequestFactory, GatewayRequestLanePolicy, GatewayRequestLanes, LaneSubmission, GatewayGoalReference } from '../protocol/GatewayRequest';
import { matchesResponse, RequestCorrelation } from '../protocol/RequestCorrelation';
import { EasyTierPairingInfo, PairingResult } from '../protocol/PairingPayload';
import { RelaySession } from '../crypto/RelaySession';
import { base64Decode } from '../crypto/DshCrypto';
import { randomBytes } from '../crypto/Sodium';
import { PreferencesStore } from '../common/PreferencesStore';
import { CredentialStore, SavedGateway } from '../state/CredentialStore';
import { PluginStore } from '../state/PluginStore';
import { ScheduleStore, ScheduleTask } from '../state/ScheduleStore';
import { SessionStore } from '../state/SessionStore';
import { deviceNameHeader } from '../common/DeviceName';

interface RequestPayload {
  type?: string;
  requestId?: string;
  transferId?: string;
  offset?: number;
  rpcId?: string;
  sessionId?: string;
  itemId?: string;
  command?: string;
}

interface QueuedLaneRequest {
  request: GatewayRequest;
  timeoutMs: number;
  resolve: (frame: GatewayFrame) => void;
  reject: (error: Error) => void;
}

interface PendingRequest extends RequestCorrelation {
  correlationId?: string;
  itemId?: string;
  command?: string;
  resolve: (frame: GatewayFrame) => void;
  reject: (error: Error) => void;
  timer: number;
}

/** 自动重连上限：连续失败这么多次就停手，避免在机场/地铁里无休止重试耗电。 */
const AUTO_RECONNECT_LIMIT: number = 8;

export enum ConnectionState {
  DISCONNECTED = 'disconnected',
  CONNECTING = 'connecting',
  CONNECTED = 'connected',
  FAILED = 'failed'
}

/** 配对信息：后续由扫码/手动输入写入，先作为连接参数载体。 */
/**
 * 独立 RTC 信令连接参数：control 通道 + negotiate-v1 intent。
 * 这条 socket 只跑 transport-* 信令，选中 webrtc 后 DataChannel 承载业务帧。
 */
export interface RtcSocketPlan {
  url: string;
  headers: Record<string, string>;
  protocol: string;
  /** 网关实例 id（hello.gatewayId）：transport-bind 需要 */
  gatewayId: string;
}

export interface GatewayProfile {
  wsUrl: string;
  pairCode: string;
  leaseToken: string;
  inviteToken: string;
  accessToken: string;
  /** 中继节点与 agent 身份公钥（Base64）；有值时走 E2EE。 */
  relayNodeId?: string;
  relayAgentPubKey?: string;
  /** 已配对后服务端下发的长期 Bearer token。 */
  token?: string;
}

/**
 * 网关 WebSocket 客户端（原生版骨架）。
 *
 * 与元服务版本同样的约定：凭据走 X-DSH-* 自定义头，主协议用 dsh-mobile-v1；
 * 帧编解码（JSON 控制帧 / 中继二进制帧）在 Protocol 层继续补。
 */
export class GatewayClient {
  private static instance: GatewayClient = new GatewayClient();
  private ws: webSocket.WebSocket | null = null;
  private profile: GatewayProfile | null = null;
  private state: ConnectionState = ConnectionState.DISCONNECTED;
  private frameListeners: Array<(frame: GatewayFrame) => void> = [];
  private pending: Map<string, PendingRequest> = new Map();
  private pendingSequence: number = 0;
  private requestSeq: number = 0;
  /**
   * 每次启动随机生成的请求 id 盐。
   * 网关按 requestId 去重：重复的 requestId 会被当成重放，直接回放上一次的 ack、
   * 但不会再执行一次 —— 表现就是「发送成功、没有回复、重进会话消息消失」。
   * requestSeq 每次进程重启都从 0 开始，必须带上启动期随机的盐才不会撞上历史 id。
   */
  private requestSalt: string = Math.random().toString(36).substring(2, 8);
  private requestLanes: GatewayRequestLanes | null = null;
  private queuedLaneRequests: Map<GatewayRequest, QueuedLaneRequest> = new Map();
  private connectionGeneration: number = 0;
  private pairCandidates: string[] = [];
  private pairIndex: number = 0;
  private pairCode: string = '';
  private pairingGatewayName: string = '';
  private relaySession: RelaySession | null = null;
  private relayNodeId: string = '';
  private pluginRequestSeq: number = 0;
  /** 自动化任务请求序号（生成 requestId，运行记录/变更回执靠它关联） */
  private scheduleRequestSeq: number = 0;
  // 内嵌 tailnet 代理：启用后本机 ws 连接改走 127.0.0.1 代理端口
  private tailnetProxyEnabled: boolean = false;
  // 内嵌 tailnet：把 100.x / *.ts.net 网关地址改写成经本机代理的 ws 地址
  private tailnetDialer: (url: string) => string = (url: string): string => '';
  // EasyTier 内嵌节点：把网关下发的虚拟网地址改写成引擎的本机转发地址（未启用时空串）。
  private endpointRewriter: (url: string) => string = (url: string): string => '';
  private easytierApplier: (info: EasyTierPairingInfo) => void = (info: EasyTierPairingInfo): void => {
    void info;
  };
  private easytierRebinder: () => void = (): void => {};
  /**
   * 内嵌 tailnet 引擎重建器（由应用层注入）。
   * 为什么需要：tsnet（Go）在后台被系统释放网络后，magicsock 仍抱着旧 socket，
   * 状态查询照样回 Running，但所有 Dial 都会超时——只有重启引擎（=重启 App 的效果）才能恢复。
   */
  private tailnetRebinder: () => void = (): void => {};
  /**
   * 401 后「只换 token、不换 URL」已经试过的记录 id。
   * 切换主机时按地址误匹配会把另一台网关的 token 写进本记录，
   * 正确凭据往往还留在同一台主机的重复记录里；换 URL 试（旧逻辑）会真的连到别的主机上去。
   */
  private altTokenTried: string[] = [];
  /**
   * 每台主机各自一份「不是 WS 网关」的 tailnet 端点黑名单。
   * 记录被合并污染时，A 主机的记录里会留着 B 主机的 tailnet 地址；
   * 拿它去拨只会拿到 HTTP 200（网页）而不是 101，10 秒后连接被关——
   * 这正是「连上后每 10 秒断一次」的来源。命中一次就永久记住，不再尝试。
   */
  private invalidTailnetCache: Map<string, string[]> = new Map<string, string[]>();
  /**
   * 线路级别的快速失败：同一种线路（easytier / tailscale / public / lan）连续失败
   * 3 次就冷却 60 秒，期间不再尝试，自动落到下一条线的候选中。
   * 用户要的是「哪条不通就换下一条，别在一个上面一直重试」。
   */
  private kindFailures: Map<string, number> = new Map<string, number>();
  /** 单次连接尝试的硬超时（毫秒）：超时即换下一条线路 */
  private static readonly ATTEMPT_TIMEOUT_MS: number = 4000;

  /**
   * 单次尝试的硬超时（按线路区分）。
   * 以前所有线路统一 4 秒，但内嵌 Tailscale 换网后要走 DERP 中继重建路径，
   * 实测经常 4 秒还没握手完成就被判失败，于是「明明 tsnet 引擎 Running」
   * 却总掉到 Cloudflare/公网去重试，表现就是用户看到的「一直在试 cloudflare」。
   */
  private attemptTimeoutFor(kind: string): number {
    if (kind === 'tailscale') {
      return 10000;
    }
    if (kind === 'easytier') {
      return 7000;
    }
    return GatewayClient.ATTEMPT_TIMEOUT_MS;
  }
  /**
   * 并行抢跑（Happy Eyeballs 的精简版）：
   * 主线路还在拨号时，同时对「其它种类」的候选做 TCP 可达性探测；
   * 一旦探测到某条线路的端口真的能连（TCP 三次握手成功），说明它多半可用，
   * 立刻切到它，不再干等主线路的 4 秒超时。
   * 只探测、不并发建 WS：避免两个 WS 抢同一个本地代理端口/握手状态（会互相踢掉）。
   */
  private static readonly HEDGE_PROBE_TIMEOUT_MS: number = 1200;
  private hedgeToken: number = 0;
  /** 抢跑探测只对「还没激活」的连接有意义；置 0 即作废在途探测结果 */
  private attemptTimer: number = 0;
  /** 本轮已经用完 3 次尝试的线路（成功/换网/新一轮时清空） */
  private routeExhausted: Set<string> = new Set<string>();
  /** 已经完整轮过几遍（每轮 = 所有线路各试一遍） */
  private routeRounds: number = 0;
  /** 本次连接尝试所使用的线路种类（失败时按它计数） */
  private attemptKind: string = '';
  private easytierEnabler: () => void = (): void => {};
  private easytierEnablerCalled: boolean = false;
  // 端点是否属于应用内隧道（EasyTier）：是则不算「局域网」，蜂窝下也不该被丢弃。
  private endpointTunnelDetector: (url: string) => boolean = (url: string): boolean => false;
  /** EasyTier 就绪时按当前地址推导出的「虚拟网网关地址」（由 app 层注入） */
  private easyTierCandidateProvider: (url: string) => string = (url: string): string => '';
  private usingEasyTierRoute: boolean = false;
  /**
   * WebRTC 协商帧钩子（由 app 层注入）。
   * 返回 true 表示该帧已被 RTC 层消费，不再走业务分支。
   * 为空时一切照旧走 WS，行为与接入前完全一致 —— 这是「不阻断连接」的保证。
   */
  /** 参数是该帧的原始 JSON 文本，由 RTC 层自行解析，避免跨模块类型耦合 */
  private rtcFrameHook: ((rawText: string) => boolean) | null = null;
  /** 由 app 层注入：通过现有 WS 发送一个文本帧（RTC 信令复用同一连接） */
  private rtcSignalSender: ((json: string) => boolean) | null = null;
  /**
   * 由 app 层注入：把业务文本帧经 DataChannel 发送。
   * 返回 false 表示当前不可用（未选中/通道未 bound/发送异常），调用方继续走 WS。
   */
  private rtcTextSender: ((text: string) => boolean) | null = null;

  /** 由 app 层注入：hello 之后触发 RTC 协商 */
  private rtcStartHook: (() => void) | null = null;

  setRtcStartHook(hook: () => void): void {
    this.rtcStartHook = hook;
  }

  setRtcTextSender(sender: (text: string) => boolean): void {
    this.rtcTextSender = sender;
  }

  setRtcFrameHook(hook: (rawText: string) => boolean): void {
    this.rtcFrameHook = hook;
  }

  setRtcSignalSender(sender: (json: string) => boolean): void {
    this.rtcSignalSender = sender;
  }

  /** 供 app 层发 RTC 信令：复用现有 WS 连接，不新开通道 */
  /** 独立 RTC 信令连接参数（RtcBridge 用它新建 socket）；null 表示本次不协商 */
  rtcConnectPlan(): RtcSocketPlan | null {
    return this.rtcPlan;
  }

  currentGatewayIdForRtc(): string {
    const id: string = AppStorage.get<string>('gatewayId') ?? '';
    return id.length > 0 ? id : this.helloGatewayIdOwn;
  }

  isRtcActive(): boolean {
    return this.rtcActive;
  }

  /** 网关 hello 是否宣告 RTC 能力（webrtc-upgrade-v1） */
  isRtcAdvertised(): boolean {
    return this.rtcAdvertised;
  }

  notifyRtcFrame(): void {
    this.lastRtcFrameAt = Date.now();
  }

  /** RTC 选中：业务帧改走 DataChannel，主 WS 静默关闭且保持 connected。 */
  adoptRtcTransport(): void {
    if (this.rtcActive) {
      return;
    }
    this.rtcActive = true;
    AppStorage.setOrCreate<string>('webRtcState', 'active');
    Logger.info('rtc: adopt transport, business frames over DataChannel');
    const ws: webSocket.WebSocket | null = this.ws;
    this.ws = null;
    this.stopHeartbeat();
    if (ws !== null) {
      try {
        ws.close({ code: 1000, reason: 'rtc take over' });
      } catch (closeErr) {
        Logger.warn('rtc: close business ws failed: ' + String(closeErr));
      }
    }
    this.startRtcHeartbeat();
    setTimeout(() => {
      this.replayRtcBootstrap();
    }, 80);
  }

  /** RTC 断线/发送失败：回到普通 WS（自动重连当前档案）。 */
  dropRtcTransport(reason: string): void {
    if (!this.rtcActive) {
      return;
    }
    this.rtcActive = false;
    this.stopRtcHeartbeat();
    AppStorage.setOrCreate<string>('webRtcState', 'websocket');
    Logger.warn('rtc: lost reason=' + reason + ', fallback to ws');
    const profile: GatewayProfile | null = this.currentProfile;
    if (profile === null) {
      this.publish(ConnectionState.DISCONNECTED);
      return;
    }
    this.intentionalClose = false;
    this.reconnectEnabled = true;
    this.rtcPlan = null;
    this.publish(ConnectionState.CONNECTING);
    this.connect(profile, true);
  }

  private rememberOpenSession(sessionId: string): void {
    if (sessionId.length === 0) {
      return;
    }
    const index: number = this.openSessionIds.indexOf(sessionId);
    if (index >= 0) {
      this.openSessionIds.splice(index, 1);
    }
    this.openSessionIds.push(sessionId);
    while (this.openSessionIds.length > 4) {
      this.openSessionIds.shift();
    }
  }

  /** RTC 接管后新连接没有旧订阅：补发一次全局列表与会话 history/subscribe。 */
  private replayRtcBootstrap(): void {
    if (!this.rtcActive) {
      return;
    }
    // 先补一次启动 ping：网关 DataChannel 传输要求每通道首帧是 ping，
    // 业务帧抢在启动帧之前会被判 transport/start-required（偶发竞态）。
    this.send('{"type":"ping"}');
    Logger.info('rtc: replay bootstrap sessions=' + this.openSessionIds.length.toString());
    this.requestHost().catch((error: Error) => Logger.warn(error.message));
    this.requestWorkspaces().catch((error: Error) => Logger.warn(error.message));
    this.requestSessions().catch((error: Error) => Logger.warn(error.message));
    for (const sessionId of this.openSessionIds) {
      this.request(GatewayRequests.history(sessionId), 'history').catch((error: Error) => Logger.warn(error.message));
      this.requestGateway(GatewayRequestFactory.subscribe(sessionId)).catch((error: Error) => Logger.warn(error.message));
      const queue: GatewayRequest = GatewayRequestFactory.make('session-queue', 'session-queue', { 'sessionId': sessionId }, sessionId);
      this.requestGateway(queue).catch((error: Error) => Logger.warn(error.message));
    }
  }

  private startRtcHeartbeat(): void {
    this.stopRtcHeartbeat();
    this.lastRtcFrameAt = Date.now();
    this.rtcHeartbeatTimer = setInterval(() => {
      if (!this.rtcActive) {
        this.stopRtcHeartbeat();
        return;
      }
      if (Date.now() - this.lastRtcFrameAt > 60000) {
        this.dropRtcTransport('heartbeat-timeout');
        return;
      }
      this.send('{"type":"ping"}');
    }, 20000);
  }

  private stopRtcHeartbeat(): void {
    if (this.rtcHeartbeatTimer !== 0) {
      clearInterval(this.rtcHeartbeatTimer);
      this.rtcHeartbeatTimer = 0;
    }
  }

  sendRtcSignal(json: string): boolean {
    const sender: ((json: string) => boolean) | null = this.rtcSignalSender;
    if (sender === null) {
      return false;
    }
    try {
      return sender(json);
    } catch (err) {
      Logger.warn('rtc signal send failed: ' + ((err as Error).message ?? ''));
      return false;
    }
  }

  /**
   * 是否还值得把连接切到 Tailscale（供自动切路使用）。
   * 连续失败 / 冷却中 / 凭据被拒时返回 false：否则「首选 tailscale」的自动切路
   * 会每 10 秒把一条正常的局域网连接掐掉重试一次，表现为「连上过一会儿就断」。
   */
  canAutoSwitchToTailnet(): boolean {
    // 已经连上就不再自动改线路：用户的要求是「连上了就不用动，除非自己断开」。
    // 以前蜂窝下会等隧道 ready 后主动升级，把一条正在用的连接掐断重连，
    // 表现就是「用着用着突然闪一下连接中」。
    if (this.state === ConnectionState.CONNECTED) {
      return false;
    }
    if (this.tailnetFailureCount >= 2) {
      return false;
    }
    if (Date.now() < this.tailnetBlockedUntil) {
      return false;
    }
    return (AppStorage.get<boolean>('gatewayCredentialRejected') ?? false) === false;
  }

  /** EasyTier 路线当前是否真的可用（供 app 层决定要不要自动切回来） */
  isEasyTierRouteUsable(): boolean {
    return this.easyTierHealthy();
  }

  /** 当前连接是否经 EasyTier 内嵌隧道（供 app 层决定要不要自动切换） */
  isUsingEasyTierRouteNow(): boolean {
    return this.usingEasyTierRoute;
  }

  /** 当前是否跑在 Tailscale 隧道链路上（隧道就绪后的自动切换用） */
  isUsingTailnetRouteNow(): boolean {
    return this.usingTailnetRoute;
  }
  private tailnetAttemptFailed: boolean = false;
  private forceTailnet: boolean = false;
  private lastBearerSwitchAt: number = 0;
  private suppressConnecting: boolean = false;
  private connectRetryTimer: number = 0;
  private tailnetFailureCount: number = 0;
  private lastTailnetEnsureAt: number = 0;
  private tailnetEnsureFailures: number = 0;
  private pairRetryCount: number = 0;
  // 当前连接收到的 hello 里的 gatewayId（每次新建连接清空）
  private helloGatewayIdOwn: string = '';
  // 每次「扫码配对」生成一个独立的主机档案 id（对齐 iOS：新配对=新 profile，绝不覆盖旧主机）
  private pendingPairHostId: string = '';
  /**
   * 用户刚在「切换主机」里显式选中的档案 id。
   * 一台物理网关常有两条档案（局域网 IP 一条、EasyTier/隧道地址一条），
   * 它们的 hello.gatewayId 相同。persistProfile 若按 gatewayId 匹配，会命中「第一条」，
   * 于是把用户选中的另一条覆盖掉并设为活动主机 —— 表现就是「切到别的主机又自动切回来」。
   * 显式选择期间以这个 id 为准，用完即清。
   */
  private explicitHostId: string = '';
  private lastConnectAttemptAt: number = 0;
  // 「连接中」超过 12 秒就自愈：重连成功后 UI 圆点才能从橙色变绿
  private connectingSince: number = 0;
  private lastWatchdogAt: number = 0;
  private connectWatchdogTimer: number = 0;
  private lastActivatedAt: number = 0;
  private altCredentialTried: string[] = [];
  private tailnetBlockedUntil: number = 0;
  /** EasyTier 失败后的冷却截止时间：期间不把它排在第一位，也不等它 ready */
  private easyTierBlockedUntil: number = 0;
  /** 连续失败次数：用于递增冷却，避免 EasyTier 明明没对端却一直抢着当首选 */
  private easyTierFailureCount: number = 0;
  /** 等 EasyTier ready 再切端点（蜂窝首选 EasyTier 时用，最多 5s） */
  private easyTierSwitchTimer: number = 0;
  private easyTierSwitchTries: number = 0;
  private easyTierSwitchTarget: string = '';
  private bearerPollTimer: number = 0;
  /** 切蜂窝后等隧道就绪再切终点的轮询（隧道没起来时先把现有连接保住） */
  private tailnetSwitchTimer: number = 0;
  private tailnetRouteRetries: number = 0;
  private tailnetNameCandidates: string[] = [];
  private tailnetNameIdx: number = 0;
  private tailnetSwitchTries: number = 0;
  private tailnetEnablerCalled: boolean = false;
  private tailnetEnabler: () => void = () => {};
  private usingTailnetRoute: boolean = false;
  /** 切换 Tailscale 时待尝试的候选（一台失败自动试下一台，避免一轮失败就退回局域网）。 */
  private pendingTailnetCandidates: string[] = [];
  private tunnelWaitCount: number = 0;

  /** 内嵌隧道是否就绪（开关打开且 Running） */
  /** Tailscale 就绪后：把当前直连切成隧道路径（仅当策略需要隧道时） */
  reconnectViaTailnet(): void {
    if (!this.tailnetReady()) {
      return;
    }
    // Wi-Fi 下默认保持局域网直连：只有用户显式首选 Tailscale，或蜂窝下才自动切隧道。
    // 否则隧道一就绪就把同 Wi-Fi 直连改写成 tsnet，表现为「选局域网/自动都变回 Tailscale」。
    const preferredRouteNow: string = AppStorage.get<string>('preferredRoute') ?? '';
    if (this.networkBearer !== 'cellular' && preferredRouteNow !== 'tailscale') {
      Logger.info('tailnet ready but keep direct route (preferred=' + preferredRouteNow +
        ' bearer=' + this.networkBearer + ')');
      return;
    }
    if (this.state !== ConnectionState.CONNECTED && this.state !== ConnectionState.CONNECTING) {
      return;
    }
    if (this.usingTailnetRoute || this.tailnetAttemptFailed) {
      return;
    }
    const profile: GatewayProfile | null = this.currentProfile;
    if (profile === null || !this.isLocalEndpoint(profile.wsUrl)) {
      return;
    }
    // 必须先从 netmap 里发现真实网关节点名，猜名字会导致「一直连不上」的循环
    const discoveredPeer: string = (AppStorage.get<string>('tailnetGatewayPeerName') ?? '').trim();
    if (discoveredPeer.length === 0) {
      return;
    }
    // 局域网地址不能原地重连，必须换成 tailnet 入口（wss://<gateway>.ts.net/ws/mobile）
    const target: string = this.tailnetCandidateUrl();
    Logger.info('tailnet switch check idx=' + this.tailnetNameIdx + ' target=' + target);
    if (target === profile.wsUrl || !this.isTailnetAddress(target)) {
      // ts.net 后缀可能还没发布出来：最多重试 10 次（每秒一次）
      if (this.tailnetRouteRetries < 10) {
        this.tailnetRouteRetries += 1;
        Logger.info('tailnet endpoint not ready, retry ' + this.tailnetRouteRetries);
        setTimeout(() => {
          this.reconnectViaTailnet();
        }, 1000);
      } else {
        this.tailnetRouteRetries = 0;
        Logger.warn('tailnet ready but no tailnet endpoint available for ' + profile.wsUrl);
      }
      return;
    }
    this.tailnetRouteRetries = 0;
    Logger.info('tailnet ready, switch endpoint ' + profile.wsUrl + ' -> ' + target);
    this.forceTailnet = true;
    this.switchEndpoint(target);
  }

  /** 两条保存记录是否指向同一台网关（重复配对产生的记录） */
  private sameGatewayRecord(a: SavedGateway, b: SavedGateway): boolean {
    if (a.id === b.id) {
      return true;
    }
    if (a.relayNodeId.length > 0 && b.relayNodeId.length > 0 && a.relayNodeId === b.relayNodeId) {
      return true;
    }
    const hostOf = (url: string): string => {
      let h: string = url;
      const scheme: number = h.indexOf('://');
      if (scheme >= 0) {
        h = h.substring(scheme + 3);
      }
      const slash: number = h.indexOf('/');
      if (slash >= 0) {
        h = h.substring(0, slash);
      }
      const colon: number = h.indexOf(':');
      if (colon >= 0) {
        h = h.substring(0, colon);
      }
      return h;
    };
    if (a.name.length > 0 && a.name === b.name && hostOf(a.wsUrl) !== '' && hostOf(b.wsUrl) !== '') {
      return true;
    }
    return false;
  }

  /** 401 时从重复主机记录里借一份仍有效的凭据，写回当前主机后重连 */
  private mergeSiblingCredentials(): boolean {
    const active: SavedGateway | null = CredentialStore.get().load();
    if (active === null) {
      return false;
    }
    for (const rec of CredentialStore.get().list()) {
      if (rec.id === active.id || !this.sameGatewayRecord(active, rec)) {
        continue;
      }
      const hasCredential: boolean = rec.token.length > 0 || rec.accessToken.length > 0 || rec.pairCode.length > 0;
      if (!hasCredential) {
        continue;
      }
      if (rec.token === active.token && rec.accessToken === active.accessToken && rec.pairCode === active.pairCode) {
        continue;
      }
      const merged: SavedGateway = {
        id: active.id,
        name: active.name,
        wsUrl: active.wsUrl,
        endpoints: active.endpoints,
        pairCode: rec.pairCode.length > 0 ? rec.pairCode : active.pairCode,
        token: rec.token.length > 0 ? rec.token : active.token,
        relayNodeId: active.relayNodeId.length > 0 ? active.relayNodeId : rec.relayNodeId,
        relayAgentPubKey: active.relayAgentPubKey,
        inviteToken: rec.inviteToken.length > 0 ? rec.inviteToken : active.inviteToken,
        accessToken: rec.accessToken.length > 0 ? rec.accessToken : active.accessToken,
        pairedAt: active.pairedAt,
        lastConnectedAt: Date.now(),
        alias: active.alias,
        deviceKind: active.deviceKind
      };
      CredentialStore.get().update(merged);
      Logger.info('credential merge: borrowed tokens from sibling host ' + rec.id);
      return true;
    }
    return false;
  }

  /**
   * 当前这台网关「自己在配对时下发/记录过」的 tailnet 端点。
   * 入口必须唯一对应正在连的网关：以前是去 netmap 里按顺序挑一台（会挑到另一台 win 节点），
   * 结果蜂窝下拨的是别的机器的 100.x 地址，连上一秒就被对端关掉。
   */
  private tailnetEndpointFromRecord(): string {
    const pool: string[] = [];
    const profile: GatewayProfile | null = this.currentProfile;
    if (profile !== null) {
      pool.push(profile.wsUrl);
    }
    const saved: SavedGateway | null = CredentialStore.get().load();
    if (saved !== null) {
      // 这台网关上一次真正连通过的端点（按 gatewayId 记在档案里）最可信，排在最前
      if (saved.preferredEndpoint !== undefined && saved.preferredEndpoint.length > 0) {
        pool.push(saved.preferredEndpoint);
      }
      pool.push(saved.wsUrl);
      const list: string[] = saved.endpoints !== undefined ? saved.endpoints : [];
      for (const one of list) {
        pool.push(one);
      }
    }
    const invalid: string[] = this.invalidTailnetList();
    for (const url of pool) {
      if (!this.isTailnetAddress(url)) {
        continue;
      }
      let normalized: string = '';
      const ipMatch = /^wss?:\/\/(100\.\d+\.\d+\.\d+)(:\d+)?/.exec(url);
      if (ipMatch !== null) {
        const port: string = ipMatch[2] !== undefined ? ipMatch[2] : ':3081';
        normalized = 'ws://' + ipMatch[1] + port + '/ws/mobile';
      } else {
        const dnsMatch = /^wss?:\/\/([a-z0-9][a-z0-9.-]*\.ts\.net)/i.exec(url);
        if (dnsMatch !== null) {
          normalized = 'wss://' + dnsMatch[1] + '/ws/mobile';
        }
      }
      if (normalized.length === 0) {
        continue;
      }
      if (invalid.indexOf(normalized) >= 0 || invalid.indexOf(url) >= 0) {
        Logger.warn('skip blacklisted tailnet endpoint for this host: ' + normalized);
        continue;
      }
      return normalized;
    }
    return '';
  }

  /** 计算下一个 tailnet 候选入口（wss://<name>.ts.net/ws/mobile）；无后缀时返回空串 */
  /** 网关自己上报的 tailnet IP 入口（ws://100.x:3081）：比历史 wss 域名可靠。 */
  private gatewayTailnetIpUrl(): string {
    const pool: string[] = [];
    const profile: GatewayProfile | null = this.currentProfile;
    if (profile !== null) {
      pool.push(profile.wsUrl);
    }
    const saved: SavedGateway | null = CredentialStore.get().load();
    if (saved !== null) {
      if (saved.preferredEndpoint !== undefined) {
        pool.push(saved.preferredEndpoint);
      }
      pool.push(saved.wsUrl);
      if (saved.endpoints !== undefined) {
        for (const one of saved.endpoints) {
          pool.push(one);
        }
      }
    }
    for (const one of this.allEndpoints) {
      pool.push(one);
    }
    for (const url of pool) {
      const match = /^wss?:\/\/(100\.\d+\.\d+\.\d+)(?::(\d+))?/.exec(url);
      if (match !== null) {
        const port: string = match[2] !== undefined ? match[2] : '3081';
        return 'ws://' + match[1] + ':' + port + '/ws/mobile';
      }
    }
    return '';
  }

  /** 依次尝试的 tailnet 候选：网关自报 IP → 当前节点名 → 全部在线网关 peer IP → 记录/合成。 */
  private tailnetCandidateUrls(): string[] {
    const out: string[] = [];
    const add = (url: string): void => {
      if (url.length > 0 && out.indexOf(url) < 0) {
        out.push(url);
      }
    };
    add(this.gatewayTailnetIpUrl());
    const dns: string = (AppStorage.get<string>('tailnetGatewayDnsName') ?? '').trim();
    if (dns.length > 0) {
      add('wss://' + dns + '/ws/mobile');
    }
    const singleIp: string = (AppStorage.get<string>('tailnetGatewayIp') ?? '').trim();
    if (singleIp.length > 0) {
      add('ws://' + singleIp + ':3081/ws/mobile');
    }
    const ips: string = AppStorage.get<string>('tailscaleGwPeerIps') ?? '';
    for (const one of ips.split(',')) {
      const ip: string = one.trim();
      if (ip.length > 0) {
        add('ws://' + ip + ':3081/ws/mobile');
      }
    }
    add(this.tailnetUrlFromApp());
    add(this.tailnetEndpointFromRecord());
    Logger.info('tailnet candidates=' + out.join(' | '));
    return out;
  }

  private tailnetCandidateUrl(): string {
    // 网关自己上报的 tailnet IP（如 ws://100.65.103.75:3081）最可靠：tsnet 代理可直接拨。
    const gatewayIp: string = this.gatewayTailnetIpUrl();
    if (gatewayIp.length > 0) {
      Logger.info('tailnet endpoint from gateway advertisement: ' + gatewayIp);
      return gatewayIp;
    }
    // 其次用 tsnet 状态里「实际发现的网关节点」(tailnetGatewayDnsName)：
    // 历史配对记录里可能存着 dsh-gateway 这种合成名（tailnet 里并不存在），
    // 拿它去拨 tsnet 会立刻失败并被判「tailnet unreachable」，切换就永远回到局域网。
    const knownDns: string = (AppStorage.get<string>('tailnetGatewayDnsName') ?? '').trim();
    if (knownDns.length > 0) {
      Logger.info('tailnet endpoint from tsnet peer: ' + knownDns);
      return 'wss://' + knownDns + '/ws/mobile';
    }
    const gwIpKnown: string = (AppStorage.get<string>('tailnetGatewayIp') ?? '').trim();
    if (gwIpKnown.length > 0) {
      return 'ws://' + gwIpKnown + ':3081/ws/mobile';
    }
    // 退而求其次：网关记录里上一次连通过的 tailnet 端点
    const fromRecord: string = this.tailnetEndpointFromRecord();
    if (fromRecord.length > 0) {
      Logger.info('tailnet endpoint from gateway record: ' + fromRecord);
      return fromRecord;
    }
    const suffix: string = this.cleanTailnetSuffix();
    if (suffix.length === 0) {
      return '';
    }
    // 网关 helper 只监听明文 ws://<tailnetIP>:3081，走 tsnet 代理拨这个地址
    const gwIp: string = (AppStorage.get<string>('tailnetGatewayIp') ?? '').trim();
    if (gwIp.length > 0) {
      return 'ws://' + gwIp + ':3081/ws/mobile';
    }
    if (this.tailnetNameCandidates.length === 0) {
      const candidates: string[] = [];
      const configured: string = (AppStorage.get<string>('tailnetGatewayDnsName') ?? '').trim() ||
        (AppStorage.get<string>('tailnetGatewayPeerName') ?? '').trim();
      if (configured.length > 0) {
        candidates.push(configured);
      }
      candidates.push('dsh-gateway-win.' + suffix, 'dsh-gateway-mac.' + suffix, 'dsh-gateway-linux.' + suffix, 'dsh-gateway.' + suffix);
      this.tailnetNameCandidates = candidates;
      this.tailnetNameIdx = 0;
    }
    const name: string = this.tailnetNameCandidates[Math.min(this.tailnetNameIdx, this.tailnetNameCandidates.length - 1)];
    return 'wss://' + name + '/ws/mobile';
  }

  /** 切换到下一个 tailnet 候选入口（失败重试用） */
  private switchToNextTailnetCandidate(): void {
    if (this.tailnetNameCandidates.length === 0) {
      this.tailnetCandidateUrl();
    }
    if (this.tailnetNameIdx < this.tailnetNameCandidates.length - 1) {
      this.tailnetNameIdx += 1;
    }
    const target: string = this.tailnetCandidateUrl();
    if (target.length === 0) {
      return;
    }
    Logger.info('tailnet candidate -> ' + target);
    this.forceTailnet = true;
    this.switchEndpoint(target);
  }

  private tailnetReady(): boolean {
    if ((AppStorage.get<boolean>('tsnetFastReady') ?? false) === true) {
      return true;
    }
    // 轻量引擎还没起来时退回 tsd 引擎的就绪状态（兼容旧行为）
    return (AppStorage.get<string>('tailscaleStage') ?? '') === 'ready' &&
      (AppStorage.get<boolean>('tscaleFastOnly') ?? false) === false;
  }

  /** 用户在 Tailscale 页配置的网关 tailnet 地址（host:port），返回 ws 地址 */
  private configuredTailnetEndpoint(): string {
    const target: string = PreferencesStore.get().getString('tailnetGatewayTarget', '').trim();
    if (target.length === 0) {
      return '';
    }
    const withPort: string = target.indexOf(':') >= 0 ? target : target + ':3081';
    return 'ws://' + withPort;
  }
  private tailnetProxyPort: number = 18080;
  private relayAgentPubKey: string = '';
  private deviceIdCache: string = '';
  private currentProfile: GatewayProfile | null = null;
  private handshakeHello: boolean = false;
  private handshakePaired: boolean = false;
  private handshakeNeedsPair: boolean = false;
  private handshakeActivated: boolean = false;
  private reconnectTimer: number = 0;
  private reconnectAttempt: number = 0;
  /** 连续自动重连达上限后暂停，等网络变化 / 用户手动重连再恢复 */
  private autoRetryExhausted: boolean = false;
  /** 已应用的网关 EasyTier 参数指纹（network|secret|gatewayIpv4），避免每次连上都重启引擎 */
  private easytierConfigFingerprint: string = '';
  private intentionalClose: boolean = false;
  /** 独立 RTC 信令连接参数（每次 connect 重算；null=本次不协商） */
  /**
   * 最近一次 hello 里网关下发的端点。
   * 连接方式列表必须只看这个：allEndpoints 是跨次累积并持久化的历史池，
   * Cloudflare quick tunnel 每次重启都换 URL，旧地址会一直堆在里面，
   * 导致「网关没配公网/Cloudflare，列表里却显示」——点了当然切不过去。
   */
  private helloEndpointsNow: string[] = [];
  /**
   * 网关 easytier-config 帧里下发的网关虚拟网地址（如 10.144.144.1）。
   * 非空表示「网关侧确实配了 EasyTier」，与手机侧引擎此刻是否 READY 无关：
   * 连接方式列表要展示的是「配了没有」，而不是「引擎这一秒连上没有」。
   */
  private gatewayEasytierIpv4: string = '';
  private rtcPlan: RtcSocketPlan | null = null;
  /** 业务流量是否已切到 DataChannel（主 WS 已静默关闭，状态仍 connected） */
  private rtcActive: boolean = false;
  private rtcHeartbeatTimer: number = 0;
  private lastRtcFrameAt: number = 0;
  /** 最近打开过的会话：RTC 切换后要按会话重新 subscribe/history（新连接没有旧订阅） */
  private openSessionIds: string[] = [];
  /** 网关 hello 是否宣告支持 webrtc-upgrade-v1（未宣告时不要开 RTC 信令连接） */
  private rtcAdvertised: boolean = false;
  private reconnectEnabled: boolean = false;
  // 心跳保活（对齐参考实现：20s 发 ping，60s 无帧判死）
  private heartbeatTimer: number = 0;
  private lastFrameAt: number = 0;
  // 网络类型感知（局域网优先 / 蜂窝自动切公网）
  private allEndpoints: string[] = [];
  private networkBearer: string = 'unknown';
  private netListening: boolean = false;
  private netConnection: connection.NetConnection | null = null;

  /**
   * 当前实际链路：lan / tailscale / easytier / public。
   * 设置页的「连接方式」与连接状态标签都以它为准，避免「网关地址是 A、方式却显示 B」。
   */
  private routeKindOf(profile: GatewayProfile): string {
    if (this.usingEasyTierRoute) {
      return 'easytier';
    }
    if (this.usingTailnetRoute) {
      return 'tailscale';
    }
    // 路线标记可能已被失败处理清掉，但「地址本身属于哪条线路」是稳定的：
    // EasyTier 虚拟网地址、tailnet 地址都不算局域网。以前只按标记判断，
    // 标记被清掉后就会退回 isLocalEndpoint → 隧道地址不算 local → 误判成「公网」。
    try {
      if (this.endpointTunnelDetector(profile.wsUrl)) {
        return 'easytier';
      }
    } catch (detectErr) {
    }
    if (this.isTailnetAddress(profile.wsUrl)) {
      return 'tailscale';
    }
    if (this.isCloudflareEndpoint(profile.wsUrl)) {
      return 'cloudflare';
    }
    if (profile.relayNodeId !== undefined && profile.relayNodeId.length > 0) {
      return 'public';
    }
    return this.isLocalEndpoint(profile.wsUrl) ? 'lan' : 'public';
  }

  /** 判定端点是否属于局域网/本机（对齐 dsh-mobile 的 GatewayIdentity.isLocal） */
  private isLocalEndpoint(url: string): boolean {
    // Tailscale 的 100.64/10 是隧道地址，不是局域网：分类错了会导致蜂窝下把它当成
    // 「不可达的局域网」直接丢弃（表现为蜂窝完全连不上，Wi-Fi 正常）。
    if (this.isTailnetAddress(url)) {
      return false;
    }
    // EasyTier 虚拟网地址走应用内引擎的本地转发，蜂窝下同样可达，不能按局域网丢弃。
    try {
      if (this.endpointTunnelDetector(url)) {
        return false;
      }
    } catch (detectErr) {
      Logger.warn('tunnel detector failed: ' + JSON.stringify(detectErr));
    }
    let host: string = url;
    const schemeAt: number = host.indexOf('://');
    if (schemeAt >= 0) {
      host = host.substring(schemeAt + 3);
    }
    const slash: number = host.indexOf('/');
    if (slash >= 0) {
      host = host.substring(0, slash);
    }
    const at: number = host.lastIndexOf('@');
    if (at >= 0) {
      host = host.substring(at + 1);
    }
    if (host.startsWith('[')) {
      const close: number = host.indexOf(']');
      host = close > 1 ? host.substring(1, close) : host;
    } else {
      const colon: number = host.indexOf(':');
      if (colon >= 0) {
        host = host.substring(0, colon);
      }
    }
    host = host.toLowerCase();
    // EasyTier 默认虚拟网段（10.144.144.0/24）：即使引擎没开/未就绪也不能当局域网，
    // 否则「连接方式 → 局域网」会选中 EasyTier 虚拟 IP，连不上再回退到 Tailscale。
    if (host.startsWith('10.144.144.')) {
      return false;
    }
    if (host === 'localhost' || host === '::1' || host.endsWith('.local')) {
      return true;
    }
    if (host.indexOf(':') >= 0 && (host.startsWith('fc') || host.startsWith('fd') || host.startsWith('fe80:'))) {
      return true;
    }
    const parts: string[] = host.split('.');
    if (parts.length !== 4) {
      return false;
    }
    const nums: number[] = [];
    for (const part of parts) {
      const value: number = Number(part);
      if (!Number.isInteger(value) || value < 0 || value > 255) {
        return false;
      }
      nums.push(value);
    }
    // 10/8、127/8、100.64/10（含 Tailscale）、192.168/16、172.16/12、169.254/16
    return nums[0] === 10 || nums[0] === 127 ||
      (nums[0] === 100 && nums[1] >= 64 && nums[1] <= 127) ||
      (nums[0] === 192 && nums[1] === 168) ||
      (nums[0] === 172 && nums[1] >= 16 && nums[1] <= 31) ||
      (nums[0] === 169 && nums[1] === 254);
  }

  /** 本机所有网络的 IPv4 /24 前缀（Wi-Fi/蜂窝/内部接口都收集；用于判断端点是否同网段）。 */
  private localIpv4Subnets(): string[] {
    const out: string[] = [];
    const push = (addr: string): void => {
      if (addr.length === 0 || addr.indexOf(':') >= 0 || addr.indexOf('127.') === 0) {
        return;
      }
      const at: number = addr.lastIndexOf('.');
      if (at <= 0) {
        return;
      }
      const subnet: string = addr.substring(0, at);
      if (out.indexOf(subnet) < 0) {
        out.push(subnet);
      }
    };
    try {
      const nets: connection.NetHandle[] = connection.getAllNetsSync();
      for (const net of nets) {
        try {
          const props: connection.ConnectionProperties = connection.getConnectionPropertiesSync(net);
          const links: connection.LinkAddress[] = props.linkAddresses === undefined ? [] : props.linkAddresses;
          for (const link of links) {
            if (link.address !== undefined && link.address.address.length > 0) {
              push(link.address.address);
            }
          }
        } catch (netErr) {
        }
      }
    } catch (allErr) {
    }
    if (out.length === 0) {
      const fallback: string = this.localIpv4Subnet();
      if (fallback.length > 0) {
        out.push(fallback);
      }
    }
    return out;
  }

  /** 本机在当前网络下的 IPv4 /24 前缀（如 192.168.0）；拿不到时返回空串。 */
  private localIpv4Subnet(): string {
    try {
      const net: connection.NetHandle = connection.getDefaultNetSync();
      if (net === undefined || net.netId === 0) {
        return '';
      }
      const props: connection.ConnectionProperties = connection.getConnectionPropertiesSync(net);
      const links: connection.LinkAddress[] = props.linkAddresses === undefined ? [] : props.linkAddresses;
      for (const link of links) {
        const addr: string = link.address === undefined ? '' : link.address.address;
        const at: number = addr.lastIndexOf('.');
        if (at > 0 && addr.indexOf(':') < 0 && addr.indexOf('127.') !== 0) {
          return addr.substring(0, at);
        }
      }
    } catch (err) {
    }
    return '';
  }

  /**
   * 端点是否与手机当前所在网段一致（/24）。
   * 为什么要判：换过主机/换过 Wi-Fi 后，保存的局域网地址可能是**别的网段**的
   * （例如手机在 192.168.0.x，端点还停在 192.168.3.187）——它照样是私有 IP，
   * 但物理不可达。若仍按「局域网直连」处理，就会一直拨一个不存在的主机，
   * 而且因此跳过内嵌隧道，表现为「切回旧主机/换网络后怎么都连不上」。
   * 拿不到本机网段时返回 true（保持旧行为，不误伤）。
   */
  private sameSubnetAsPhone(url: string): boolean {
    // 用「本机所有网段的集合」判断：手机可能同时有 Wi-Fi（192.168.x）和内部接口（172.17.x），
    // 只看默认网的话会把同 Wi-Fi 的网关误判成不同网段，导致局域网直连被跳过、回退 Tailscale。
    const mine: string[] = this.localIpv4Subnets();
    if (mine.length === 0) {
      return true;
    }
    const theirs: string = this.endpointSubnet(url);
    if (theirs.length === 0) {
      return true;
    }
    return mine.indexOf(theirs) >= 0;
  }

  /** 端点所在 /24 前缀（ws://a.b.c.d:port → a.b.c） */
  private endpointSubnet(url: string): string {
    const start: number = url.indexOf('://') >= 0 ? url.indexOf('://') + 3 : 0;
    const rest: string = url.substring(start);
    const end: number = rest.indexOf('/') >= 0 ? rest.indexOf('/') : rest.length;
    let host: string = rest.substring(0, end);
    const colon: number = host.indexOf(':');
    if (colon >= 0) {
      host = host.substring(0, colon);
    }
    const at: number = host.lastIndexOf('.');
    return at > 0 ? host.substring(0, at) : '';
  }

  /** 读取当前默认网络类型：wifi / cellular / other */
  private detectNetworkBearer(): string {
    // 以系统「默认网络」为准：Wi-Fi 还连着但已无互联网、流量实际走蜂窝时，
    // 默认网会是蜂窝。以前先扫 getAllNetsSync，只要还有 Wi-Fi 就返回 wifi，
    // 于是切到蜂窝后 bearer 仍是 wifi → RTC Auto 策略不尝试、选路也按 Wi-Fi 排。
    try {
      const net: connection.NetHandle = connection.getDefaultNetSync();
      if (net !== undefined && net.netId !== 0) {
        const caps: connection.NetCapabilities = connection.getNetCapabilitiesSync(net);
        const bearers: number[] = caps.bearerTypes === undefined ? [] : caps.bearerTypes;
        if (bearers.indexOf(connection.NetBearType.BEARER_WIFI) >= 0) {
          return 'wifi';
        }
        if (bearers.indexOf(connection.NetBearType.BEARER_CELLULAR) >= 0) {
          return 'cellular';
        }
        return 'other';
      }
    } catch (defaultErr) {
    }
    // 默认网不可用时再退回全量扫描（老系统 / 启动瞬间）。
    try {
      const nets: connection.NetHandle[] = connection.getAllNetsSync();
      let cellular: boolean = false;
      for (const one of nets) {
        try {
          const capsOne: connection.NetCapabilities = connection.getNetCapabilitiesSync(one);
          const bearersOne: number[] = capsOne.bearerTypes === undefined ? [] : capsOne.bearerTypes;
          if (bearersOne.indexOf(connection.NetBearType.BEARER_WIFI) >= 0) {
            return 'wifi';
          }
          if (bearersOne.indexOf(connection.NetBearType.BEARER_CELLULAR) >= 0) {
            cellular = true;
          }
        } catch (oneErr) {
        }
      }
      return cellular ? 'cellular' : 'other';
    } catch (allErr) {
      return 'unknown';
    }
  }

  /**
   * 按网络类型给候选端点排序：
   * - Wi-Fi / 其他：局域网优先（低延迟，不走公网）
   * - 蜂窝：公网优先（局域网地址此时不可达）
   */
  private orderEndpoints(list: string[]): string[] {
    const unique: string[] = [];
    for (const one of list) {
      if (unique.indexOf(one) < 0) {
        unique.push(one);
      }
    }
    // 对齐 iOS：完全尊重网关下发的顺序（Cloudflare → ts.net → 局域网），
    // 客户端只做两类必要调整，不擅自改变「网关认为的优劣次序」：
    //   1) 蜂窝下把局域网地址挪到最后（物理不可达，避免白等超时）；
    //   2) 局域网内部把「与本机同 /24」的排前面（旧网络残留地址不拖慢首连）。
    const allLocals: string[] = unique.filter((one: string) => this.isLocalEndpoint(one));
    const mySubnet: string = this.localIpv4Subnet();
    const sameSubnet: string[] = mySubnet.length === 0 ? []
      : allLocals.filter((one: string) => this.endpointSubnet(one) === mySubnet);
    const otherSubnet: string[] = mySubnet.length === 0 ? allLocals
      : allLocals.filter((one: string) => this.endpointSubnet(one) !== mySubnet);
    const locals: string[] = sameSubnet.concat(otherSubnet);
    const result: string[] = [];
    for (const one of unique) {
      if (this.isLocalEndpoint(one)) {
        continue;
      }
      result.push(one);
    }
    // 线路分档：EasyTier → Tailscale → 公网（Cloudflare 等）；Wi-Fi 下同网段局域网排最前。
    // 任一线路连续失败 3 次会进入 60 秒冷却，这里统一把冷却中的线路挪到队尾，
    // 于是「EasyTier 不通 → 换 Tailscale → 还不通 → 换公网」，不在同一条线上死磕。
    const easyTier: string[] = result.filter((one: string) => this.isEasyTierEndpoint(one));
    const tailnet: string[] = result.filter((one: string) => this.isTailnetAddress(one));
    const publics: string[] = result.filter((one: string) =>
      !this.isEasyTierEndpoint(one) && !this.isTailnetAddress(one));
    const preferred: string = AppStorage.get<string>('preferredRoute') ?? '';
    let order: string[] = this.networkBearer === 'cellular' ? [] : locals.slice();
    // 用户显式选择的连接方式必须优先于默认的 EasyTier 优先，否则「切换 Tailscale/公网」永远被 EasyTier 抢回去。
    if (preferred === 'tailscale') {
      order = order.concat(tailnet, publics, easyTier);
    } else if (preferred === 'public') {
      order = order.concat(publics, tailnet, easyTier);
    } else if (preferred === 'easytier') {
      order = order.concat(easyTier, tailnet, publics);
    } else {
      // 自动：局域网优先（同一 Wi-Fi 直接走 LAN/EasyTier），其余网络 Tailscale → 公网。
      if (this.networkBearer === 'cellular') {
        // Tailscale 优先，其次公网（Cloudflare 等）；EasyTier 只兜底。
        order = order.concat(tailnet, publics, easyTier);
      } else {
        // 蜂窝和 WiFi 统一：Tailscale 优先，其次公网（Cloudflare 等），EasyTier 只作兜底
        order = order.concat(tailnet, publics, easyTier);
      }
    }
    return this.preferHealthyRoutes(order);
  }

  /** 把「冷却中」的线路排到队尾（全部冷却时保持原顺序兜底，不做空列表死锁）。 */
  private preferHealthyRoutes(order: string[]): string[] {
    const healthy: string[] = [];
    const used: string[] = [];
    for (const url of order) {
      if (this.routeExhausted.has(this.kindOfUrl(url))) {
        used.push(url);
      } else {
        healthy.push(url);
      }
    }
    if (healthy.length > 0) {
      return healthy.concat(used);
    }
    // 本轮所有线路都试满 3 次仍不通 —— 开新一轮，从第一条重来。
    // 连续 3 轮都不通就彻底停手：圆点保持灰色（断开），等换网或手动重连再恢复。
    this.routeRounds += 1;
    this.routeExhausted.clear();
    this.kindFailures.clear();
    if (this.routeRounds >= GatewayClient.ROUTE_MAX_ROUNDS) {
      this.autoRetryExhausted = true;
      AppStorage.setOrCreate<boolean>('autoRetryExhausted', true);
      AppStorage.setOrCreate<string>('pairingHint', '所有线路都不通，已停止自动重试（换网络或手动重连会恢复）');
      Logger.warn('all routes failed in ' + GatewayClient.ROUTE_MAX_ROUNDS + ' rounds, stop auto retry');
      this.publish(ConnectionState.FAILED);
      return order;
    }
    Logger.warn('all routes exhausted, start round ' + (this.routeRounds + 1));
    return order;
  }

  /** 连接状态看门狗：长时间停在「连接中」时用已保存凭据自愈一次 */
  private startConnectWatchdog(): void {
    if (this.connectWatchdogTimer !== 0) {
      return;
    }
    this.connectWatchdogTimer = setInterval(() => {
      // 只有「卡在连接中」才需要看门狗；已连接/已断开时这个 tick 什么都不做。
      // 后台也跳过：后台不做自愈，回前台重连时会重新走连接流程。
      if (this.connectingSince === 0 || this.state !== ConnectionState.CONNECTING) {
        return;
      }
      if (this.shouldStayQuiet()) {
        return;
      }
      const stuckFor: number = Date.now() - this.connectingSince;
      if (stuckFor < 12000 || Date.now() - this.lastWatchdogAt < 15000) {
        return;
      }
      if (!this.reconnectEnabled && this.pendingPairHostId.length === 0) {
        return;
      }
      this.lastWatchdogAt = Date.now();
      Logger.warn('STATE_WATCHDOG stuck in connecting ' + stuckFor + 'ms, reconnect with saved credentials');
      this.connectingSince = Date.now();
      if (!this.autoConnect()) {
        this.reconnectBest();
      }
    }, 5000);
  }

  /** 注册网络类型监听（只注册一次） */
  private ensureNetworkMonitor(): void {
    this.startConnectWatchdog();
    if (this.netListening) {
      return;
    }
    this.netListening = true;
    this.networkBearer = this.detectNetworkBearer();
    AppStorage.setOrCreate<string>('networkBearer', this.networkBearer);
    try {
      const netConn: connection.NetConnection = connection.createNetConnection();
      this.netConnection = netConn;
      netConn.on('netCapabilitiesChange', (data: connection.NetCapabilityInfo) => {
        this.handleNetworkChange(data);
      });
      netConn.register((err: BusinessError) => {
        if (err) {
          Logger.warn('network monitor register failed: ' + JSON.stringify(err));
        }
      });
      // 事件可能延迟/丢失：每 5 秒兜底轮询一次网络类型（正常切换靠 netCapabilitiesChange 事件，
      // 轮询只在事件丢失时纠正，没必要更密——更密纯属耗电）。
      if (this.bearerPollTimer === 0) {
        this.bearerPollTimer = setInterval(() => {
          // 后台不轮询：省电。后台网络变化由系统事件通知；回到前台 5 秒内会自检纠偏。
          if (this.shouldStayQuiet()) {
            return;
          }
          const polled: string = this.detectNetworkBearer();
          if (polled !== this.networkBearer && (polled === 'wifi' || polled === 'cellular')) {
            Logger.info('network poll detected ' + this.networkBearer + ' -> ' + polled);
            this.applyBearer(polled);
          }
        }, 5000);
      }
    } catch (err) {
      Logger.warn('network monitor unavailable: ' + String(err));
    }
  }

  /** 应用新的网络类型：切换端点并重连（事件与轮询共用） */
  private applyBearer(next: string): void {
    const previous: string = this.networkBearer;
    if (next === previous) {
      return;
    }
    const now: number = Date.now();
    if (now - this.lastBearerSwitchAt < 3000) {
      return;
    }
    this.lastBearerSwitchAt = now;
    this.networkBearer = next;
    // 换网络是一次全新的机会：清掉自动重连的失败计数与暂停状态
    this.resetAutoRetry();
    this.tailnetFailureCount = 0;
    this.tailnetAttemptFailed = false;
    this.tailnetBlockedUntil = 0;
    // EasyTier 的失败计数也必须清掉：Wi-Fi 下的失败（比如局域网对端不可达、401）
    // 不代表蜂窝下也不行。不清的话 failureCount 会一直 ≥2，easyTierHealthy() 恒为 false，
    // 冷却最长 5 分钟 —— 表现就是「出门切蜂窝之后 EasyTier 再也用不了」。
    this.easyTierFailureCount = 0;
    this.easyTierBlockedUntil = 0;
    this.clearEasyTierSwitchTimer();
    // 线路级别的冷却也一起清掉：换网是新机会，不该带着上一条网络的失败状态
    this.kindFailures.clear();
    this.routeExhausted.clear();
    this.routeRounds = 0;
    // 换了网络（例如从家里 Wi-Fi 切到蜂窝）：之前判死的隧道域名给它一次重试机会。
    // 这是唯一会清空该黑名单的时机，避免「局域网一连上就把死域名放回来」的循环。
    this.clearInvalidTailnetForActiveHost();
    AppStorage.setOrCreate<string>('networkBearer', next);
    Logger.info('network bearer ' + previous + ' -> ' + next);
    // 换网络后先让两个内嵌引擎重新绑定 socket（它们都会自动重新打洞/连中继），
    // 再走下面的端点重排与重连；不重启引擎的话会一直抱着已失效的链路，
    // 表现就是「切了网络以后怎么都连不上，只能杀 App 重开」。
    if (this.usingEasyTierRoute || AppStorage.get<boolean>('easyTierEnabled') === true) {
      try {
        this.easytierRebinder();
      } catch (rebindErr) {
        Logger.warn('easytier rebind failed: ' + JSON.stringify(rebindErr));
      }
    }
    // 只有「当前真的跑在隧道上」才重建：否则每次 Wi-Fi/蜂窝 抖动都会重启一次引擎，
    // 隧道会因此被主动掐断，表现出来就是「时不时断一下、圆点变灰」。
    if (this.usingTailnetRoute) {
      try {
        this.tailnetRebinder();
      } catch (tunnelRebindErr) {
        Logger.warn('tailnet rebind failed: ' + JSON.stringify(tunnelRebindErr));
      }
    }
    const profile: GatewayProfile | null = this.currentProfile;
    if (this.allEndpoints.length === 0 || profile === null) {
      return;
    }
    // 已经在隧道链路上时，切 Wi-Fi/蜂窝不需要重连：tsnet 会自行换底层路径，
    // 强行重连会踢掉正在传输的 WebSocket，表现为「连上又断、反复重试」。
    const connectedNow: boolean = this.state === ConnectionState.CONNECTED && this.ws !== null;
    if (connectedNow && this.usingTailnetRoute && this.isTailnetAddress(profile.wsUrl)) {
      Logger.info('bearer change to ' + next + ': already on tunnel, keep connection');
      if (next === 'cellular') {
        this.scheduleTailnetSwitchWhenReady();
      }
      return;
    }
    this.forceTailnet = next === 'cellular';
    if (next === 'cellular') {
      if (!this.tailnetEnablerCalled) {
        this.tailnetEnablerCalled = true;
        this.tailnetEnabler();
      }
      // ── 蜂窝下的 EasyTier：只有「已连上对端」才用它 ──
      // 实测：EasyTier 公共中继（public.easytier.top / .cn）在手机上 100% 不可达，
      // 而蜂窝下没有局域网对端，所以引擎必定连不上、白等 5 秒。
      // 因此蜂窝分支只在引擎已经 ready 且真的有对端时才走 EasyTier，
      // 否则直接交给 Tailscale / 公网，不浪费等待时间。
      const easyTierTarget: string | undefined = this.allEndpoints
        .find((one: string) => this.isEasyTierEndpoint(one));
      const easyTierHasPeer: boolean = this.easyTierReady() && this.easyTierPeerCount() > 0;
      const bearerPreferred: string = AppStorage.get<string>('preferredRoute') ?? '';
      const allowEasyTier: boolean = bearerPreferred === 'easytier';
      if (allowEasyTier && easyTierTarget !== undefined && easyTierTarget !== profile.wsUrl && easyTierHasPeer
          && !this.easyTierCoolingDown()) {
        Logger.info('cellular: easytier has peer, switch -> ' + easyTierTarget);
        AppStorage.setOrCreate<string>('pairingHint', '已切换到蜂窝网络，正在使用 EasyTier 私有网…');
        this.suppressConnecting = true;
        this.switchEndpoint(easyTierTarget);
        this.clearTailnetSwitchTimer();
        return;
      }
      if (easyTierTarget !== undefined) {
        Logger.info('cellular: skip easytier (ready=' + (this.easyTierReady() ? '1' : '0') +
          ' peers=' + String(this.easyTierPeerCount()) + '), go tailscale/public');
      }
      // ── 没有 EasyTier（或刚失败过）：退回 Tailscale / 公网 ──
      // 隧道没就绪时别干等：直接先走 Cloudflare 等公网入口，等隧道 ready 再升级过去。
      const ready: boolean = this.tailnetReady();
      AppStorage.setOrCreate<string>('pairingHint', ready
        ? '已切换到蜂窝网络，正在改用 Tailscale 隧道…'
        : '已切换到蜂窝网络，先走公网入口，隧道就绪后自动升级…');
      if (!ready) {
        const publicTarget: string = this.cellularEndpoint(profile.wsUrl);
        if (publicTarget !== profile.wsUrl && !this.isTailnetAddress(publicTarget)) {
          Logger.info('cellular without tailnet, go public first: ' + publicTarget);
          this.suppressConnecting = true;
          this.switchEndpoint(publicTarget);
          this.scheduleTailnetSwitchWhenReady();
          return;
        }
      }
    } else {
      AppStorage.setOrCreate<string>('pairingHint', '已回到 Wi-Fi，正在改用局域网直连…');
      // 只在「当前这台主机」内切回它的局域网入口；绝不能因为列表里第一台主机
      // 有局域网地址就切到别的主机（否则会莫名其妙换主机、看起来像连不上）。
      const activeId: string = CredentialStore.get().activeGatewayId();
      const savedActive: SavedGateway | null = CredentialStore.get().list()
        .find((item: SavedGateway) => item.id === activeId) ?? null;
      let sameGatewayLan: string = '';
      if (savedActive !== null) {
        if (this.isLocalEndpoint(savedActive.wsUrl)) {
          sameGatewayLan = savedActive.wsUrl;
        } else if (savedActive.endpoints !== undefined) {
          for (const one of savedActive.endpoints) {
            if (this.isLocalEndpoint(one)) {
              sameGatewayLan = one;
              break;
            }
          }
        }
      }
      const wifiRestorePreferred: string = AppStorage.get<string>('preferredRoute') ?? '';
      const wifiMayRestoreLan: boolean = wifiRestorePreferred === '' || wifiRestorePreferred === 'lan';
      if (wifiMayRestoreLan && sameGatewayLan.length > 0 && sameGatewayLan !== profile.wsUrl &&
          !this.isLocalEndpoint(profile.wsUrl)) {
        Logger.info('wifi restore same-gateway LAN endpoint ' + sameGatewayLan);
        this.switchEndpoint(sameGatewayLan);
        return;
      }
      // 回到 Wi-Fi 但当前这台网关没有可用局域网地址（例如换了 Wi-Fi、在外面连别人家的 Wi-Fi）：
      // 与蜂窝同序：Tailscale 优先 → 公网（Cloudflare 等）→ EasyTier 兜底。
      // 注意这里不能用 avail 变量（那是 UI 层的），要用本类的 availableRoutes()。
      const wifiPreferred: string = AppStorage.get<string>('preferredRoute') ?? '';
      const wifiAllowAuto: boolean = wifiPreferred === '' || wifiPreferred === 'tailscale';
      const wifiAvail: string[] = this.availableRoutes();
      if (wifiAllowAuto && sameGatewayLan.length === 0 && wifiAvail.indexOf('tailscale') >= 0) {
        const tailscale: string | undefined = this.allEndpoints
          .find((one: string) => this.isTailnetAddress(one));
        if (tailscale !== undefined && tailscale !== profile.wsUrl) {
          Logger.info('wifi: no LAN endpoint, prefer tailscale ' + tailscale);
          this.suppressConnecting = true;
          this.switchEndpoint(tailscale);
          return;
        }
      }
      // 再试公网（Cloudflare / 自建域名 / 反向代理等）
      if (wifiAllowAuto && sameGatewayLan.length === 0 && wifiAvail.indexOf('public') >= 0) {
        const publicTarget: string = this.cellularEndpoint(profile.wsUrl);
        if (publicTarget !== profile.wsUrl && !this.isTailnetAddress(publicTarget)) {
          Logger.info('wifi: no LAN endpoint, go public first: ' + publicTarget);
          this.suppressConnecting = true;
          this.switchEndpoint(publicTarget);
          return;
        }
      }
      // 最后才是 EasyTier（手机侧开关打开且网关有配置时），作为兜底
      if (wifiAllowAuto && sameGatewayLan.length === 0 && wifiAvail.indexOf('easytier') >= 0) {
        const easyTier: string | undefined = this.allEndpoints
          .find((one: string) => this.isEasyTierEndpoint(one));
        if (easyTier !== undefined && easyTier !== profile.wsUrl) {
          this.ensureEasyTierStarted();
          Logger.info('wifi: no LAN endpoint, prefer easytier ' + easyTier);
          this.switchEndpoint(easyTier);
          return;
        }
      }
    }
    const target: string = next === 'cellular' ? this.cellularEndpoint(profile.wsUrl) : profile.wsUrl;
    this.suppressConnecting = true;
    Logger.info('network change reconnect bearer=' + next + ' url=' + target);
    if (target !== profile.wsUrl) {
      this.switchEndpoint(target);
    } else {
      this.reconnectCurrent();
    }
    // 切蜂窝时隧道常常还没就绪（AppStorage 里的 dns 后缀要等 tsnet 上报）。
    // 挂一个轮询：等隧道 ready 且当前还停在局域网入口时，自动改走 tailnet。
    if (next === 'cellular') {
      this.scheduleTailnetSwitchWhenReady();
    } else {
      this.clearTailnetSwitchTimer();
    }
  }

  /**
   * 蜂窝下「等隧道就绪再切」：每 3 秒看一次，最多 30s。
   * 平时已经有可用线路（公网/EasyTier），这里只是等 Tailscale 就绪后升级过去，
   * 所以不需要每秒轮询（那样纯耗电）；30s 还没就绪就保持当前线路不动。
   */
  private scheduleTailnetSwitchWhenReady(): void {
    // 已经连上就不要挂这个「等隧道 ready 再切」的轮询：它会主动断开一条正常连接。
    if (this.state === ConnectionState.CONNECTED) {
      this.clearTailnetSwitchTimer();
      return;
    }
    if (this.tailnetSwitchTimer !== 0) {
      return;
    }
    this.tailnetSwitchTries = 0;
    this.tailnetSwitchTimer = setInterval(() => {
      this.tailnetSwitchTries += 1;
      // 隧道刚连续失败 / 冷却中 / 凭据被拒：不要再升级，否则就是「连上→升级→断→回落」的循环
      if (!this.canAutoSwitchToTailnet()) {
        this.clearTailnetSwitchTimer();
        return;
      }
      const profile: GatewayProfile | null = this.currentProfile;
      const onCellular: boolean = this.networkBearer === 'cellular';
      const localTarget: boolean = profile !== null && this.isLocalEndpoint(profile.wsUrl);
      if (onCellular && localTarget && profile !== null && this.tailnetReady()) {
        const target: string = this.cellularEndpoint(profile.wsUrl);
        if (target !== profile.wsUrl && this.isTailnetAddress(target)) {
          Logger.info('tailnet ready, switch endpoint ' + profile.wsUrl + ' -> ' + target);
          this.clearTailnetSwitchTimer();
          this.switchEndpoint(target);
          return;
        }
      }
      // 已经在走 tailnet 了，或者不再需要升级，就停掉计时器
      if (!onCellular || !localTarget || this.tailnetSwitchTries > 10) {
        this.clearTailnetSwitchTimer();
      }
    }, 3000);
  }

  private clearTailnetSwitchTimer(): void {
    if (this.tailnetSwitchTimer !== 0) {
      clearInterval(this.tailnetSwitchTimer);
      this.tailnetSwitchTimer = 0;
    }
  }

  /** 网络类型变化：重排端点，必要时自动切换（Wi-Fi→蜂窝 或 蜂窝→Wi-Fi） */
  private handleNetworkChange(data: connection.NetCapabilityInfo): void {
    // 只跟随「默认网络」的能力变化：Wi-Fi 与蜂窝同时在线时，副网络的事件
    // 也会回调（例如 Wi-Fi 无外网、默认走蜂窝），不能把 bearer 拉回 wifi。
    try {
      const def: connection.NetHandle = connection.getDefaultNetSync();
      if (def !== undefined && def.netId !== 0 && data.netHandle !== undefined
        && data.netHandle.netId !== def.netId) {
        return;
      }
    } catch (defErr) {
    }
    const netCap: connection.NetCapabilities | undefined = data.netCap;
    if (netCap === undefined) {
      return;
    }
    const bearers: number[] = netCap.bearerTypes === undefined ? [] : netCap.bearerTypes;
    let next: string = '';
    if (bearers.indexOf(connection.NetBearType.BEARER_WIFI) >= 0) {
      next = 'wifi';
    } else if (bearers.indexOf(connection.NetBearType.BEARER_CELLULAR) >= 0) {
      next = 'cellular';
    }
    if (next.length === 0) {
      return;
    }
    this.applyBearer(next);
  }

  private scheduleConnectRetry(profile: GatewayProfile, keepReconnect: boolean, delay: number): void {
    if (this.connectRetryTimer !== 0) {
      return;
    }
    this.connectRetryTimer = setTimeout(() => {
      this.connectRetryTimer = 0;
      if (this.currentProfile !== null) {
        this.connect(profile, keepReconnect);
      }
    }, delay);
  }

  /** 蜂窝下把局域网入口换成 tailnet 入口（wss://<gateway>.ts.net/ws/mobile） */
  /** 用 tailnet DNS 后缀合成网关的 ts.net WebSocket 入口 */
  private tailnetUrlFromApp(): string {
    const suffix: string = AppStorage.get<string>('tailnetDnsSuffix') ?? '';
    if (suffix.length === 0) {
      return '';
    }
    let name: string = AppStorage.get<string>('tailnetGatewayPeerName') ?? '';
    if (name.length === 0) {
      name = 'dsh-gateway';
    }
    name = name.split('.')[0];
    const synth: string = 'wss://' + name + '.' + suffix + '/ws/mobile';
    return this.isValidSynthesizedUrl(synth) ? synth : '';
  }

  /**
   * 历史上的「临时 tailnet IP 入口」过滤（当时网关只在 ts.net:443 serve，ws://100.x:3081 必然失败）。
   * 现在网关的内嵌节点会在 tailnet 上监听 :3081，ws://100.x:3081 是有效入口，
   * 所以这里不再过滤任何 tailnet 地址——否则蜂窝下会被整条丢掉。
   */
  private isTransientTailnetUrl(url: string): boolean {
    // Tailscale CGNAT 100.64.0.0/10：这些 IP 只有 tsnet 起来后才可达，
    // 绝不能当作普通候选直接拨号。以前这里是 return false，autoConnect 会把
    // ws://100.x:3081 放在首选，隧道没登录/没就绪时一直「连接中」，
    // 后面的 Cloudflare/公网候选永远轮不到。保留记录本身不删，只从候选里过滤。
    try {
      let host: string = url.trim();
      const scheme: number = host.indexOf('://');
      if (scheme >= 0) {
        host = host.substring(scheme + 3);
      }
      const slash: number = host.indexOf('/');
      if (slash >= 0) {
        host = host.substring(0, slash);
      }
      const colon: number = host.indexOf(':');
      if (colon >= 0) {
        host = host.substring(0, colon);
      }
      const parts: string[] = host.split('.');
      if (parts.length !== 4) {
        return false;
      }
      const first: number = Number(parts[0]);
      const second: number = Number(parts[1]);
      return first === 100 && second >= 64 && second <= 127;
    } catch (err) {
      return false;
    }
  }

  /** 这条地址是否属于 EasyTier 私有网（由 App 注册的 tunnel 判定，避免硬编码网段）。 */
  private isEasyTierEndpoint(url: string): boolean {
    if (!url) return false;
    try {
      return this.endpointTunnelDetector(url);
    } catch (err) {
      return false;
    }
  }

  private easyTierReady(): boolean {
    return (AppStorage.get<string>('easyTierStage') ?? '') === 'ready';
  }

  /** EasyTier 当前连到的对端数。0 = 没有任何可用节点（蜂窝下必然如此，除非打洞成功）。 */
  private easyTierPeerCount(): number {
    const count: number = AppStorage.get<number>('easyTierPeers') ?? 0;
    return count > 0 ? count : 0;
  }

  /** EasyTier 刚失败过的冷却期内：不优先、也不等它，避免每次切网都先卡一轮超时 */
  private easyTierCoolingDown(): boolean {
    return Date.now() < this.easyTierBlockedUntil;
  }

  /** 标记 EasyTier 本次不可用：冷却逐次加长（10s → 60s → 300s），避免反复抢首选 */
  private blockEasyTier(reason: string): void {
    this.easyTierFailureCount += 1;
    const backoff: number[] = [10000, 60000, 300000];
    const wait: number = backoff[Math.min(this.easyTierFailureCount - 1, backoff.length - 1)];
    this.easyTierBlockedUntil = Date.now() + wait;
    this.clearEasyTierSwitchTimer();
    Logger.warn('easytier blocked for ' + String(Math.round(wait / 1000)) + 's (fail#' +
      String(this.easyTierFailureCount) + '): ' + reason);
  }

  /**
   * EasyTier 是否值得优先：引擎就绪 + 不在冷却 + 没连续失败过。
   * 关键：引擎 ready 只代表本进程起来了，不代表真的连上对端；没有对端的 EasyTier
   * 会让 WS 连上本地转发端口却收不到任何数据（10 秒后被对端关闭），必须能回落到局域网。
   */
  private easyTierHealthy(): boolean {
    return this.easyTierReady() && !this.easyTierCoolingDown() && this.easyTierFailureCount < 2;
  }

  private clearEasyTierSwitchTimer(): void {
    if (this.easyTierSwitchTimer !== 0) {
      clearInterval(this.easyTierSwitchTimer);
      this.easyTierSwitchTimer = 0;
    }
    this.easyTierSwitchTries = 0;
    this.easyTierSwitchTarget = '';
  }

  /**
   * 蜂窝首选 EasyTier 时「等引擎就绪再切」。
   * 引擎要建 socket、连中继、完成握手（1~3 秒），切网瞬间 stage 通常还是 disabled/starting；
   * 此时若直接拿虚拟 IP 去连，第一次必然失败、会被误判成「EasyTier 不通」而掉回公网。
   * 所以：先拉起引擎 → 每 400ms 看一次 stage → ready 立刻切；超过 timeoutMs 标记失败并降级。
   */
  private switchWhenEasyTierReady(target: string, timeoutMs: number): void {
    this.ensureEasyTierStarted();
    this.clearEasyTierSwitchTimer();
    this.easyTierSwitchTarget = target;
    const deadline: number = Date.now() + timeoutMs;
    this.easyTierSwitchTimer = setInterval(() => {
      const profile: GatewayProfile | null = this.currentProfile;
      if (profile === null) {
        this.clearEasyTierSwitchTimer();
        return;
      }
      if (this.easyTierReady()) {
        this.clearEasyTierSwitchTimer();
        Logger.info('easytier ready, switch endpoint -> ' + target);
        this.switchEndpoint(target);
        return;
      }
      if (Date.now() > deadline) {
        // 关键：必须先清掉定时器再降级。否则每 400ms 都会重新进入本分支，
        // 反复触发降级重连，表现成「不断尝试连接、失败、再尝试」的无限循环。
        this.blockEasyTier('not ready within ' + String(timeoutMs) + 'ms');
        this.clearEasyTierSwitchTimer();
        // 超时降级：优先换到「非 EasyTier、非局域网」的候选线路（Tailscale / 公网），
        // 不能只依赖 cellularEndpoint —— 它可能因为还没刷新状态又返回同一个地址。
        const ordered: string[] = this.orderEndpoints(this.allEndpoints.slice());
        let fallback: string = '';
        for (const one of ordered) {
          if (one === target || one === profile.wsUrl) {
            continue;
          }
          if (this.isLocalEndpoint(one) || this.isEasyTierEndpoint(one)) {
            continue;
          }
          fallback = one;
          break;
        }
        if (fallback.length === 0) {
          fallback = this.cellularEndpoint(profile.wsUrl);
        }
        if (fallback.length > 0 && fallback !== target && fallback !== profile.wsUrl) {
          Logger.info('easytier timeout, fallback -> ' + fallback);
          this.switchEndpoint(fallback);
        } else {
          this.reconnectCurrent();
        }
      }
    }, 400);
  }

  /** 需要时拉起 EasyTier 引擎（与 tailnetEnabler 同一套「用到了才启动」策略）。 */
  /** 后台且用户选择了静默模式 → 所有轮询都不跑。 */
  private shouldStayQuiet(): boolean {
    if ((AppStorage.get<string>('appLifecycle') ?? 'foreground') !== 'background') {
      return false;
    }
    return (AppStorage.get<boolean>('backgroundRealtime') ?? true) === false;
  }

  private stopNetworkPolling(): void {
    if (this.bearerPollTimer !== 0) {
      clearInterval(this.bearerPollTimer);
      this.bearerPollTimer = 0;
    }
  }

  private ensureEasyTierStarted(): void {
    // 策略：EasyTier 仅局域网。蜂窝/跨网不自动拉起，交给 Tailscale/公网。
    if (this.networkBearer === 'cellular') {
      Logger.info('skip easytier start on cellular (LAN-only policy)');
      return;
    }
    // 用户显式选了别的连接方式时不要再自动拉起 EasyTier，否则界面/日志里会一直看到它在连接。
    const preferred: string = AppStorage.get<string>('preferredRoute') ?? '';
    if (preferred === 'tailscale' || preferred === 'public' || preferred === 'lan') {
      Logger.info('skip easytier start (preferred route=' + preferred + ')');
      return;
    }
    if (this.easytierEnablerCalled) {
      return;
    }
    this.easytierEnablerCalled = true;
    try {
      this.easytierEnabler();
    } catch (err) {
      Logger.warn('easytier enabler failed: ' + JSON.stringify(err));
    }
  }

  /** 当前可用的 Tailscale 入口：记录里的 → 保存的 ts.net → DNS 后缀合成。 */
  private tailnetCandidates(): string[] {
    const out: string[] = [];
    // 顺序很重要：先用网关 hello 里真实下发、且在 tailnet 网段里的直连地址（100.x），
    // 它只要手机侧 tsnet 起来了就能通；再把历史记录里的入口（可能是别的节点名或
    // 已失效的 *.ts.net 域名）放后面；最后才是按后缀合成的兜底域名。
    // 以前把 record / 合成域名排在前面，那些域名在手机上常常直接解析失败，
    // 于是「Tailscale 明明可用」却先失败一次，再掉到公网/Cloudflare 重试。
    for (const one of this.allEndpoints) {
      if (this.isTailnetAddress(one) && !this.isLocalEndpoint(one) && out.indexOf(one) < 0) {
        out.push(one);
      }
    }
    const record: string = this.tailnetEndpointFromRecord();
    if (record.length > 0 && out.indexOf(record) < 0) {
      out.push(record);
    }
    const suffix: string = this.cleanTailnetSuffix();
    if (suffix.length > 0) {
      let name: string = this.cleanGatewayPeerName();
      if (name.length === 0) {
        name = 'dsh-gateway-mac';
      }
      const synth: string = 'wss://' + name + '.' + suffix + '/ws/mobile';
      if (out.indexOf(synth) < 0) {
        out.push(synth);
      }
    }
    return out;
  }

  /** 当前可用的公网入口（排除局域网 / EasyTier / Tailscale）。 */
  private publicCandidates(): string[] {
    return this.allEndpoints.filter((one: string) =>
      !this.isLocalEndpoint(one) && !this.isEasyTierEndpoint(one) && !this.isTailnetAddress(one));
  }

  /**
   * 蜂窝下的入口选择：用户的「连接方式」显式选择优先，找不到才兜底；
   * 自动模式按 EasyTier(有对端) → Tailscale → 公网 排序。
   * 之前无条件 EasyTier 优先，导致用户切到 Tailscale/公网后一换网又被抢回 EasyTier。
   */
  private cellularEndpoint(url: string): string {
    if (!this.isLocalEndpoint(url)) {
      return url;
    }
    const preferred: string = AppStorage.get<string>('preferredRoute') ?? '';
    const easyTier: string | undefined = this.allEndpoints
      .find((one: string) => this.isEasyTierEndpoint(one));
    const tails: string[] = this.tailnetCandidates();
    const publics: string[] = this.publicCandidates();
    const tail: string = tails.length > 0 ? tails[0] : '';
    const pub: string = publics.length > 0 ? publics[0] : '';

    const useEasyTier = (): string => {
      if (easyTier === undefined) {
        return '';
      }
      this.ensureEasyTierStarted();
      Logger.info('cellular -> easytier ' + easyTier);
      return easyTier;
    };

    if (preferred === 'tailscale') {
      if (tail.length > 0) {
        return tail;
      }
      if (pub.length > 0) {
        Logger.info('preferred tailscale unavailable, use public ' + pub);
        return pub;
      }
      const et: string = useEasyTier();
      return et.length > 0 ? et : url;
    }
    if (preferred === 'public') {
      if (pub.length > 0) {
        return pub;
      }
      if (tail.length > 0) {
        Logger.info('preferred public unavailable, use tailscale ' + tail);
        return tail;
      }
      const et: string = useEasyTier();
      return et.length > 0 ? et : url;
    }
    if (preferred === 'easytier') {
      const et: string = useEasyTier();
      if (et.length > 0) {
        return et;
      }
      if (tail.length > 0) {
        return tail;
      }
      return pub.length > 0 ? pub : url;
    }

    // 自动（蜂窝/跨网）：Tailscale 优先，公网（Cloudflare 等）次之，EasyTier 仅兜底。
    if (tail.length > 0) {
      return tail;
    }
    if (pub.length > 0) {
      return pub;
    }
    const et: string = useEasyTier();
    return et.length > 0 ? et : url;
  }

  /** 依次降级：Tailscale 失败 → Cloudflare/公网 → 局域网 */
  private fallbackAfterTailnet(current: string): void {
    // 先试完其它 tailnet 候选（例如 Mac 网关的 tailnet IP），全都失败才退回局域网/公网。
    if (this.pendingTailnetCandidates.length > 0) {
      const nextTailnet: string = this.pendingTailnetCandidates.shift() as string;
      Logger.warn('tailnet candidate failed, try next ' + nextTailnet);
      this.tailnetAttemptFailed = false;
      this.switchEndpoint(nextTailnet);
      return;
    }
    const ordered: string[] = this.orderEndpoints(this.allEndpoints);
    const next: string | undefined = ordered.find((url: string) =>
      !this.isTailnetAddress(url) && url !== current);
    // 15 秒冷却后重新尝试 Tailscale（网络切换瞬间的失败通常会自行恢复）
    this.tailnetBlockedUntil = Date.now() + 15000;
    if (next !== undefined) {
      Logger.warn('tailnet unreachable, fallback to ' + next);
      this.tailnetAttemptFailed = true;
      this.switchEndpoint(next);
      return;
    }
    const local: string | undefined = ordered.find((url: string) => this.isLocalEndpoint(url) && url !== current);
    if (local !== undefined) {
      Logger.warn('no public endpoint reachable, fallback to LAN ' + local);
      this.forceTailnet = false;
      this.switchEndpoint(local);
      return;
    }
    this.scheduleReconnect();
  }

  /** 从一条已保存记录里挑出当前网络最合适的入口 */
  private pickEndpointForBearer(rec: SavedGateway): string {
    const cellular: boolean = this.networkBearer === 'cellular';
    const list: string[] = rec.endpoints !== undefined && rec.endpoints.length > 0 ? rec.endpoints : [rec.wsUrl];
    for (const one of list) {
      const local: boolean = this.isLocalEndpoint(one);
      if (cellular && local) {
        continue;
      }
      if (!cellular && local) {
        return one;
      }
    }
    for (const one of list) {
      if (cellular && !this.isLocalEndpoint(one)) {
        return one;
      }
    }
    return rec.wsUrl;
  }

  /** 候选地址里是否存在局域网端点（用于判断能否优先直连） */
  private hasLocalEndpointCandidate(): boolean {
    for (const url of this.allEndpoints) {
      if (!this.isTailnetAddress(url) && this.isLocalEndpoint(url)) {
        return true;
      }
    }
    return false;
  }

  /** 隧道就绪但当前没连上（例如蜂窝冷启动首个候选失败）：主动用 tailnet 入口重连 */
  ensureConnectedViaTailnet(): void {
    if (!this.tailnetReady() || this.currentProfile === null) {
      return;
    }
    if (this.state === ConnectionState.CONNECTED || this.state === ConnectionState.CONNECTING) {
      return;
    }
    // 已经是局域网直连时不要强行改走 tailnet：
    // 目标主机没跑 Tailscale / 隧道 IP 不可达时，每次强连都会把好好的 LAN 连接打断，
    // 表现为「网关连上就断、一直重连」。
    if (this.isLocalEndpoint(this.currentProfile.wsUrl)) {
      return;
    }
    // tailnet 连续失败到一定次数后，静默 5 分钟，避免持续抖动
    if (this.tailnetEnsureFailures >= 3 && Date.now() - this.lastTailnetEnsureAt < 300000) {
      return;
    }
    // 只要能找到局域网端点，就绝不强连隧道（否则会反复打断已建立的 LAN 连接）
    if (this.hasLocalEndpointCandidate()) {
      this.reconnectBest();
      return;
    }
    const now: number = Date.now();
    // 连续失败时指数退避（5s → 10s → 20s → 40s，封顶 60s），避免对着离线节点狂拨
    const backoff: number = Math.min(60000, 5000 * Math.pow(2, Math.min(this.tailnetEnsureFailures, 4)));
    if (now - this.lastTailnetEnsureAt < backoff) {
      return;
    }
    this.tailnetEnsureFailures += 1;
    const target: string = this.tailnetCandidateUrl() || this.tailnetUrlFromApp();
    if (target.length === 0) {
      return;
    }
    this.lastTailnetEnsureAt = now;
    const base: GatewayProfile = this.currentProfile;
    const next: GatewayProfile = {
      wsUrl: target,
      pairCode: base.pairCode,
      leaseToken: base.leaseToken,
      inviteToken: base.inviteToken,
      accessToken: base.accessToken,
      token: base.token,
      relayNodeId: base.relayNodeId,
      relayAgentPubKey: base.relayAgentPubKey
    };
    Logger.info('tunnel ready but not connected, reconnect via tailnet -> ' + target);
    this.connect(next, true);
  }

  /** 轻量隧道刚就绪时，把当前局域网直连升级为 Tailscale 公网链路 */
  preferTailnetNow(): void {
    const enabled: boolean = AppStorage.get<boolean>('tailscaleTunnelEnabled') ?? false;
    if (!enabled || !this.tailnetReady() || this.currentProfile === null || this.usingTailnetRoute) {
      return;
    }
    if (!this.isLocalEndpoint(this.currentProfile.wsUrl)) {
      return;
    }
    // 关闭「LAN 自动升级到 tailnet」：
    // 目标主机没跑 Tailscale（例如 Windows 主机只开 LAN/3081）时，隧道 IP 不可达，
    // 每次升级都会把好好的 LAN 连接关掉重连，表现为「网关连上就断、连接器一直 not-registered」。
    // 需要走公网时由用户在主机设置里切到公网地址，不再自动切换。
    return;
    const synth: string = this.tailnetUrlFromApp();
    if (synth.length === 0) {
      return;
    }
    Logger.info('upgrade to tailnet endpoint ' + synth);
    this.switchEndpoint(synth);
  }

  /**
   * 后台静默模式：用户关掉「后台保持连接」时调用。
   * 主动停心跳并关闭 WebSocket，且不安排重连——后台不再耗电，
   * 回到前台由 revalidateOnForeground 自动重建连接。
   */
  suspendInBackground(): void {
    this.stopHeartbeat();
    this.stopRtcHeartbeat();
    this.rtcActive = false;
    this.clearTailnetSwitchTimer();
    this.stopNetworkPolling();
    const ws: webSocket.WebSocket | null = this.ws;
    this.intentionalClose = true;
    this.reconnectEnabled = false;
    this.ws = null;
    if (ws !== null) {
      try {
        ws.close({ code: 1000, reason: 'background silent' });
      } catch (err) {
        Logger.warn('suspendInBackground close failed: ' + String(err));
      }
    }
    this.publish(ConnectionState.DISCONNECTED);
    Logger.info('background silent mode: socket suspended until foreground');
  }

  /** 回前台校验网络：后台期间切了 WiFi/蜂窝也要立刻按新网络重连 */
  revalidateOnForeground(): void {
    // 静默模式下后台会主动挂起；回前台先把开关复位，后面的 autoConnect 才能接管。
    this.intentionalClose = false;
    this.reconnectEnabled = true;
    const before: string = this.networkBearer;
    this.ensureNetworkMonitor();
    const next: string = this.detectNetworkBearer();
    this.networkBearer = next;
    AppStorage.setOrCreate<string>('networkBearer', next);
    const changed: boolean = before !== next;
    const state: string = AppStorage.get<string>('connectionState') ?? 'disconnected';
    if (changed) {
      this.forceTailnet = next === 'cellular';
      if (next === 'cellular' && !this.tailnetEnablerCalled) {
        this.tailnetEnablerCalled = true;
        this.tailnetEnabler();
      }
      Logger.info('foreground network changed ' + before + ' -> ' + next);
    }
    if (changed || (state !== 'connected' && state !== 'connecting')) {
      // 回前台发现连接已断：系统在后台会释放网络，tsnet 自己不会重绑 socket
      // （状态照样 Running、Dial 全部超时）。这里先重建引擎，等于替用户做一次「重启 App」，
      // 否则会一直对着僵尸引擎重试，直到手动杀进程重开。
      const onTunnelPath: boolean = this.usingTailnetRoute ||
        (this.currentProfile !== null && this.isTailnetAddress(this.currentProfile.wsUrl)) ||
        (AppStorage.get<string>('preferredRoute') ?? '') === 'tailscale';
      if (state !== 'connected' && onTunnelPath) {
        try {
          Logger.info('foreground: rebuild tailnet engine before reconnect');
          this.tailnetRebinder();
        } catch (rebindErr) {
          Logger.warn('foreground tailnet rebind failed: ' + JSON.stringify(rebindErr));
        }
      }
      this.reconnectCurrent();
    }
  }

  /** 选中的线路暂时不可用（如 tsnet 还没就绪）时后台重试切换。 */
  private retryRouteSwitch(route: string, attempt: number): void {
    if (attempt >= 12) {
      Logger.warn('forceRoute ' + route + ' retries exhausted');
      return;
    }
    setTimeout(() => {
      const ok: boolean = this.forceRoute(route);
      if (!ok) {
        this.retryRouteSwitch(route, attempt + 1);
      }
    }, 1500);
  }

  /**
   * 用户显式选择连接方式：public（公网）/ tailscale / easytier。
   * 每种方式各自挑一个可用端点重连，网关地址随之变化（页面订阅 activeEndpoint）。
   * 返回是否真的找到了可用端点：找不到时不要写 preferredRoute，否则界面会显示一个没生效的方式。
   */
  forceRoute(route: string): boolean {
    this.resetAutoRetry();
    const profile: GatewayProfile | null = this.currentProfile;
    if (profile === null) {
      Logger.warn('forceRoute: no profile');
      return false;
    }
    let target: string = '';
    if (route === 'lan') {
      // 明确选「局域网」：优先已保存候选；候选缺失时再从当前档案/当前地址里找局域网入口。
      const pool: string[] = [];
      if (profile.wsUrl.length > 0) {
        pool.push(profile.wsUrl);
      }
      for (const one of this.allEndpoints) {
        if (pool.indexOf(one) < 0) {
          pool.push(one);
        }
      }
      const savedLan: SavedGateway | null = CredentialStore.get().load();
      if (savedLan !== null) {
        if (savedLan.wsUrl.length > 0 && pool.indexOf(savedLan.wsUrl) < 0) {
          pool.push(savedLan.wsUrl);
        }
        if (savedLan.endpoints !== undefined) {
          for (const one of savedLan.endpoints) {
            if (pool.indexOf(one) < 0) {
              pool.push(one);
            }
          }
        }
      }
      const lanCandidates: string[] = [];
      for (const url of pool) {
        try {
          if (this.isCloudflareEndpoint(url) || this.isTailnetAddress(url)) {
            continue;
          }
          if (!this.endpointTunnelDetector(url) && this.isLocalEndpoint(url)) {
            lanCandidates.push(url);
          }
        } catch (detectErr) {
          continue;
        }
      }
      // 优先与手机当前 /24 相同的局域网地址（避免拨到旧网段的 192.168.x.y）
      for (const url of lanCandidates) {
        if (this.sameSubnetAsPhone(url)) {
          target = url;
          break;
        }
      }
      if (target.length === 0 && lanCandidates.length > 0) {
        target = lanCandidates[0];
      }
      this.forceTailnet = false;
      this.usingEasyTierRoute = false;
    } else if (route === 'tailscale') {
      const candidates: string[] = this.tailnetCandidateUrls();
      target = candidates.length > 0 ? candidates[0] : '';
      this.pendingTailnetCandidates = candidates.slice(1);
      if (target.length === 0) {
        // 内嵌 tailnet 引擎可能还没就绪：先拉起并后台重试，避免「切了 Tailscale 没反应」。
        if (!this.tailnetEnablerCalled) {
          this.tailnetEnablerCalled = true;
          this.tailnetEnabler();
        }
        // 先把用户选择记下来并返回成功：UI 立即显示「Tailscale」，后台重试就绪后自动切过去。
        AppStorage.setOrCreate<string>('preferredRoute', route);
        try {
          PreferencesStore.get().putString('preferredRoute', route);
        } catch (prefErr) {
          Logger.warn('persist preferredRoute failed');
        }
        Logger.warn('forceRoute tailscale: endpoint not ready, switch deferred (retry in background)');
        this.retryRouteSwitch(route, 0);
        return true;
      }
      this.usingEasyTierRoute = false;
      this.forceTailnet = true;
    } else if (route === 'easytier') {
      // EasyTier 覆盖的地址：优先已保存的虚拟网端点，否则用改写器换算当前地址
      for (const url of (this.allEndpoints.length > 0 ? this.allEndpoints : [profile.wsUrl])) {
        try {
          if (this.endpointTunnelDetector(url)) {
            target = url;
            break;
          }
        } catch (detectErr) {
          continue;
        }
      }
      if (target.length === 0) {
        try {
          const rewritten: string = this.endpointRewriter(profile.wsUrl);
          target = rewritten.length > 0 ? rewritten : '';
        } catch (rewriteErr) {
          target = '';
        }
      }
      if (target.length === 0) {
        // 当前地址是局域网/公网：EasyTier 就绪时用同一端口/路径换到虚拟网网关地址
        try {
          const candidate: string = this.easyTierCandidateProvider(profile.wsUrl);
          target = candidate.length > 0 ? candidate : '';
        } catch (candidateErr) {
          target = '';
        }
      }
      this.forceTailnet = false;
      this.usingEasyTierRoute = true;
    } else if (route === 'cloudflare') {
      // Cloudflare：只选 trycloudflare / cfargotunnel 入口。
      // 候选来源要全：网关最近一次 hello 下发的 → 历史池 → 当前档案/已保存端点（
      // quick tunnel 重启会换 URL，只看单一来源会「网关明明有隧道却点不动」）。
      const pool: string[] = [];
      const addCandidate = (one: string): void => {
        if (one.length > 0 && pool.indexOf(one) < 0) {
          pool.push(one);
        }
      };
      for (const one of this.helloEndpointsNow) {
        addCandidate(one);
      }
      for (const one of this.allEndpoints) {
        addCandidate(one);
      }
      if (profile.wsUrl.length > 0) {
        addCandidate(profile.wsUrl);
      }
      const savedCf: SavedGateway | null = CredentialStore.get().load();
      if (savedCf !== null) {
        if (savedCf.wsUrl.length > 0) {
          addCandidate(savedCf.wsUrl);
        }
        if (savedCf.endpoints !== undefined) {
          for (const one of savedCf.endpoints) {
            addCandidate(one);
          }
        }
      }
      for (const url of pool) {
        if (this.isCloudflareEndpoint(url)) {
          target = url;
          break;
        }
      }
      this.forceTailnet = false;
      this.usingEasyTierRoute = false;
    } else {
      // public：只选真正的公网入口（Cloudflare 等），排除局域网/EasyTier/tailnet。
      // 历史配对记录里可能残留已失效的 wss://<gateway>.ts.net，不能把它当公网端点。
      const pool: string[] = this.allEndpoints.length > 0 ? this.allEndpoints : [profile.wsUrl];
      for (const url of pool) {
        try {
          if (this.isTailnetAddress(url) || this.isEasyTierEndpoint(url) || this.isLocalEndpoint(url)) {
            continue;
          }
          const tunnel: boolean = this.endpointTunnelDetector(url);
          if (!tunnel) {
            target = url;
            break;
          }
        } catch (detectErr) {
          continue;
        }
      }
      this.forceTailnet = false;
      this.usingEasyTierRoute = false;
    }
    if (target.length === 0) {
      // 已经在该线路上（例如当前就是局域网直连）时：只记首选、不重连，避免“点了没反应”。
      const already: string = AppStorage.get<string>('connectionRoute') ?? '';
      const alreadyMatch: boolean = (route === 'lan' && (already === 'lan' || already === 'direct') && this.isLocalEndpoint(profile.wsUrl))
        || (route === 'tailscale' && already === 'tailscale')
        || (route === 'easytier' && already === 'easytier')
        || (route === 'public' && (already === 'public' || already === 'cloudflare'))
        || (route === 'cloudflare' && already === 'cloudflare');
      if (alreadyMatch) {
        AppStorage.setOrCreate<string>('preferredRoute', route);
        try {
          PreferencesStore.get().putString('preferredRoute', route);
        } catch (prefErr) {
          Logger.warn('persist preferredRoute failed');
        }
        Logger.info('forceRoute -> ' + route + ' (already on this route, keep connection)');
        return true;
      }
      Logger.warn('forceRoute: no endpoint for ' + route);
      return false;
    }
    // 端点确实存在才记「用户首选」，避免设置页显示一个当前不可用的方式
    AppStorage.setOrCreate<string>('preferredRoute', route);
    // 落盘：重启 App 后按上次选择自动恢复（autoConnect 会优先用对应隧道入口）
    try {
      PreferencesStore.get().putString('preferredRoute', route);
    } catch (prefErr) {
      Logger.warn('persist preferredRoute failed');
    }
    Logger.info('forceRoute -> ' + route + ' ' + target);
    this.switchEndpoint(target, true);
    return true;
  }

  /**
   * 是否 Cloudflare 隧道入口：
   * - quick tunnel 的 *.trycloudflare.com / named tunnel 的 *.cfargotunnel.com
   * - 或网关 hello 上报的 cloudflarePublicUrl（named tunnel 的自定义固定域名，
   *   域名本身看不出 Cloudflare，只能由网关注明）。
   */
  isCloudflareEndpoint(url: string): boolean {
    const lower: string = url.toLowerCase();
    if (lower.indexOf('trycloudflare.com') >= 0 || lower.indexOf('cfargotunnel.com') >= 0) {
      return true;
    }
    const advertised: string = (AppStorage.get<string>('cloudflarePublicUrl') ?? '').toLowerCase();
    if (advertised.length === 0) {
      return false;
    }
    const trimSlash = (value: string): string => value.endsWith('/') ? value.substring(0, value.length - 1) : value;
    const target: string = trimSlash(lower);
    const cf: string = trimSlash(advertised);
    return target === cf || target.startsWith(cf + '/');
  }

  /**
   * 给界面用：当前主机「网关真的下发了端点」的连接方式候选。
   * 只看当前主机的端点池（不是所有已保存主机），每条线路都要有对应的可达地址才算：
   *   lan       —— 有同网段/私有地址
   *   public    —— 有非局域网、非隧道的公网地址（自建域名 / 反向代理等）
   *   cloudflare —— 有 trycloudflare / cfargotunnel 地址
   *   tailscale  —— 记录里有 tailnet 入口，或能按后缀合成
   *   easytier   —— 有 EasyTier 虚拟网地址
   * 注意：这里只判断「配置上存在」，不代表此刻连得上；连不上由 forceRoute 的结果反馈。
   */
  availableRoutes(): string[] {
    const profile: GatewayProfile | null = this.currentProfile;
    if (profile === null) {
      return [];
    }
    // 只看「最近一次 hello 下发的端点」：这是网关此刻真的在提供服务的那批地址。
    // 不能用 allEndpoints——它是跨次累积并持久化的历史池，Cloudflare quick tunnel
    // 每次重启都换 URL，旧地址会一直堆在里面，让列表永远显示一堆点不动的线路。
    // 还没收到过 hello（首次连接前）时退回当前 profile 的地址。
    const pool: string[] = this.helloEndpointsNow.length > 0
      ? this.helloEndpointsNow
      : [profile.wsUrl];
    // 兼容老结构：把当前主机的已保存端点也并进来，否则网关只在配对时下发、
    // 或临时没在 hello 里重复的线路（例如 EasyTier 虚拟网地址）会凭空消失。
    const savedOne: SavedGateway | null = CredentialStore.get().load();
    const merged: string[] = pool.slice();
    if (savedOne !== null && savedOne.endpoints !== undefined) {
      for (const one of savedOne.endpoints) {
        if (one.length > 0 && merged.indexOf(one) < 0) {
          merged.push(one);
        }
      }
    }
    const out: string[] = [];
    let hasLan: boolean = false;
    let hasPublic: boolean = false;
    let hasTunnel: boolean = false;
    let hasCloudflare: boolean = false;
    let hasTailnet: boolean = false;
    // 网关 hello 不一定会重复下发 100.x 直连地址（重启/up 状态变化后会消失），
    // 但手机端已启用内嵌 Tailscale 时仍可按已保存的 tailnet 后缀合成入口。
    // 否则 Tailscale 明明 ready，连接方式里却整项消失。
    if ((AppStorage.get<boolean>('tailscaleTunnelEnabled') ?? false)
      && this.tailnetCandidateUrls().length > 0) {
      hasTailnet = true;
    }
    for (const url of pool) {
      try {
        // 五类必须互斥，否则 Cloudflare / Tailscale 地址会掉进最后的 else，
        // 被误算成「公网」——表现出来就是网关根本没配公网，列表里却有一项点不动。
        if (this.isCloudflareEndpoint(url)) {
          hasCloudflare = true;
        } else if (this.endpointTunnelDetector(url)) {
          hasTunnel = true;
        } else if (this.isTailnetAddress(url)) {
          hasTailnet = true;
        } else if (this.isLocalEndpoint(url)) {
          hasLan = true;
        } else {
          hasPublic = true;
        }
      } catch (detectErr) {
        continue;
      }
    }
    if (hasLan) {
      out.push('lan');
    }
    if (hasPublic) {
      out.push('public');
    }
    if (hasCloudflare) {
      out.push('cloudflare');
    }
    if (hasTailnet) {
      out.push('tailscale');
    }
    // 网关下发过 easytier-config（说明网关侧配了私有网）也算有这条线路：
    // 否则手机刚启动、引擎还没 READY 时这一项会凭空消失（引擎起来后又冒出来，很难理解）。
    if (hasTunnel || this.gatewayEasytierIpv4.length > 0) {
      out.push('easytier');
    }
    // 刚试过并且失败的线路先藏起来（routeExhausted 在连上/换网时清空）：
    // 网关下发了地址但服务其实没起来（例如 cloudflared 没在跑），
    // 继续显示只会让用户点了没反应，不如等它恢复后再出现。
    const visible: string[] = [];
    for (const kind of out) {
      if (!this.routeExhausted.has(kind)) {
        visible.push(kind);
      }
    }
    Logger.info('availableRoutes=[' + visible.join(',') + '] pool=' + merged.join('|'));
    return visible;
  }

  /** 在原凭据基础上切换端点重连 */
  private switchEndpoint(url: string, forceReconnect: boolean = false): void {
    const base: GatewayProfile | null = this.currentProfile;
    if (base === null) {
      return;
    }
    if (base.wsUrl === url) {
      // 逻辑地址相同但承载方式可能不同（例如 ws://LAN 被 tsnet 隧道化）：
      // 用户明确切换线路时必须按新策略重连，否则「切 Tailscale 后再点局域网」会无反应。
      if (forceReconnect) {
        Logger.info('switchEndpoint: same logical url, force reconnect ' + url);
        this.connect(base, true);
      }
      return;
    }
    const next: GatewayProfile = {
      wsUrl: url,
      pairCode: base.pairCode,
      leaseToken: base.leaseToken,
      inviteToken: base.inviteToken,
      accessToken: base.accessToken,
      relayNodeId: base.relayNodeId,
      relayAgentPubKey: base.relayAgentPubKey,
      token: base.token
    };
    this.connect(next, true);
  }

  static get(): GatewayClient {
    return GatewayClient.instance;
  }

  currentState(): ConnectionState {
    return this.state;
  }

  /** 扫码配对：按二维码里的候选地址顺序尝试（直连 ws/wss 优先）。 */
  private newHostId(): string {
    return 'host-' + Date.now().toString(36) + '-' + Math.floor(Math.random() * 1000000).toString(36);
  }

  connectPairing(result: PairingResult): void {
    this.resetAutoRetry();
    this.easytierConfigFingerprint = '';
    if (!result.ok || result.pairCode.length === 0 || result.expiresAt <= Date.now() || result.candidates.length === 0) {
      this.publish(ConnectionState.FAILED);
      AppStorage.setOrCreate<string>('connectionMessage', '该二维码只有中继地址，中继 E2EE 将在下一阶段支持');
      return;
    }
    // 二维码如果带了 EasyTier 网络参数，先落库再连：连接前的地址改写会用到新配置。
    if (result.easytier !== undefined && result.easytier !== null) {
      this.easytierApplier(result.easytier);
    }
    this.ensureNetworkMonitor();
    // 新配对：先准备一个全新档案 id；只有 hello 的 gatewayId 命中已有主机时才复用它
    this.pendingPairHostId = this.newHostId();
    // 全部候选留档，切换网络时据此重排
    this.allEndpoints = result.candidates.slice();
    // 局域网优先（蜂窝网络下自动改为公网优先）
    this.pairCandidates = this.orderEndpoints(this.allEndpoints);
    this.pairIndex = 0;
    this.pairCode = result.pairCode;
    this.pairingGatewayName = result.gatewayName;
    this.relayNodeId = result.relayNodeId;
    this.relayAgentPubKey = result.relayAgentPubKey;
    AppStorage.setOrCreate<string>('pairingHint',
      '共 ' + result.candidates.length + ' 个候选地址，正在尝试第 1 个');
    this.tryNextCandidate();
  }

  /**
   * 判断地址是否属于 Tailscale 内网：
   * - CGNAT 段 100.64.0.0/10
   * - MagicDNS 域名 *.ts.net
   * 鸿蒙端无法运行 tsnet 隧道（iOS 用 Go/tsnet 在进程内建节点），
   * 识别出来是为了给出可执行的提示，而不是笼统的「无法连接」。
   */
  /** 合法的 tailnet 后缀：只允许 x.y.ts.net 形式（防止历史脏数据拼出垃圾入口） */
  private isValidTailnetSuffix(value: string): boolean {
    return /^[a-z0-9-]+(\.[a-z0-9-]+)*\.ts\.net$/i.test(value);
  }

  /** 合法的 peer DNS label */
  private isValidPeerName(value: string): boolean {
    return /^[a-z0-9-]{1,63}$/i.test(value);
  }

  /** 读后缀时统一校验并顺手清掉脏数据（内存 + Preferences 两份都要清） */
  private cleanTailnetSuffix(): string {
    let suffix: string = AppStorage.get<string>('tailnetDnsSuffix') ?? '';
    if (!this.isValidTailnetSuffix(suffix)) {
      suffix = PreferencesStore.get().getString('tailnetDnsSuffix', '');
    }
    if (!this.isValidTailnetSuffix(suffix)) {
      if ((AppStorage.get<string>('tailnetDnsSuffix') ?? '').length > 0) {
        AppStorage.setOrCreate<string>('tailnetDnsSuffix', '');
      }
      if (PreferencesStore.get().getString('tailnetDnsSuffix', '').length > 0) {
        PreferencesStore.get().putString('tailnetDnsSuffix', '');
      }
      return '';
    }
    return suffix;
  }

  /** 读 peer 短名时统一校验 */
  private cleanGatewayPeerName(): string {
    let name: string = (AppStorage.get<string>('tailnetGatewayPeerName') ?? '').split('.')[0];
    if (!this.isValidPeerName(name)) {
      name = PreferencesStore.get().getString('tailnetGatewayPeerName', '').split('.')[0];
    }
    if (!this.isValidPeerName(name)) {
      if ((AppStorage.get<string>('tailnetGatewayPeerName') ?? '').length > 0) {
        AppStorage.setOrCreate<string>('tailnetGatewayPeerName', '');
      }
      if (PreferencesStore.get().getString('tailnetGatewayPeerName', '').length > 0) {
        PreferencesStore.get().putString('tailnetGatewayPeerName', '');
      }
      return '';
    }
    return name;
  }

  /** 合成入口必须是合法 ts.net 域名，避免把登录 URL 之类的内容拼进地址 */
  private isValidSynthesizedUrl(url: string): boolean {
    if (url.indexOf('//') < 0) {
      return false;
    }
    const host: string = url.substring(url.indexOf('//') + 2).split('/')[0];
    return /\.ts\.net$/i.test(host) && host.indexOf(' ') < 0;
  }

  private isTailnetAddress(url: string): boolean {
    let host: string = url;
    if (host.indexOf('://') >= 0) {
      host = host.substring(host.indexOf('://') + 3);
    }
    const slash: number = host.indexOf('/');
    if (slash >= 0) {
      host = host.substring(0, slash);
    }
    const colon: number = host.indexOf(':');
    if (colon >= 0) {
      host = host.substring(0, colon);
    }
    host = host.toLowerCase();
    if (host.endsWith('.ts.net')) {
      return true;
    }
    const parts: string[] = host.split('.');
    if (parts.length === 4) {
      const first: number = Number(parts[0]);
      const second: number = Number(parts[1]);
      if (first === 100 && second >= 64 && second <= 127) {
        return true;
      }
    }
    return false;
  }

  /** 失败提示：全部候选都在 Tailscale 内网时给出针对性说明 */
  private candidateFailureMessage(): string {
    if (this.pairCandidates.length === 0) {
      return '所有候选地址都无法连接';
    }
    let tailnet: number = 0;
    for (const candidate of this.pairCandidates) {
      if (this.isTailnetAddress(candidate)) {
        tailnet += 1;
      }
    }
    if (tailnet === this.pairCandidates.length) {
      return '候选地址全部位于 Tailscale 内网（100.x / *.ts.net）。已启用内嵌隧道时会自动经 tunnel 连接；若仍未连上，请检查 Tailscale 登录状态。';
    }
    return '所有候选地址都无法连接';
  }

  private tryNextCandidate(): void {
    if (this.pairIndex >= this.pairCandidates.length) {
      const message: string = this.candidateFailureMessage();
      this.pairCandidates = [];
      this.publish(ConnectionState.FAILED);
      AppStorage.setOrCreate<string>('connectionMessage', message);
      return;
    }
    const url: string = this.pairCandidates[this.pairIndex];
    this.pairIndex += 1;
    AppStorage.setOrCreate<string>('pairingHint',
      '尝试第 ' + this.pairIndex + '/' + this.pairCandidates.length + ' 个地址：' + url);
    const profile: GatewayProfile = {
      wsUrl: url,
      pairCode: this.pairCode,
      leaseToken: '',
      inviteToken: '',
      accessToken: '',
      relayNodeId: this.relayNodeId,
      relayAgentPubKey: this.relayAgentPubKey
    };
    this.connect(profile);
  }

  private scheduleNextCandidate(): void {
    if (this.pairCandidates.length === 0) return;
    if (this.pairIndex >= this.pairCandidates.length) {
      const message: string = this.candidateFailureMessage();
      this.pairCandidates = [];
      this.publish(ConnectionState.FAILED);
      AppStorage.setOrCreate<string>('connectionMessage', message);
      return;
    }
    const generation: number = this.connectionGeneration;
    const nextIndex: number = this.pairIndex;
    setTimeout(() => {
      if (generation !== this.connectionGeneration || nextIndex !== this.pairIndex) return;
      this.tryNextCandidate();
    }, 300);
  }

  /** 启用/停用「网关经内嵌 tailnet」：连接地址改走本机代理端口 */
  setTailnetProxy(enabled: boolean, localPort: number): void {
    this.tailnetProxyEnabled = enabled;
    this.tailnetProxyPort = localPort;
  }

  /** 允许下一次连接重新尝试 tailnet 路由 */
  resetTailnetAttempt(): void {
    this.tailnetAttemptFailed = false;
  }

  /** 注册 tailnet 启动器（由应用层注入：打开并启动内嵌隧道） */
  setTailnetEnabler(enabler: () => void): void {
    this.tailnetEnabler = enabler;
  }

  /** 注册端点改写器（EasyTier 等应用内隧道：返回改写后的 ws 地址，空串表示不改写） */
  setEndpointRewriter(rewriter: (url: string) => string): void {
    this.endpointRewriter = rewriter;
  }

  /** 注册「端点属于应用内隧道」判定（决定它是否被当成局域网地址） */
  /** 注入 EasyTier 网关候选地址推导（引擎 ready 时把当前 ws 地址换算成虚拟网网关地址） */
  setEasyTierCandidateProvider(provider: (url: string) => string): void {
    this.easyTierCandidateProvider = provider;
  }

  setEndpointTunnelDetector(detector: (url: string) => boolean): void {
    this.endpointTunnelDetector = detector;
  }

  /**
   * 注册「配对载荷自带 EasyTier 参数」的落库回调：
   * 网关在 route=easytier 的二维码里带 network/secret/gatewayIpv4，
   * App 收到后直接填进内嵌节点设置，用户不用手抄密钥。
   */
  setEasyTierApplier(applier: (info: EasyTierPairingInfo) => void): void {
    this.easytierApplier = applier;
  }

  /**
   * 注册「网络切换后重建 EasyTier 引擎」的回调：
   * Wi-Fi ↔ 蜂窝 时底层 socket 已失效，必须让引擎重新 bind 并重新打洞/连中继，
   * 否则会一直抱着一条死链路，看起来「切网络就再也连不上」。
   */
  setEasyTierRebinder(rebinder: () => void): void {
    this.easytierRebinder = rebinder;
  }

  /** 注册「换网络 / 回前台后重建内嵌 tailnet 引擎」的回调（tsnet 不会自己重绑 socket）。 */
  setTailnetRebinder(rebinder: () => void): void {
    this.tailnetRebinder = rebinder;
  }

  /** 需要走 EasyTier 线路时拉起引擎（用户开过才启动，未开启时什么都不做）。 */
  setEasyTierEnabler(enabler: () => void): void {
    this.easytierEnabler = enabler;
  }

  /** 注册 tailnet 拨号器（由应用层注入：返回改写后的 ws 地址，空串表示直连） */
  setTailnetDialer(dialer: (url: string) => string): void {
    this.tailnetDialer = dialer;
  }

  /** 当前网关地址（供 UI 解析 tailnet 目标） */
  currentWsUrl(): string {
    return this.currentProfile !== null ? this.currentProfile.wsUrl : '';
  }

  /** 用当前 profile 重新连接（代理切换后调用） */
  reconnectCurrent(): void {
    if (this.currentProfile !== null) {
      this.connect(this.currentProfile, true);
    }
  }

  /** 每轮每条线路最多尝试 3 次，用完就换下一条（不做定时冷却） */
  private static readonly ROUTE_ATTEMPTS_PER_ROUND: number = 3;
  /** 完整轮过几遍仍连不上就不再自动重试（圆点保持灰色，等换网/手动重连） */
  private static readonly ROUTE_MAX_ROUNDS: number = 3;

  private noteRouteFailure(): void {
    let kind: string = this.attemptKind;
    if (kind.length === 0) {
      return;
    }
    // Cloudflare quick tunnel 也会被 kindOfUrl 归到 public；单独识别出来，
    // 失败后隐藏「Cloudflare」这一项并提示原因，而不是静默回退让人以为点了没反应。
    if (kind === 'public' && this.currentProfile !== null && this.isCloudflareEndpoint(this.currentProfile.wsUrl)) {
      kind = 'cloudflare';
    }
    // 第一轮每条线路只试 1 次：先快速把候选线路都探一遍，谁通就用谁（用户等不起）；
    // 之后几轮才给每条线路最多 3 次（引擎可能还在热身）。
    const limit: number = this.routeRounds === 0 ? 1 : GatewayClient.ROUTE_ATTEMPTS_PER_ROUND;
    // 隧道地址失败（超时/解析不了/握手失败）就把它记进「本主机的无效隧道地址」，
    // 之后 tailnetCandidates 会直接跳过它，不再每轮都拿一个解析不了的 *.ts.net 去撞。
    // 以前只在「拨到 HTTP 200」这一种极窄的情况下才拉黑，超时和 DNS 失败完全不管，
    // 所以那些死域名永远留在候选里。
    if (kind === 'tailscale') {
      const target: string = this.currentProfile !== null ? this.currentProfile.wsUrl : '';
      this.markInvalidTailnet(target);
    }
    const used: number = (this.kindFailures.get(kind) ?? 0) + 1;
    this.kindFailures.set(kind, used);
    if (used >= limit) {
      // 这条线路本轮用完了：立刻换下一条，不做定时冷却、也不再回头重试
      this.routeExhausted.add(kind);
      this.kindFailures.set(kind, 0);
      Logger.warn('route ' + kind + ' used ' + limit + ' attempt(s) this round, move to next route');
      // Cloudflare/公网入口失败时给出原因：否则用户看到「点了没反应」（实际是隧道不可达后静默回退）。
      if (kind === 'cloudflare') {
        AppStorage.setOrCreate<string>('pairingHint',
          'Cloudflare 隧道暂不可用（网关限流或隧道已断开），已自动回退到可用线路');
      } else if (kind === 'public') {
        AppStorage.setOrCreate<string>('pairingHint', '公网入口不可达，已自动回退到可用线路');
      }
    }
  }

  private noteRouteSuccess(): void {
    // 连上就用它：清空本轮所有失败记录与出局线路，之后不再主动尝试别的线路
    // 「无效隧道地址」黑名单只在「这次就是隧道连上的」时才清：
    // 以前只要任意线路连上（哪怕走局域网/公网）就整份清空，
    // 于是那些手机上根本解析不了的 *.ts.net 域名每轮都被重新放回候选，永远清不掉。
    if (this.attemptKind === 'tailscale') {
      this.forgiveInvalidTailnet(this.currentProfile !== null ? this.currentProfile.wsUrl : '');
    }
    this.kindFailures.clear();
    this.routeExhausted.clear();
    this.routeRounds = 0;
  }

  /** EasyTier 是否没有未解决的失败（健康 + 不在冷却 + 未出局） */
  private easyTierIssueFree(): boolean {
    return this.easyTierHealthy() && !this.easyTierCoolingDown() && !this.routeExhausted.has('easytier');
  }

  private isKindBlocked(kind: string): boolean {
    return this.routeExhausted.has(kind);
  }

  private kindOfUrl(url: string): string {
    if (this.isTailnetAddress(url)) {
      return 'tailscale';
    }
    try {
      if (this.endpointTunnelDetector(url)) {
        return 'easytier';
      }
    } catch (err) {
    }
    return this.isLocalEndpoint(url) ? 'lan' : 'public';
  }

  /** 解析 ws://host:port/path → [host, port]；非 ws 地址返回空 */
  private parseWsHostPort(url: string): string[] {
    const scheme: number = url.indexOf('://');
    let rest: string = scheme >= 0 ? url.substring(scheme + 3) : url;
    const slash: number = rest.indexOf('/');
    if (slash >= 0) {
      rest = rest.substring(0, slash);
    }
    let port: string = url.startsWith('wss') || url.startsWith('https') ? '443' : '80';
    const colon: number = rest.lastIndexOf(':');
    let host: string = rest;
    if (colon > 0) {
      host = rest.substring(0, colon);
      port = rest.substring(colon + 1);
    }
    if (host.length === 0) {
      return [];
    }
    return [host, port];
  }

  /** 单次 TCP 可达性探测（1.2s 超时），成功即 true；不建立 WS。 */
  private probeTcpReachable(url: string): Promise<boolean> {
    return new Promise<boolean>((resolve) => {
      const target: string[] = this.parseWsHostPort(url);
      if (target.length < 2) {
        resolve(false);
        return;
      }
      const tcp: socket.TCPSocket = socket.constructTCPSocketInstance();
      let settled: boolean = false;
      const finish = (ok: boolean): void => {
        if (settled) {
          return;
        }
        settled = true;
        try {
          tcp.close();
        } catch (closeErr) {
        }
        resolve(ok);
      };
      setTimeout(() => finish(false), GatewayClient.HEDGE_PROBE_TIMEOUT_MS);
      try {
        tcp.connect({
          address: { address: target[0], port: Number.parseInt(target[1], 10) },
          timeout: GatewayClient.HEDGE_PROBE_TIMEOUT_MS
        }, (err: BusinessError) => {
          finish(err === undefined || err === null);
        });
      } catch (probeErr) {
        finish(false);
      }
    });
  }

  /**
   * 主线路拨号期间并行探测其它种类的线路：谁先 TCP 可达就切过去。
   * 只对「非主线路种类」的候选探测，避免两条同类线路抢同一个本地代理。
   */
  private hedgeProbeAlternatives(profile: GatewayProfile, primaryUrl: string, primaryKind: string): void {
    // 用户明确指定了线路（公网 / Cloudflare / 局域网 / EasyTier）时不做「谁先通就切谁」：
    // 否则主线路还在建连，另一条可达的 LAN/Tailscale 会先被 hedge 切走，
    // 表现就是「点公网，结果连到 Tailscale/局域网」。失败由正常 failover 兜底。
    const pinnedRoute: string = AppStorage.get<string>('preferredRoute') ?? '';
    if (pinnedRoute === 'public' || pinnedRoute === 'cloudflare' || pinnedRoute === 'lan' || pinnedRoute === 'easytier') {
      Logger.info('hedge skipped: pinned route=' + pinnedRoute);
      return;
    }
    this.hedgeToken += 1;
    const myToken: number = this.hedgeToken;
    const ordered: string[] = this.orderEndpoints(this.allEndpoints);
    const alternatives: string[] = [];
    for (const url of ordered) {
      if (url === primaryUrl || url === profile.wsUrl) {
        continue;
      }
      const kind: string = this.kindOfUrl(url);
      if (kind === primaryKind || alternatives.indexOf(url) >= 0) {
        continue;
      }
      alternatives.push(url);
      if (alternatives.length >= 2) {
        break;
      }
    }
    if (alternatives.length === 0) {
      return;
    }
    setTimeout(() => {
      for (const candidate of alternatives) {
        void this.probeTcpReachable(candidate).then((ok: boolean) => {
          if (!ok || this.hedgeToken !== myToken) {
            return;
          }
          if (this.state !== ConnectionState.CONNECTING || this.handshakeActivated) {
            return;
          }
          Logger.warn('hedge: ' + candidate + ' reachable, switch before timeout');
          this.switchEndpoint(candidate);
        });
      }
    }, 350);
  }

  /** 黑名单：按当前主机 id 隔离 */
  private invalidTailnetList(): string[] {
    const hostId: string = CredentialStore.get().activeGatewayId();
    const cached: string[] | undefined = this.invalidTailnetCache.get(hostId);
    if (cached !== undefined) {
      return cached;
    }
    let list: string[] = [];
    try {
      const raw: string = PreferencesStore.get().getString('invalidTailnet:' + hostId, '');
      if (raw.length > 0) {
        const parsed = JSON.parse(raw) as string[];
        if (Array.isArray(parsed)) {
          list = parsed;
        }
      }
    } catch (err) {
      list = [];
    }
    this.invalidTailnetCache.set(hostId, list);
    return list;
  }

  private markInvalidTailnet(url: string): void {
    if (url.length === 0) {
      return;
    }
    // 只对 tailnet 地址生效：以前把当前 profile 的局域网/公网地址也拉黑，
    // 结果是「所有线路都被标记不可用」，表现为另一台主机莫名从列表里消失、再也连不上。
    if (!this.isTailnetAddress(url)) {
      return;
    }
    const list: string[] = this.invalidTailnetList();
    if (list.indexOf(url) >= 0) {
      return;
    }
    list.push(url);
    const hostId: string = CredentialStore.get().activeGatewayId();
    this.invalidTailnetCache.set(hostId, list);
    try {
      PreferencesStore.get().putString('invalidTailnet:' + hostId, JSON.stringify(list));
    } catch (err) {
      Logger.warn('persist invalid tailnet endpoint failed');
    }
    Logger.warn('tailnet endpoint marked invalid for this host: ' + url);
  }

  /**
   * 某条隧道地址刚连通了：只把它自己从黑名单里移出去，不动其它条目。
   * 不能整份清空——本次连接走的可能是一条好的 100.x，而黑名单里记的是另一条
   * 解析不了的 *.ts.net；整份清空会让死域名立刻回到候选，5 秒后又被拉黑，来回抖。
   */
  private forgiveInvalidTailnet(url: string): void {
    if (url.length === 0) {
      return;
    }
    const list: string[] = this.invalidTailnetList();
    const at: number = list.indexOf(url);
    if (at < 0) {
      return;
    }
    list.splice(at, 1);
    const hostId: string = CredentialStore.get().activeGatewayId();
    this.invalidTailnetCache.set(hostId, list);
    try {
      PreferencesStore.get().putString('invalidTailnet:' + hostId, JSON.stringify(list));
    } catch (err) {
    }
    Logger.info('forgave tailnet endpoint: ' + url);
  }

  /** 连上之后清空当前主机的「无效隧道地址」黑名单（只在换网时用）。 */
  private clearInvalidTailnetForActiveHost(): void {
    const hostId: string = CredentialStore.get().activeGatewayId();
    const had: string[] | undefined = this.invalidTailnetCache.get(hostId);
    if (had === undefined || had.length === 0) {
      return;
    }
    this.invalidTailnetCache.set(hostId, []);
    try {
      PreferencesStore.get().putString('invalidTailnet:' + hostId, '[]');
    } catch (err) {
    }
    Logger.info('cleared invalid tailnet blacklist for ' + hostId + ' (' + had.length + ' entries)');
  }

  private hostOfUrl(url: string): string {
    let rest: string = url;
    const schemeIndex: number = rest.indexOf('://');
    if (schemeIndex >= 0) {
      rest = rest.substring(schemeIndex + 3);
    }
    const slash: number = rest.indexOf('/');
    if (slash >= 0) {
      rest = rest.substring(0, slash);
    }
    const at: number = rest.lastIndexOf('@');
    if (at >= 0) {
      rest = rest.substring(at + 1);
    }
    const colon: number = rest.indexOf(':');
    if (colon >= 0) {
      rest = rest.substring(0, colon);
    }
    return rest;
  }

  private effectiveWsUrl(url: string): string {
    if (!this.tailnetProxyEnabled || this.tailnetProxyPort <= 0) {
      return url;
    }
    const host: string = this.hostOfUrl(url);
    if (host === '127.0.0.1' || host === 'localhost') {
      return url;
    }
    // 只有 tailnet 地址才该走本机代理。以前「代理开着就把任何地址都改成 127.0.0.1:18080」，
    // 局域网地址会被塞进 tsnet 去拨（tsnet 路由不到 192.168.x），10 秒超时后连接被关，
    // 于是「连上 → 升级隧道 → 10 秒后断开 → 回落局域网」无限循环。
    if (!this.isTailnetAddress(url)) {
      return url;
    }
    return 'ws://127.0.0.1:' + this.tailnetProxyPort;
  }

  connect(profile: GatewayProfile, keepReconnect: boolean = false): void {
    // 失败后多个路径（401 重试、候选推进、网络事件）可能在同一帧里连续发起连接，
    // 这会在 UI 线程堆出一串同步 socket 操作，表现为「Tailscale 一连上就卡几秒」。
    // 这里统一节流到 400ms 一次。
    const nowAttempt: number = Date.now();
    if (nowAttempt - this.lastConnectAttemptAt < 400) {
      const wait: number = 400 - (nowAttempt - this.lastConnectAttemptAt);
      setTimeout(() => {
        try {
          this.connect(profile);
        } catch (retryErr) {
        }
      }, wait);
      return;
    }
    this.lastConnectAttemptAt = nowAttempt;
    // 新连接开始时清掉上一次的 hello 身份：否则「添加新主机」会拿旧 gatewayId
    // 命中旧档案，把旧主机覆盖掉（切换列表永远只剩一个）。
    this.helloGatewayIdOwn = '';
    this.rtcPlan = null;
    this.rtcActive = false;
    this.stopRtcHeartbeat();
    AppStorage.setOrCreate<string>('gatewayId', '');
    if (this.networkBearer === 'cellular' && this.isLocalEndpoint(profile.wsUrl)) {
      const rewritten: string = this.cellularEndpoint(profile.wsUrl);
      if (rewritten !== profile.wsUrl) {
        Logger.info('cellular rewrite endpoint ' + profile.wsUrl + ' -> ' + rewritten);
        const next: GatewayProfile = {
          wsUrl: rewritten,
          pairCode: profile.pairCode,
          leaseToken: profile.leaseToken,
          inviteToken: profile.inviteToken,
          accessToken: profile.accessToken,
          relayNodeId: profile.relayNodeId,
          relayAgentPubKey: profile.relayAgentPubKey,
          token: profile.token
        };
        profile = next;
      }
    }
    // Tailscale 开启时或目标是 tailnet 地址：等隧道就绪后走隧道（最多 ~37s，之后回退直连避免卡死）
    // 只有目标是 tailnet 地址时才等隧道；普通局域网/公网入口立即连接（隧道在后台预热）
    const tailscaleEnabled: boolean = AppStorage.get<boolean>('tailscaleTunnelEnabled') ?? false;
    // 只有 tailnet 目标、或蜂窝下连局域网地址时才必须等隧道；
    // 同网段的局域网地址直接拨号更快，也不该被「隧道启动中」卡住最多 37 秒。
    const tunnelNeeded: boolean = this.isTailnetAddress(profile.wsUrl) ||
      (this.networkBearer === 'cellular' && this.isLocalEndpoint(profile.wsUrl) && tailscaleEnabled);
    if (tunnelNeeded && !this.tailnetReady()) {
      const stage: string = AppStorage.get<string>('tailscaleStage') ?? 'disabled';
      if (!this.tailnetEnablerCalled) {
        this.tailnetEnablerCalled = true;
        Logger.info('gateway auto-enable embedded tunnel for ' + profile.wsUrl);
        this.tailnetEnabler();
      }
      if (stage !== 'failed' && this.tunnelWaitCount < 25) {
        this.tunnelWaitCount++;
        Logger.info('gateway wait tunnel stage=' + stage + ' attempt=' + this.tunnelWaitCount);
        setTimeout(() => {
          this.connect(profile, keepReconnect);
        }, 1500);
        return;
      }
    }
    this.tailnetEnablerCalled = false;
    this.tunnelWaitCount = 0;
    this.disconnect();
    this.reconnectEnabled = keepReconnect;
    this.intentionalClose = false;
    this.currentProfile = profile;
    this.profile = profile;
    const stableGatewayKey: string = (profile.relayNodeId !== undefined && profile.relayNodeId.length > 0)
      ? profile.relayNodeId
      : (CredentialStore.get().activeGatewayId().length > 0 ? CredentialStore.get().activeGatewayId() : 'direct-gateway');
    SessionStore.get().prepareGateway(stableGatewayKey);
    this.handshakeHello = false;
    this.handshakePaired = false;
    this.handshakeNeedsPair = profile.pairCode.length > 0 && (profile.token === undefined || profile.token.length === 0);
    this.handshakeActivated = false;
    if (!this.suppressConnecting) {
      this.publish(ConnectionState.CONNECTING);
    }
    const ws: webSocket.WebSocket = webSocket.createWebSocket();
    this.ws = ws;

    ws.on('open', () => {
      if (this.ws !== ws) return;
      this.suppressConnecting = false;
      AppStorage.setOrCreate<boolean>('gatewayCredentialRejected', false);
      Logger.info('gateway open ' + profile.wsUrl);
      this.pairCandidates = [];
      this.pairIndex = 0;
      if (profile.relayNodeId !== undefined && profile.relayNodeId.length > 0 &&
          profile.relayAgentPubKey !== undefined && profile.relayAgentPubKey.length > 0) {
        try {
          this.relaySession = new RelaySession(profile.relayNodeId, base64Decode(profile.relayAgentPubKey));
          this.sendBinary(this.relaySession.hello);
          AppStorage.setOrCreate<string>('pairingHint', '中继 E2EE 握手已发起…');
          return;
        } catch (err) {
          Logger.error('relay session init failed: ' + (err instanceof Error ? err.message : String(err)));
          this.relaySession = null;
        }
      }
      AppStorage.setOrCreate<string>('transportKind',
        profile.relayNodeId !== undefined && profile.relayNodeId.length > 0 ? 'relay' : 'direct');
      AppStorage.setOrCreate<string>('pairingHint', '通道已建立，等待网关认证…');
    });
    ws.on('message', (err: BusinessError, data: string | ArrayBuffer) => {
      if (this.ws !== ws) return;
      this.lastFrameAt = Date.now();
      if (err) {
        Logger.error('gateway message error: ' + JSON.stringify(err));
        return;
      }
      if (this.relaySession !== null) {
        if (typeof data === 'string') {
          Logger.warn('relay expected binary frame, got text');
          return;
        }
        this.handleRelayPacket(new Uint8Array(data));
        return;
      }
      if (typeof data === 'string') {
        this.handleTextFrame(data);
      } else {
        Logger.info('gateway frame(binary) ' + data.byteLength);
      }
    });
    ws.on('close', (err: BusinessError, result: webSocket.CloseResult) => {
      if (this.ws !== ws) return;
      // 隧道路由被秒断：别再立刻切回隧道，否则会「直连 ↔ 隧道」每 0.8 秒来回切，
      // 表现就是页面连接状态一直闪。等网络变化 / 换主机 / 隧道重新就绪再重试。
      if (this.usingTailnetRoute) {
        this.usingTailnetRoute = false;
        // 蜂窝下没有「直连」可退（局域网地址不可达），不能标记失败，否则会一直卡在直连上
        if (this.networkBearer !== 'cellular') {
          this.tailnetAttemptFailed = true;
          Logger.warn('tailnet route closed right after connect, stay on direct route (bearer=' + this.networkBearer + ')');
        } else {
          Logger.warn('tailnet route closed on cellular, reconnect via tunnel');
        }
      }
      this.stopHeartbeat();
      Logger.warn('gateway close ' + JSON.stringify(result));
      this.connectionGeneration++;
      this.rejectPending('连接已断开，请重试');
      SessionStore.get().clearPendingPrompts();
      const wasConnected: boolean = this.state === ConnectionState.CONNECTED;
      this.ws = null;
      this.relaySession = null;
      this.publish(ConnectionState.DISCONNECTED);
      if (this.reconnectEnabled && !this.intentionalClose && this.pairCandidates.length === 0) this.scheduleReconnect();
      else if (!wasConnected) this.scheduleNextCandidate();
    });
    ws.on('error', (err: BusinessError) => {
      if (this.ws !== ws) return;
      Logger.error('gateway error ' + JSON.stringify(err));
      // 隧道拨号拿到 HTTP 200：这台主机的记录里存着别台主机的 tailnet 地址（拨到了网页），
      // 不是偶发网络问题。拉黑它并计入失败，否则会自动升级 → 10 秒后断开 → 回落，无限循环。
      const errText: string = JSON.stringify(err);
      if (this.usingTailnetRoute && errText.indexOf('"code":200') >= 0) {
        this.markInvalidTailnet(this.currentProfile !== null ? this.currentProfile.wsUrl : '');
        this.tailnetFailureCount += 1;
        this.tailnetAttemptFailed = true;
      }
      // EasyTier 链路上建连失败（连上本地转发端口却拿不到 hello，最终被对端 200 关闭）：
      // 说明引擎没有可用对端，立刻计入失败并回落，不能一直卡在 EasyTier 上重试。
      if (this.usingEasyTierRoute) {
        this.blockEasyTier('ws error on easytier route ' + errText.slice(0, 40));
        this.usingEasyTierRoute = false;
      }
      // 握手 401：网关拒绝了保存的设备凭据（token 失效/被轮换，或一次性配对码已消费）。
      // 记录本身绝不删除：只标记凭据失效并提示重新配对，避免「连不上 = 记录被清除」的观感。
      if (JSON.stringify(err).indexOf('401') >= 0) {
        Logger.warn('gateway credential rejected (401): saved credential no longer valid');
        // 先用存储里最新的凭据重试（内存 profile 可能持有被轮换掉的旧 token）
        const stored: SavedGateway | null = CredentialStore.get().load();
        const currentForRefresh: GatewayProfile | null = this.currentProfile;
        if (stored !== null && currentForRefresh !== null &&
            (stored.token !== currentForRefresh.token || stored.accessToken !== currentForRefresh.accessToken ||
             stored.pairCode !== currentForRefresh.pairCode)) {
          Logger.info('refresh credential from store and retry current host');
          this.failSocket(ws);
          const refreshed: GatewayProfile = {
            wsUrl: currentForRefresh.wsUrl,
            pairCode: stored.pairCode,
            leaseToken: currentForRefresh.leaseToken,
            inviteToken: stored.inviteToken,
            accessToken: stored.accessToken,
            token: stored.token,
            relayNodeId: stored.relayNodeId,
            relayAgentPubKey: stored.relayAgentPubKey
          };
          this.connect(refreshed, true);
          return;
        }
        // 诊断：打印所有保存记录的凭据概况（不含 token 本身）
        try {
          const activeForLog: string = CredentialStore.get().activeGatewayId();
          for (const rec of CredentialStore.get().list()) {
            Logger.warn('credDiag id=' + rec.id + ' active=' + (rec.id === activeForLog) +
              ' name=' + rec.name + ' url=' + rec.wsUrl +
              ' tokenLen=' + rec.token.length + ' accessLen=' + rec.accessToken.length +
              ' pairLen=' + rec.pairCode.length + ' relay=' + rec.relayNodeId +
              ' eps=' + (rec.endpoints !== undefined ? rec.endpoints.length : 0));
          }
        } catch (diagErr) {
        }
        // 先只换 token、不换 URL 地试一遍：记录被别的网关 token 覆盖过时，
        // 这台网关的正确凭据通常还在另一条重复记录里。成功后会由 persistProfile 写回，
        // 因此这一步既修连接也修数据；换 URL 试旧逻辑会把用户带到另一台主机上。
        const currentUrlProfile: GatewayProfile | null = this.currentProfile;
        if (currentUrlProfile !== null) {
          // 只允许向「同一台网关」的档案借凭据：网关实例 id 不同却互借 token，
          // 等于拿 B 机的钥匙开 A 机的门；成功了还会把 B 机写成活动主机（切主机又跳回来）。
          const hostGatewayId: string = CredentialStore.get().findById(
            CredentialStore.get().activeGatewayId())?.gatewayId ?? '';
          for (const rec of CredentialStore.get().list()) {
            if (rec.id === CredentialStore.get().activeGatewayId()) {
              continue;
            }
            if (rec.token.length === 0 || this.altTokenTried.indexOf(rec.id) >= 0) {
              continue;
            }
            const recGatewayId: string = rec.gatewayId !== undefined ? rec.gatewayId : '';
            if (hostGatewayId.length > 0 && recGatewayId.length > 0 && recGatewayId !== hostGatewayId) {
              continue;
            }
            this.altTokenTried.push(rec.id);
            if (rec.token === currentUrlProfile.token) {
              continue;
            }
            Logger.warn('401: retry same url with token from record ' + rec.id);
            this.failSocket(ws);
            const sameUrl: GatewayProfile = {
              wsUrl: currentUrlProfile.wsUrl,
              pairCode: currentUrlProfile.pairCode,
              leaseToken: currentUrlProfile.leaseToken,
              inviteToken: currentUrlProfile.inviteToken,
              accessToken: currentUrlProfile.accessToken,
              token: rec.token,
              relayNodeId: currentUrlProfile.relayNodeId,
              relayAgentPubKey: currentUrlProfile.relayAgentPubKey
            };
            this.connect(sameUrl, true);
            return;
          }
        }
        // 先尝试从「同一台网关的重复记录」借凭据写回当前主机（不需要换主机）
        if (this.mergeSiblingCredentials()) {
          const current: GatewayProfile | null = this.currentProfile;
          if (current !== null) {
            const refreshed: GatewayProfile = {
              wsUrl: current.wsUrl,
              pairCode: CredentialStore.get().load() !== null ? (CredentialStore.get().load() as SavedGateway).pairCode : current.pairCode,
              leaseToken: current.leaseToken,
              inviteToken: current.inviteToken,
              accessToken: CredentialStore.get().load() !== null ? (CredentialStore.get().load() as SavedGateway).accessToken : current.accessToken,
              token: CredentialStore.get().load() !== null ? (CredentialStore.get().load() as SavedGateway).token : current.token,
              relayNodeId: current.relayNodeId,
              relayAgentPubKey: current.relayAgentPubKey
            };
            Logger.info('retry current host with merged credential');
            this.failSocket(ws);
            this.connect(refreshed, true);
            return;
          }
        }
        // 以前这里会自动拿「别的主机」的凭据去连（等同偷偷替用户切换主机），
        // 结果用户在 A 上看到连上了 B、切过去又被拽回来。绝不允许跨主机切换：
        // 只提示重新配对，换成哪台由用户自己在「切换主机」里决定。
        this.altCredentialTried = [];
        AppStorage.setOrCreate<boolean>('gatewayCredentialRejected', true);
        AppStorage.setOrCreate<string>('pairingHint', '设备凭据已失效，请重新扫码配对');
      }
      this.failSocket(ws);
    });

    // WebRTC 协商的硬性前提（网关侧判断）：channel 必须是 'control' 且用 token 认证。
    // 只有同时满足「用户开启 RTC」+「有 token」+「探测可用」时才改 channel；
    // 其余情况保持 'mobile'，行为与接入前完全一致。
    // 安全点：即使协商失败，网关照样按 control 通道承载业务，WS 不会因此不可用。
    const rtcWanted: boolean = (AppStorage.get<boolean>('webRtcTransportEnabled') ?? false) &&
      (AppStorage.get<string>('webRtcProbe') ?? '') === 'ok' &&
      profile.token !== undefined && profile.token.length > 0;
    Logger.info('rtcWanted=' + String(rtcWanted) +
      ' enabled=' + String(AppStorage.get<boolean>('webRtcTransportEnabled') ?? false) +
      ' probe=' + (AppStorage.get<string>('webRtcProbe') ?? 'null') +
      ' token=' + String(profile.token !== undefined && profile.token.length > 0));
    const header: Record<string, string> = {
      'X-DSH-Channel': 'mobile',
      'X-DSH-Device-ID': this.deviceId(),
      // 网关按这个头把「可信设备」显示成真实机型；没有它只能回退成「鸿蒙设备」。
      'X-DSH-Device-Name': deviceNameHeader(),
      'X-DSH-Client-Type': 'harmonyos'
    };
    // 配对码必须走子协议 dsh-pair.<code>（网关按 Sec-WebSocket-Protocol 解析）；token 走 Authorization。
    // 业务连接不再带 transport-intent：RTC 信令走独立连接（RtcSocketPlan）。
    let protocol: string = 'dsh-mobile-v1';
    if (profile.token !== undefined && profile.token.length > 0) {
      header['Authorization'] = 'Bearer ' + profile.token;
    } else if (profile.pairCode.length > 0) {
      protocol = 'dsh-mobile-v1, dsh-pair.' + profile.pairCode;
    }
    let connectUrl: string = this.effectiveWsUrl(profile.wsUrl);
    this.usingTailnetRoute = false;
    this.usingEasyTierRoute = false;
    // EasyTier 内嵌节点优先：网关线路是私有虚拟网地址时，交给引擎的本机端口转发。
    // 改写失败（引擎没就绪）就保持原地址，让连接按普通局域网路径失败并提示。
    try {
      const rewritten: string = this.endpointRewriter(profile.wsUrl);
      if (rewritten.length > 0 && rewritten !== profile.wsUrl) {
        connectUrl = rewritten;
        this.usingEasyTierRoute = true;
      }
    } catch (rewriteErr) {
      Logger.warn('endpoint rewriter failed: ' + JSON.stringify(rewriteErr));
    }
    // 对齐 iOS NodeForwarding：隧道就绪时把「逻辑端点」原样交给节点拨号（路径/查询参数保留），
    // 只把连接端点换成本机转发端口；失败后回落直连。
    const tailnetTarget: boolean = this.isTailnetAddress(profile.wsUrl);
    if (tailnetTarget) {
      this.tailnetAttemptFailed = false;
    }
    // 局域网直连必须「同网段」：跨网段的私有地址在本网络下不可达，
    // 当成直连会让隧道分支被跳过（换主机/换 Wi-Fi 后连不上的典型原因）。
    // 同网段局域网地址优先直连：即使 Tailscale 隧道开着，Wi-Fi 直连也比绕隧道更快、更省电。
    // 只有用户显式首选 Tailscale（preferredRoute=tailscale）或强制隧道时才走 tsnet。
    const preferredRouteNow: string = AppStorage.get<string>('preferredRoute') ?? '';
    const prefersTailnetDirect: boolean = preferredRouteNow === 'tailscale';
    // 用户明确选了「公网」或「Cloudflare」时，必须按该入口直连：
    // 否则下面的 tailnet 改写会把 Cloudflare/公网地址塞给 tsnet 拨号，
    // 表现就是「点了公网，实际连到 Tailscale」。
    const prefersDirectPublic: boolean = preferredRouteNow === 'public' || preferredRouteNow === 'cloudflare';
    const lanDirect: boolean = this.isLocalEndpoint(profile.wsUrl) && this.sameSubnetAsPhone(profile.wsUrl) &&
      this.networkBearer === 'wifi' && !this.forceTailnet && !prefersTailnetDirect;
    if (this.isLocalEndpoint(profile.wsUrl) && !this.sameSubnetAsPhone(profile.wsUrl)) {
      Logger.warn('LAN endpoint ' + profile.wsUrl + ' not on local subnet ' + this.localIpv4Subnet() + ', skip direct');
    }
    // EasyTier 已经改写成本机转发端口时，绝不能再被下面的 Tailscale 分支覆盖成 18080：
    // 那会把「10.144.144.1 的 EasyTier 端点」塞进 tsnet 去拨（tsnet 路由不到），
    // 表现为连上 10 秒后被关、又回落、再连，同时把 EasyTier 线路彻底废掉。
    const easyTierDial: boolean = this.usingEasyTierRoute;
    if (easyTierDial) {
      Logger.info('easytier dial keeps its own forward port, skip tailnet override');
    }
    if (!easyTierDial && !lanDirect && !prefersDirectPublic && this.tailnetReady()
      && (tailnetTarget || !this.tailnetAttemptFailed)) {
      // 非 tailnet 地址（局域网/公网）改走隧道时，dialer 的目标必须是这台网关的
      // tailnet 端点——把局域网 IP 交给 tsnet 是拨不通的（10 秒超时后连接被关）。
      let dialTarget: string = profile.wsUrl;
      if (!tailnetTarget) {
        const viaTailnet: string = this.tailnetEndpointFromRecord();
        if (viaTailnet.length > 0) {
          dialTarget = viaTailnet;
        }
      }
      const dialed: string = this.tailnetDialer(dialTarget);
      if (dialed.length > 0) {
        connectUrl = dialed;
        this.usingTailnetRoute = true;
      } else if (tailnetTarget) {
        // 隧道入口必须走代理，dialer 没准备好就短暂重试，绝不直连
        Logger.warn('tunnel dialer not ready, retry shortly');
        this.scheduleConnectRetry(profile, keepReconnect, 600);
        return;
      }
    } else if (!easyTierDial && tailnetTarget && !this.tailnetReady()) {
      Logger.info('tunnel not ready yet for ' + profile.wsUrl);
      this.scheduleConnectRetry(profile, keepReconnect, 800);
      return;
    }
    // 记录本次尝试的线路种类：失败时按种类累计，3 次即冷却并换下一条线
    this.attemptKind = this.usingEasyTierRoute ? 'easytier'
      : (this.usingTailnetRoute ? 'tailscale' : this.kindOfUrl(profile.wsUrl));
    AppStorage.setOrCreate<boolean>('transportTailnet', this.usingTailnetRoute);
    // 切换主机圆点/徽标用：EasyTier 私有网线路与中继、内嵌 Tailscale 同属「非局域网直连」，显示为蓝色。
    AppStorage.setOrCreate<boolean>('transportEasyTier', this.usingEasyTierRoute);
    // 单一事实来源：设置页「连接方式」与状态标签都读它，保证地址 / 方式 / 标签三者一致
    const routeKindNow: string = this.routeKindOf(profile);
    Logger.info('routeKind=' + routeKindNow + ' ws=' + profile.wsUrl +
      ' et=' + (this.usingEasyTierRoute ? '1' : '0') + ' tt=' + (this.usingTailnetRoute ? '1' : '0') +
      ' relay=' + (profile.relayNodeId !== undefined ? profile.relayNodeId : '') +
      ' tunnel=' + (this.endpointTunnelDetector(profile.wsUrl) ? '1' : '0'));
    AppStorage.setOrCreate<string>('connectionRoute', routeKindNow);
    // 断线时 connectionRoute 会被清空，但「上一次走的是哪条线」对界面仍有意义：
    // 徽标用它兜底，避免连接态抖动的瞬间退回「公网/局域网」的猜测。
    AppStorage.setOrCreate<string>('lastRoute', routeKindNow);
    Logger.info('transport path ' + (this.usingEasyTierRoute ? 'easytier' : (this.usingTailnetRoute ? 'tailnet' : 'direct')) +
      ' url=' + connectUrl);
    Logger.info('gateway connect url=' + connectUrl + ' tailnet=' + this.usingTailnetRoute + ' logical=' + profile.wsUrl);
    // 独立 RTC 信令连接参数：按最终 URL / 凭据生成；无 token 则本次不协商。
    if (profile.token !== undefined && profile.token.length > 0) {
      const rtcHeaders: Record<string, string> = {
        'X-DSH-Channel': 'control',
        'X-DSH-Transport-Intent': 'negotiate-v1',
        'X-DSH-Device-ID': this.deviceId(),
        'X-DSH-Device-Name': deviceNameHeader(),
        'X-DSH-Client-Type': 'harmonyos',
        'Authorization': 'Bearer ' + profile.token
      };
      this.rtcPlan = {
        url: connectUrl,
        headers: rtcHeaders,
        protocol: 'dsh-mobile-v1',
        gatewayId: AppStorage.get<string>('gatewayId') ?? ''
      };
    } else {
      this.rtcPlan = null;
    }
    // 主线路拨号的同时，对其它种类的线路做并行可达性探测（谁先通就切谁）
    this.hedgeProbeAlternatives(profile, profile.wsUrl, this.attemptKind);
    ws.connect(connectUrl, { header: header, protocol: protocol }, (err: BusinessError) => {
      if (this.ws !== ws) return;
      if (err) {
        Logger.error('gateway connect callback failed: ' + JSON.stringify(err));
        this.failSocket(ws);
      }
    });
    // 单次尝试的硬超时：netstack/内嵌代理有时会挂到 10 秒以上才报错，
    // 用户等不起。4 秒没连上就直接判定这条线路本次失败，立刻试下一条。
    if (this.attemptTimer !== 0) {
      clearTimeout(this.attemptTimer);
    }
    const attemptTarget: webSocket.WebSocket = ws;
    const attemptKind: string = this.attemptKind;
    const attemptTimeout: number = this.attemptTimeoutFor(attemptKind);
    this.attemptTimer = setTimeout(() => {
      this.attemptTimer = 0;
      if (this.ws !== attemptTarget) {
        return;
      }
      Logger.warn('attempt timeout ' + String(attemptTimeout) + 'ms on route ' + attemptKind + ', switch to next route');
      this.failSocket(attemptTarget);
    }, attemptTimeout);
  }

  private clearAttemptTimer(): void {
    if (this.attemptTimer !== 0) {
      clearTimeout(this.attemptTimer);
      this.attemptTimer = 0;
    }
  }

  private failSocket(ws: webSocket.WebSocket): void {
    this.suppressConnecting = false;
    if (this.ws !== ws) return;
    this.clearAttemptTimer();
    // 这条线路又失败一次：本轮用满 3 次就换下一条线
    this.noteRouteFailure();
    this.usingEasyTierRoute = false;
    if (this.usingTailnetRoute) {
      this.usingTailnetRoute = false;
      const target: string = this.currentProfile?.wsUrl ?? '';
      if (this.isTailnetAddress(target)) {
        this.tailnetFailureCount += 1;
        // 隧道链路连续失败两次：很可能引擎已经「假 Running」（后台被释放网络后 Dial 全超时），
        // 先重建引擎（=重启 App 的效果）再重试，避免一直在僵尸引擎上打转。
        if (this.tailnetFailureCount === 2) {
          try {
            Logger.warn('tailnet failures=2, rebuild engine before retry');
            this.tailnetRebinder();
          } catch (rebuildErr) {
            Logger.warn('tailnet rebuild on failure failed: ' + JSON.stringify(rebuildErr));
          }
        }
        if (this.tailnetFailureCount >= 2) {
          // Tailscale 连续失败：按 Cloudflare → 局域网 降级
          Logger.warn('gateway tailnet failed ' + this.tailnetFailureCount + ' times, degrading');
          this.fallbackAfterTailnet(target);
        } else {
          Logger.warn('gateway tailnet route failed, retrying via tunnel');
          this.tailnetAttemptFailed = false;
          setTimeout(() => {
            this.switchToNextTailnetCandidate();
          }, 800);
        }
      } else {
        Logger.warn('gateway tailnet route failed, fallback to direct');
        this.tailnetAttemptFailed = true;
      }
    } else if (this.tailnetReady() && this.isLocalEndpoint(this.currentProfile?.wsUrl ?? '')) {
      Logger.warn('gateway LAN direct failed, retry via embedded tunnel');
      this.forceTailnet = true;
    }
    this.stopHeartbeat();
    const wasConnected: boolean = this.state === ConnectionState.CONNECTED;
    this.ws = null;
    this.relaySession = null;
    this.connectionGeneration++;
    this.rejectPending('连接异常，请重试');
    SessionStore.get().clearPendingPrompts();
    try { ws.close(); } catch (err) { }
    this.publish(ConnectionState.FAILED);
    if (this.reconnectEnabled && !this.intentionalClose && this.pairCandidates.length === 0) this.scheduleReconnect();
    else if (!wasConnected) this.scheduleNextCandidate();
  }

  /**
   * 心跳保活（对齐参考实现）：
   * - 每 20s 向网关发 {"type":"ping"}
   * - 超过 60s 未收到任何帧判定连接失效并触发重连
   * - 应用在后台时不发送
   */
  private startHeartbeat(): void {
    this.stopHeartbeat();
    const ws: webSocket.WebSocket | null = this.ws;
    if (ws === null) return;
    this.lastFrameAt = Date.now();
    this.heartbeatTimer = setInterval(() => {
      if (this.ws !== ws) {
        this.stopHeartbeat();
        return;
      }
      // 60s 无任何帧 = 连接已死：前后台都要检测。
      // 之前后台直接 return，把失效检测也跳过了 —— 后台被服务器/NAT 闲置踢线后，
      // 客户端停留在僵尸「已连接」且永不重连，只能重启 App（用户实测的断连问题）。
      const staleFor: number = Date.now() - this.lastFrameAt;
      if (staleFor > 60000) {
        const lifecycle: string = AppStorage.get<string>('appLifecycle') ?? 'foreground';
        Logger.warn('heartbeat timeout: no frame in ' + Math.round(staleFor / 1000).toString()
          + 's (lifecycle=' + lifecycle + '), reconnecting');
        this.failSocket(ws);
        return;
      }
      const lifecycle: string = AppStorage.get<string>('appLifecycle') ?? 'foreground';
      if (lifecycle === 'background') return;
      try {
        ws.send('{"type":"ping"}', (err: BusinessError) => {
          if (err) Logger.warn('heartbeat ping failed: ' + JSON.stringify(err));
        });
      } catch (err) {
        Logger.warn('heartbeat ping threw: ' + String(err));
      }
    }, 20000);
  }

  private stopHeartbeat(): void {
    if (this.heartbeatTimer !== 0) {
      clearInterval(this.heartbeatTimer);
      this.heartbeatTimer = 0;
    }
  }

  /** 重连时按优先级重新挑选端点：Tailscale → 公网 → 局域网（蜂窝下跳过局域网） */
  private reconnectBest(): void {
    const current: string = this.currentProfile !== null ? this.currentProfile.wsUrl : '';
    if (current.length === 0) {
      this.scheduleReconnect();
      return;
    }
    const ordered: string[] = this.orderEndpoints(this.allEndpoints);
    const ready: boolean = this.tailnetReady();
    let best: string = current;
    for (const url of ordered) {
      if (this.isTailnetAddress(url)) {
        if (!ready) {
          continue;
        }
        if (Date.now() < this.tailnetBlockedUntil) {
          continue;
        }
        best = url;
        break;
      }
      // EasyTier 未就绪或刚失败过：跳过，别拿虚拟 IP 干等超时
      if (this.isEasyTierEndpoint(url)) {
        if (!this.easyTierReady() || this.easyTierCoolingDown()) {
          continue;
        }
        this.ensureEasyTierStarted();
        best = url;
        break;
      }
      if (this.networkBearer === 'cellular' && this.isLocalEndpoint(url)) {
        continue;
      }
      best = url;
      break;
    }
    // 用户明确选了路线时，别把连接从这条路线挪走（否则与 maybeRestore 互相拉扯）
    const preferred: string = AppStorage.get<string>('preferredRoute') ?? '';
    // 首选只在「这条线还健康」时生效；一旦失败/冷却就照常换下一条，
    // 否则用户点过 EasyTier 之后再也不好自动切到 Tailscale（永远卡在死路上）。
    if (preferred === 'easytier' && this.isEasyTierEndpoint(current) && this.easyTierHealthy() &&
        !this.isKindBlocked('easytier') && this.easyTierIssueFree()) {
      this.connect(this.currentProfile as GatewayProfile, true);
      return;
    }
    if (preferred === 'tailscale' && this.isTailnetAddress(current) && !this.isKindBlocked('tailscale') &&
        this.tailnetFailureCount === 0) {
      this.connect(this.currentProfile as GatewayProfile, true);
      return;
    }
    if (best.length > 0 && best !== current) {
      Logger.info('reconnect switch endpoint ' + current + ' -> ' + best);
      this.switchEndpoint(best);
    } else {
      this.connect(this.currentProfile as GatewayProfile, true);
    }
  }

  /** 重置自动重连计数（连接成功 / 换网络 / 用户手动重连时调用）。 */
  /**
   * 应用网关下发的 EasyTier 参数：只在与本地指纹不同时落库（并触发引擎重启）。
   * 这样「网关换了密钥」不再需要用户重新扫码。
   */
  private applyGatewayEasytierConfig(frame: GatewayFrame): void {
    const network: string = frame.easytierNetwork ?? '';
    const secret: string = frame.easytierSecret ?? '';
    const gatewayIpv4: string = frame.easytierGatewayIpv4 ?? '';
    const peers: string = frame.easytierPeers ?? '';
    if (network.length === 0 || secret.length === 0) {
      return;
    }
    this.gatewayEasytierIpv4 = gatewayIpv4;
    const fingerprint: string = network + '|' + secret + '|' + gatewayIpv4 + '|' + peers;
    if (fingerprint === this.easytierConfigFingerprint) {
      return;
    }
    this.easytierConfigFingerprint = fingerprint;
    Logger.info('easytier config from gateway: network=' + network + ' gateway=' + gatewayIpv4);
    try {
      this.easytierApplier({
        network: network,
        secret: secret,
        gatewayIpv4: gatewayIpv4,
        listenPort: 0,
        peers: peers
      });
    } catch (applyErr) {
      Logger.warn('easytier config apply failed: ' + JSON.stringify(applyErr));
    }
  }

  private resetAutoRetry(): void {
    this.reconnectAttempt = 0;
    if (this.autoRetryExhausted) {
      this.autoRetryExhausted = false;
      AppStorage.setOrCreate<boolean>('autoRetryExhausted', false);
    }
  }

  /** 回到「自动选路」：清掉首选线路并按当前网络重新排序重连（切换主机弹窗的「自动」档） */
  autoRouteNow(): boolean {
    try {
      PreferencesStore.get().putString('preferredRoute', '');
    } catch (err) {
    }
    AppStorage.setOrCreate<string>('preferredRoute', '');
    this.resetAutoRetry();
    this.routeExhausted.clear();
    this.kindFailures.clear();
    this.routeRounds = 0;
    const profile: GatewayProfile | null = this.currentProfile;
    if (profile === null) {
      return false;
    }
    // 按当前网络重新挑一条最合适的线路（局域网 / EasyTier / Tailscale / 公网）
    this.reconnectBest();
    return true;
  }

  /** 设置页「连接」按钮：用户手动发起，先解除自动重连暂停再连。 */
  clearAutoRetryPause(): void {
    this.resetAutoRetry();
  }

  /** 设置页/占位：用户手动点「重新连接」时调用，解除自动重连暂停并立即重试一次。 */
  retryNow(): void {
    this.resetAutoRetry();
    const profile: GatewayProfile | null = this.currentProfile;
    if (profile === null) {
      return;
    }
    this.connect(profile, true);
  }

  private scheduleReconnect(): void {
    if (!this.reconnectEnabled || this.intentionalClose || this.currentProfile === null || this.reconnectTimer !== 0) return;
    if (this.autoRetryExhausted) return;
    // 有界重试：连续失败 8 次（约 1+2+3+5+8+13+20+30s）就停下，不再每 30s 无限重拨。
    // 恢复条件：换网络（applyBearer）、用户手动重连/切换主机/扫码，或连接成功。
    if (this.reconnectAttempt >= AUTO_RECONNECT_LIMIT) {
      this.autoRetryExhausted = true;
      Logger.warn('auto reconnect exhausted after ' + this.reconnectAttempt + ' attempts');
      AppStorage.setOrCreate<boolean>('autoRetryExhausted', true);
      AppStorage.setOrCreate<string>('pairingHint',
        '已停止自动重连（连续失败 ' + this.reconnectAttempt + ' 次）：换网络或手动点一次「重新连接」');
      this.publish(ConnectionState.FAILED);
      return;
    }
    // 前几条候选要「连不上立刻切下一条」：起步延迟压到 300ms，前四次都在 1 秒内，
    // 只有连续多轮失败才逐步退避（避免一直在后台空转重拨）。
    // 用户要的体感是「这条不通马上试下一条」，而不是等 1 秒再试。
    const schedule: number[] = [300, 500, 800, 1000, 2000, 4000, 8000, 15000];
    const delay: number = schedule[Math.min(this.reconnectAttempt, schedule.length - 1)];
    this.reconnectAttempt += 1;
    AppStorage.setOrCreate<string>('pairingHint', '连接中断，' + Math.ceil(delay / 1000) + ' 秒后重试');
    this.reconnectTimer = setTimeout(() => {
      this.reconnectTimer = 0;
      if (!this.intentionalClose && this.currentProfile !== null) this.reconnectBest();
    }, delay);
  }

  savedGateways(): SavedGateway[] {
    return CredentialStore.get().list();
  }

  /**
   * 合并同一台主机的重复记录（切换主机列表里同名的两条其实是同一台）。
   * 返回合并掉的条数；调用方据此判断要不要刷新列表。
   */
  dedupeHosts(): number {
    const merged: number = CredentialStore.get().dedupeHosts();
    if (merged > 0) {
      Logger.warn('hosts deduped: ' + merged + ' duplicate record(s)');
    }
    return merged;
  }

  /** 当前活动主机的 id（没有保存记录时为空串）。 */
  activeGatewayId(): string {
    return CredentialStore.get().activeGatewayId();
  }

  /** 修改主机的本机备注名与类型（对齐小程序编辑主机）。 */
  renameGateway(id: string, alias: string, deviceKind: string): boolean {
    return CredentialStore.get().rename(id, alias, deviceKind) !== null;
  }

  switchGateway(id: string): boolean {
    this.resetAutoRetry();
    const saved: SavedGateway | null = CredentialStore.get().setActive(id);
    if (saved === null) return false;
    // 记住用户选的就是这条档案：本次连接落盘只能写回它，不能被 gatewayId 匹配带去别的重复档案
    this.explicitHostId = saved.id;
    Logger.info('SWITCH_HOST id=' + saved.id + ' url=' + saved.wsUrl +
      ' endpoints=' + String(saved.endpoints !== undefined ? saved.endpoints.length : 0));
    // 切主机 = 换了一台完全不同的网关：把上一台的链路状态全部清掉。
    // 不清会踩两个坑（都要重启 App 才好）：
    //   1) 内嵌 tailnet 代理的 Go 侧目标还指向上一台主机，effectiveWsUrl 会把
    //      新主机地址也改写成 127.0.0.1:18080 → 实际连到旧机器，认证/握手全错；
    //   2) 上一台留下的 tailnetAttemptFailed / 端点池 / 失败计数会让新主机
    //      一上来就跳过隧道、只用旧端点，表现为「切回去就再也连不上」。
    this.resetTransportForHostSwitch();
    // 切换主机后立刻清掉上一台的会话列表并重新拉取：
    // 否则界面会停在旧主机的列表（或空列表），用户以为「没加载出来」，只能靠重启 App 恢复。
    SessionStore.get().resetForHostSwitch();
    this.pairCandidates = [];
    this.pairIndex = 0;
    AppStorage.setOrCreate<string>('gatewayName', saved.name);
    // 目标主机的候选地址池：优先用它自己保存过的同网段地址（换过 Wi-Fi/主机后
    // 记录里的第一条局域网地址可能属于别的网段），否则退回记录里的地址。
    const pool: string[] = [];
    if (saved.wsUrl.length > 0) {
      pool.push(saved.wsUrl);
    }
    const savedList: string[] = saved.endpoints !== undefined ? saved.endpoints : [];
    // 记录里的端点可能被历史 bug 污染：别的网关的保存地址混进了这条档案。
    // 不过滤的话，切到这台主机会先拿 B/C 机的地址去拨（连错机器 → 401 → 又跳回来），
    // 表现就是「切到别的主机，列表加载不出来，还自动跳回去」。
    const ownGatewayId: string = saved.gatewayId !== undefined ? saved.gatewayId : '';
    const foreign: string[] = [];
    for (const rec of CredentialStore.get().list()) {
      if (rec.id === saved.id) {
        continue;
      }
      const recGatewayId: string = rec.gatewayId !== undefined ? rec.gatewayId : '';
      if (ownGatewayId.length > 0 && recGatewayId.length > 0 && recGatewayId === ownGatewayId) {
        continue;
      }
      if (rec.wsUrl.length > 0) {
        foreign.push(rec.wsUrl);
      }
      if (rec.endpoints !== undefined) {
        for (const one of rec.endpoints) {
          foreign.push(one);
        }
      }
    }
    for (const one of savedList) {
      if (one.length === 0 || pool.indexOf(one) >= 0) {
        continue;
      }
      if (foreign.indexOf(one) >= 0) {
        Logger.warn('switchGateway: drop foreign endpoint ' + one + ' from record ' + saved.id);
        continue;
      }
      pool.push(one);
    }
    this.allEndpoints = pool;
    let target: string = saved.wsUrl;
    if (this.isLocalEndpoint(target) && !this.sameSubnetAsPhone(target)) {
      const alt: string | undefined = pool.find((one: string) =>
        this.isLocalEndpoint(one) && this.sameSubnetAsPhone(one));
      if (alt !== undefined) {
        Logger.info('host switch: ' + saved.name + ' LAN endpoint not on local subnet, use ' + alt);
        target = alt;
      }
    }
    const profile: GatewayProfile = {
      wsUrl: target, pairCode: saved.pairCode, leaseToken: '',
      inviteToken: saved.accessToken.length > 0 ? '' : saved.inviteToken,
      accessToken: saved.accessToken, token: saved.token,
      relayNodeId: saved.relayNodeId, relayAgentPubKey: saved.relayAgentPubKey
    };
    this.connect(profile, true);
    return true;
  }

  /** 主机切换时的链路状态复位（保留用户凭据与「要连接」的意图）。 */
  private resetTransportForHostSwitch(): void {
    this.disconnect();
    this.intentionalClose = false;
    this.reconnectEnabled = true;
    this.currentProfile = null;
    this.allEndpoints = [];
    this.helloEndpointsNow = [];
    this.usingTailnetRoute = false;
    this.usingEasyTierRoute = false;
    this.forceTailnet = false;
    this.tailnetAttemptFailed = false;
    this.tailnetFailureCount = 0;
    this.tailnetBlockedUntil = 0;
    this.easyTierBlockedUntil = 0;
    this.clearEasyTierSwitchTimer();
    this.tailnetEnablerCalled = false;
    this.easytierEnablerCalled = false;
    this.altTokenTried = [];
    // 关键：禁用到上一台主机的内嵌代理改写，等新主机需要隧道时由 dialer 重新指向。
    this.tailnetProxyEnabled = false;
    this.tailnetProxyPort = 0;
    AppStorage.setOrCreate<boolean>('transportTailnet', false);
    AppStorage.setOrCreate<boolean>('transportEasyTier', false);
    AppStorage.setOrCreate<string>('connectionRoute', '');
  }

  removeGateway(id: string): boolean {
    const wasActive: boolean = CredentialStore.get().activeGatewayId() === id;
    const removed: boolean = CredentialStore.get().remove(id);
    if (removed && wasActive) {
      this.disconnect();
      const next: SavedGateway | null = CredentialStore.get().load();
      if (next !== null) this.switchGateway(next.id);
    }
    return removed;
  }

  generation(): number {
    return this.connectionGeneration;
  }

  private rejectPending(reason: string): void {
    this.queuedLaneRequests.forEach((entry: QueuedLaneRequest) => entry.reject(new Error(reason)));
    this.queuedLaneRequests.clear();
    if (this.requestLanes !== null) this.requestLanes = null;
    this.pending.forEach((request: PendingRequest) => {
      clearTimeout(request.timer);
      request.reject(new Error(reason));
    });
    this.pending.clear();
  }

  isConnected(): boolean {
    return this.state === ConnectionState.CONNECTED;
  }

  private maybeActivate(): void {
    if (this.handshakeActivated || !this.handshakeHello || (this.handshakeNeedsPair && !this.handshakePaired)) return;
    this.handshakeActivated = true;
    this.reconnectEnabled = true;
    this.reconnectAttempt = 0;
    this.clearAttemptTimer();
    this.noteRouteSuccess();
    // 只有「这次真的是经隧道连上」才清零隧道失败计数。
    // 局域网连上就清零会让「升级到隧道失败 → 回落局域网 → 下一次又升级」无限循环，
    // 表现就是连接每 10 秒断一次（网关日志里一串 code=1000 的正常关闭）。
    if (this.usingTailnetRoute) {
      this.tailnetFailureCount = 0;
      this.tailnetBlockedUntil = 0;
      this.tailnetAttemptFailed = false;
    }
    this.pairCandidates = [];
    const profile: GatewayProfile | null = this.currentProfile;
    if (profile !== null) {
      if (profile.relayNodeId !== undefined && profile.relayNodeId.length > 0) {
        // 中继连接也要记「最近使用」，否则下次启动还是直连那台旧主机
        CredentialStore.get().markConnected(profile.relayNodeId, profile.wsUrl);
      } else {
        this.persistProfile(profile.token ?? '', '');
      }
    }
    if (profile !== null) {
      // 记录当前实际使用的端点与类型，供设置页展示（局域网优先 / 蜂窝自动切公网）
      AppStorage.setOrCreate<string>('activeEndpoint', profile.wsUrl);
      AppStorage.setOrCreate<string>('endpointKind', this.isLocalEndpoint(profile.wsUrl) ? 'local' : 'public');
    }
    AppStorage.setOrCreate<string>('pairingHint', '已连接：' + (profile !== null ? profile.wsUrl : '网关'));
    this.resetAutoRetry();
    this.tailnetNameCandidates = [];
    this.tailnetNameIdx = 0;
    this.publish(ConnectionState.CONNECTED);
    this.startHeartbeat();
    // 开了 Tailscale 隧道且当前走的是局域网：连上后立即升级，不等下一次轮询（2s）。
    // 没开隧道 / 非局域网入口时不做任何动作，保持局域网或 Cloudflare 的实际链路。
    if (profile !== null && this.isLocalEndpoint(profile.wsUrl) && !this.tailnetAttemptFailed &&
        this.tailnetReady() && (AppStorage.get<boolean>('tailscaleTunnelEnabled') ?? false)) {
      setTimeout(() => {
        try {
          this.reconnectViaTailnet();
        } catch (upgradeErr) {
        }
      }, 0);
    }
    SessionStore.get().resumeAfterConnect();
    this.requestDefaults();
    // 连上就拉一次网关当前 EasyTier 参数：密钥以网关为准，
    // 网关重启/换密钥后手机能自动校正，不用重新扫码。
    setTimeout(() => {
      try {
        this.requestGatewayEasytier();
      } catch (easytierReqErr) {
        Logger.warn('request gateway easytier failed: ' + JSON.stringify(easytierReqErr));
      }
    }, 1200);
    // 默认模型不在 defaults 帧里，单独拉一次（会话设置 / 模型页展示用）
    this.requestDefaultModel();
    this.requestModelsCatalog();
    this.requestAgentPresets();
    this.requestPermissionOptions();
    this.send(GatewayRequests.host());
    this.send(GatewayRequests.workspaces());
    this.send(GatewayRequests.sessions());
  }

  send(text: string): boolean {
    if ((this.ws === null && !this.rtcActive) || this.state !== ConnectionState.CONNECTED) {
      Logger.warn('send skipped: not connected');
      return false;
    }
    // WebRTC 已选中且 DataChannel 可用时，业务帧走 DC（低延迟、不占 WS 带宽）。
    // 发送失败就继续用 WS —— 这是「不让用户连不上」的兜底，不做任何重试。
    if (this.rtcTextSender !== null) {
      try {
        if (this.rtcTextSender(text)) {
          return true;
        }
      } catch (rtcSendErr) {
        Logger.warn('rtc send failed, fallback to ws: ' + ((rtcSendErr as Error).message ?? ''));
      }
    }
    if (this.rtcActive) {
      // RTC 已接管但这次没发出去：立刻降级回 WS，避免请求一直等超时
      this.dropRtcTransport('send-failed');
      return false;
    }
    if (this.relaySession !== null) {
      if (!this.relaySession.isReady()) {
        Logger.warn('send skipped: relay session not ready');
        return false;
      }
      return this.sendBinary(this.relaySession.seal(text));
    }
    const wsNow: webSocket.WebSocket | null = this.ws;
    if (wsNow === null) {
      return false;
    }
    wsNow.send(text, (err: BusinessError) => {
      if (err) {
        // 帧太大 / 连接异常时 ws.send 会异步失败：必须立刻让等待中的请求失败，
        // 否则要等 60s 超时，期间同 lane 的发送全被 request busy 拒掉（表现就是「点了没反应」）。
        Logger.error('send failed: ' + JSON.stringify(err));
        this.rejectPending('发送失败：' + (err.message !== undefined ? err.message : '网络异常'));
      }
    });
    return true;
  }

  /**
   * 设备工具控制帧（手机 → 网关）：只在已连接时发送，且 type 必须命中白名单、长度不超过 180KB。
   * 与 RPC 请求不同，这类帧不占用正向 lane，也不会被重试/合并。
   */
  sendDeviceToolFrame(json: string): boolean {
    if (!this.isConnected() || json.length > 180_000) {
      return false;
    }
    let type: string = '';
    try {
      const rec: Record<string, Object> = JSON.parse(json) as Record<string, Object>;
      const raw: Object | undefined = rec['type'];
      type = typeof raw === 'string' ? raw as string : '';
    } catch (err) {
      return false;
    }
    if (type !== 'device-tools-register' && type !== 'device-tools-status'
      && type !== 'device-tool-state' && type !== 'device-tool-result'
      && type !== 'device-tool-cancelled') {
      return false;
    }
    return this.send(json);
  }

  /** 请求/响应：按 requestId 或帧 kind 关联，超时失败。 */
  request(body: string, matchType: string, timeoutMs: number = 10000, tolerateTimeout: boolean = false): Promise<GatewayFrame> {
    let payload: RequestPayload = {};
    try { payload = JSON.parse(body) as RequestPayload; } catch (err) { return Promise.reject(new Error('invalid request payload')); }
    const lanePolicy: GatewayRequestLanePolicy = payload.type === 'file-list' || matchType === 'sessions' ||
      matchType === 'workspaces' || matchType === 'commands' || matchType === 'history' || matchType === 'command-options'
      ? GatewayRequestLanePolicy.COALESCE_LATEST
      : (payload.type === 'plugin-bundle-set-enabled' || payload.type === 'plugin-entry-set-enabled'
        ? GatewayRequestLanePolicy.FIFO : GatewayRequestLanePolicy.REJECT_IF_BUSY);
    const correlationId: string | undefined = payload.requestId ?? payload.rpcId ?? payload.transferId ?? payload.itemId ?? payload.command;
    const request: GatewayRequest = GatewayRequestFactory.make(payload.type ?? '', matchType, payload as Record<string, Object>,
      payload.sessionId, correlationId, lanePolicy, timeoutMs);
    if (tolerateTimeout) {
      request.timeoutIsFatal = false;
    }
    return this.enqueueRequest(request, timeoutMs);
  }

  requestGateway(request: GatewayRequest, timeoutMs: number = 10000): Promise<GatewayFrame> {
    return this.enqueueRequest(request, timeoutMs);
  }

  private sendRequest(request: GatewayRequest, timeoutMs: number = 10000): boolean {
    if (!this.isConnected()) return false;
    this.requestGateway(request, timeoutMs).catch((error: Error) => Logger.warn('gateway request failed: ' + error.message));
    return true;
  }

  /** 隧道（DERP 中继）延迟远高于局域网：请求超时放宽，避免误判断线 */
  private tunnelTimeout(timeoutMs: number): number {
    return this.usingTailnetRoute ? Math.max(timeoutMs, 30000) : timeoutMs;
  }

  private enqueueRequest(request: GatewayRequest, timeoutMs: number): Promise<GatewayFrame> {
    timeoutMs = this.tunnelTimeout(timeoutMs);
    if (!this.isConnected()) return Promise.reject(new Error('not connected'));
    if (this.requestLanes === null) this.requestLanes = new GatewayRequestLanes();
    const lanes: GatewayRequestLanes = this.requestLanes;
    return new Promise<GatewayFrame>((resolve: (frame: GatewayFrame) => void, reject: (error: Error) => void) => {
      const entry: QueuedLaneRequest = { request: request, timeoutMs: timeoutMs, resolve: resolve, reject: reject };
      const result: LaneSubmission = lanes.submit(request);
      for (const cancelled of result.cancelled) {
        const previous: QueuedLaneRequest | undefined = this.queuedLaneRequests.get(cancelled);
        if (previous !== undefined) {
          this.queuedLaneRequests.delete(cancelled);
          previous.reject(new Error('request coalesced'));
        }
      }
      if (result.status === 'busy') { reject(new Error('request busy')); return; }
      this.queuedLaneRequests.set(request, entry);
      if (result.status === 'active') this.dispatchLaneRequest(lanes, entry);
    });
  }

  private dispatchLaneRequest(lanes: GatewayRequestLanes, entry: QueuedLaneRequest): void {
    const request: GatewayRequest = entry.request;
    const generation: number = this.connectionGeneration;
    this.sendCorrelated(request, entry.timeoutMs).then((frame: GatewayFrame) => {
      if (!this.queuedLaneRequests.has(request)) return;
      this.queuedLaneRequests.delete(request);
      entry.resolve(frame);
      const next: GatewayRequest | undefined = lanes.complete(request.responseKind);
      if (next !== undefined) {
        const queued: QueuedLaneRequest | undefined = this.queuedLaneRequests.get(next);
        if (queued !== undefined) this.dispatchLaneRequest(lanes, queued);
      }
    }).catch((error: Error) => {
      if (!this.queuedLaneRequests.has(request)) return;
      this.queuedLaneRequests.delete(request);
      entry.reject(error);
      // 只有「必须回执」的请求超时才判定连接坏了。
      // 会话控制类请求（goal/tasks/queue/context）在旧网关没有回执，
      // 以前一律 failSocket，等于点一下目标按钮就把整条 WebSocket 打断，页面随之全部失灵。
      if (error.message.startsWith('timeout:') && request.timeoutIsFatal !== false
        && this.connectionGeneration === generation && this.ws !== null) {
        this.failSocket(this.ws);
        return;
      }
      const next: GatewayRequest | undefined = lanes.complete(request.responseKind);
      if (next !== undefined) {
        const queued: QueuedLaneRequest | undefined = this.queuedLaneRequests.get(next);
        if (queued !== undefined) this.dispatchLaneRequest(lanes, queued);
      }
    });
  }

  private sendCorrelated(request: GatewayRequest, timeoutMs: number): Promise<GatewayFrame> {
    return new Promise<GatewayFrame>((resolve: (frame: GatewayFrame) => void, reject: (error: Error) => void) => {
      this.pendingSequence += 1;
      const pendingKey: string = 'pending-' + this.pendingSequence;
      let transferId: string = '';
      let offset: number = -1;
      let rpcId: string = '';
      let wireRequestId: string = '';
      let itemId: string = '';
      let command: string = '';
      try {
        const payload = JSON.parse(request.payload) as RequestPayload;
        transferId = payload.transferId ?? '';
        offset = payload.offset ?? -1;
        rpcId = payload.rpcId ?? '';
        wireRequestId = payload.requestId ?? '';
        itemId = payload.itemId ?? '';
        command = payload.command ?? '';
      } catch (err) { }
      const timer: number = setTimeout(() => {
        const pending: PendingRequest | undefined = this.pending.get(pendingKey);
        if (pending === undefined) return;
        this.pending.delete(pendingKey);
        reject(new Error('timeout: ' + request.responseKind));
      }, request.timeoutMilliseconds ?? timeoutMs);
      this.pending.set(pendingKey, { id: wireRequestId.length > 0 ? wireRequestId : pendingKey,
        matchType: request.responseKind, hasRequestId: wireRequestId.length > 0,
        requestType: request.requestType, transferId: transferId, offset: offset, rpcId: rpcId,
        sessionId: request.targetSessionId ?? '', correlationId: request.correlationId,
        itemId: itemId, command: command, resolve: resolve, reject: reject, timer: timer });
      if (!this.send(request.payload)) {
        clearTimeout(timer); this.pending.delete(pendingKey); reject(new Error('send failed'));
      }
    });
  }

  /**
   * 只读预览任意会话记录（对齐小程序 inspectSession）。
   *
   * 刻意不走 lane、也不在超时后 failSocket：
   * 预览是旁路操作，不能挤掉当前会话正在飞的历史/订阅请求，也不能因为目标会话
   * 不存在就把整条连接打断。
   */
  inspectSession(sessionId: string, parentSessionId?: string, mode?: string): Promise<GatewayFrame> {
    if (!this.isConnected()) {
      return Promise.reject(new Error('not connected'));
    }
    const request: GatewayRequest = GatewayRequestFactory.inspectHistory(sessionId, parentSessionId, mode);
    request.timeoutIsFatal = false;
    return this.sendCorrelated(request, 8000);
  }

  /** 开启/关闭当前会话的智能体团队协作；返回回执帧，调用方据此回滚 UI。 */
  setAgentTeamEnabled(sessionId: string, enabled: boolean): Promise<GatewayFrame> {
    const request: GatewayRequest = GatewayRequestFactory.make('agent-team-set-enabled', 'agent-team-mode-set', {
      'sessionId': sessionId,
      'enabled': enabled,
      'requestId': 'team-enable-' + Date.now().toString()
    }, sessionId, undefined, GatewayRequestLanePolicy.REJECT_IF_BUSY, 10000);
    request.timeoutIsFatal = false;
    return this.requestGateway(request, 10000);
  }

  /**
   * 立即执行一条斜杠指令（对齐小程序 executeCommand）：压缩这类 immediate 指令
   * 由主机直接执行，不经过输入框。旧网关可能不回 command-executed，超时只让本次失败，
   * 绝不因此重连（否则点一下压缩整条连接就断了）。
   */
  executeSlashCommand(sessionId: string, line: string): Promise<GatewayFrame> {
    if (!this.isConnected() || sessionId.length === 0) {
      return Promise.reject(new Error('未连接网关'));
    }
    const request: GatewayRequest = GatewayRequestFactory.executeSlashCommand(sessionId, line);
    request.timeoutIsFatal = false;
    return this.requestGateway(request, 15000);
  }

  /**
   * 导入 DeepSeek 会话记录（实验性）：把 ZIP 文件名/大小 + 目标工作区交给主机。
   * 主机侧未实现该接口时只会超时或返回错误，不会打断网关连接。
   */
  importSessions(zipName: string, workspace: string, sizeBytes: number): Promise<GatewayFrame> {
    if (!this.isConnected()) {
      return Promise.reject(new Error('未连接网关'));
    }
    const request: GatewayRequest = GatewayRequestFactory.importSessions(zipName, workspace, sizeBytes);
    return this.requestGateway(request, 60000);
  }

  /** 拉取当前会话团队快照（成员 / 任务 / enabled），用于打开菜单时对齐 DSH 端状态。 */
  requestAgentTeam(sessionId: string): Promise<GatewayFrame> {
    const request: GatewayRequest = GatewayRequestFactory.make('agent-team', 'agent-team', {
      'sessionId': sessionId
    }, sessionId);
    request.timeoutIsFatal = false;
    return this.requestGateway(request, 10000);
  }

  ping(timeoutMs: number = 8000): Promise<GatewayFrame> {
    return this.enqueueRequest(GatewayRequestFactory.ping(), timeoutMs);
  }

  requestSessions(): Promise<GatewayFrame> {
    return this.request(GatewayRequests.sessions(), 'sessions');
  }

  requestWorkspaces(): Promise<GatewayFrame> {
    return this.request(GatewayRequests.workspaces(), 'workspaces');
  }

  requestHost(): Promise<GatewayFrame> {
    return this.request(GatewayRequests.host(), 'host');
  }

  /** 打开会话：先拉历史，再订阅后续事件。 */
  openSession(sessionId: string): void {
    this.rememberOpenSession(sessionId);
    this.request(GatewayRequests.history(sessionId), 'history').catch((error: Error) => Logger.warn(error.message));
    this.requestGateway(GatewayRequestFactory.subscribe(sessionId)).catch((error: Error) => Logger.warn(error.message));
    const queue = GatewayRequestFactory.make('session-queue', 'session-queue', { 'sessionId': sessionId }, sessionId);
    this.requestGateway(queue).catch((error: Error) => Logger.warn(error.message));
    this.requestContextPanels(sessionId);
    this.requestSessionStats(sessionId);
    // 主机的 sessionStats 投影可能比历史帧晚一拍才就绪：稍后再补拉一次（与小程序同一策略）
    setTimeout(() => {
      this.requestSessionStats(sessionId);
    }, 1600);
    // 每会话运行模式（Agent 预设）：与 dsh-mobile 一致，打开会话时问一次
    const preset = GatewayRequestFactory.make('session-agent-preset', 'session-agent-preset', { 'sessionId': sessionId }, sessionId);
    this.requestGateway(preset).catch((error: Error) => Logger.warn(error.message));
  }

  /** 新建会话：返回 sessionId。 */
  /**
   * 微信 ClawBot 私聊接线控制（对齐小程序 clawbot-control 请求）。
   * action: status / sessions / route / enabled / login.start / login.poll / login.cancel / disconnect
   */
  clawbotControl(action: string, fields: Record<string, Object> = {}): Promise<GatewayFrame> {
    if (!this.isConnected()) {
      return Promise.reject(new Error('未连接网关'));
    }
    const requestId: string = 'clawbot-' + action.replace(/\./g, '-') + '-' + Date.now().toString();
    const extra: Record<string, Object> = { 'action': action, 'requestId': requestId };
    const keys: string[] = Object.keys(fields);
    for (const key of keys) {
      extra[key] = fields[key];
    }
    return this.requestGateway(GatewayRequestFactory.make('clawbot-control', 'clawbot-control', extra), 30000);
  }

  /** 切换当前会话的 Agent 预设（新会话首次发消息前有效） */
  selectAgentPreset(sessionId: string, agentPreset: string): boolean {
    if (!this.isConnected() || sessionId.length === 0 || agentPreset.length === 0) {
      return false;
    }
    const request: GatewayRequest = GatewayRequestFactory.make('select-agent-preset', 'select-agent-preset', {
      'sessionId': sessionId,
      'agentPreset': agentPreset,
      'requestId': 'select-' + agentPreset + '-' + Date.now().toString()
    }, sessionId);
    this.requestGateway(request).catch((error: Error) => Logger.warn('select agent preset failed: ' + error.message));
    return true;
  }

  createSession(workspaceId: string, agentPreset: string = ''): Promise<string> {
    return new Promise<string>((resolve: (id: string) => void, reject: (error: Error) => void) => {
      if (!this.isConnected()) {
        reject(new Error('未连接网关'));
        return;
      }
      this.requestGateway(GatewayRequestFactory.createSession('session-create-' + (++this.requestSeq), workspaceId, agentPreset), 15000).then((result: GatewayFrame) => {
        const id: string = result.sessionId !== undefined ? result.sessionId : '';
        if (id.length === 0) {
          reject(new Error('创建会话失败'));
          return;
        }
        resolve(id);
      }).catch((error: Error) => {
        reject(error);
      });
    });
  }

  renameSession(sessionId: string, title: string): boolean {
    return this.sendRequest(GatewayRequestFactory.renameSession(sessionId, title));
  }

  archiveSession(sessionId: string): boolean {
    return this.sendRequest(GatewayRequestFactory.archiveSession(sessionId));
  }

  /** 置顶 / 取消置顶：权威集合由网关的 session-pins 帧广播，这里只发写入请求。 */
  pinSession(sessionId: string, pinned: boolean): boolean {
    return this.sendRequest(GatewayRequestFactory.pinSession(sessionId, pinned));
  }

  /**
   * 按 attachmentId 拉取附件内容（图片回显用）：
   * 请求 { type: 'attachment', sessionId, attachmentId }，响应帧带 data(base64) + attachment。
   */
  requestAttachment(sessionId: string, attachmentId: string): Promise<GatewayFrame> {
    // 图片回显常常要同时拉好几张：REJECT_IF_BUSY 会让「第二张起」立刻以 request busy 失败，
    // 界面上就是「图片加载失败」。改成 FIFO 排队，一张一张来。
    // 同时超时不算连接坏（只是这张图没拿到），避免为一张图把整条 WebSocket 打断。
    const request: GatewayRequest = GatewayRequestFactory.make('attachment', 'attachment',
      { 'sessionId': sessionId, 'attachmentId': attachmentId }, sessionId, undefined,
      GatewayRequestLanePolicy.FIFO, 30000);
    request.timeoutIsFatal = false;
    return this.enqueueRequest(request, this.tunnelTimeout(30000));
  }

  /** 网关是否支持回合文件变更快照：按连接态尝试请求，旧网关会在请求失败时标为不可用。 */
  supportsWorkspaceChanges(): boolean {
    return this.isConnected();
  }

  /** 单个文件的变更差异（对齐小程序 requestChangesDiff）：value{ path,display,kind,hunks[] }。 */
  requestChangesDiff(sessionId: string, seq: number, index: number): Promise<GatewayFrame> {
    return this.requestPlugin('workspace-changes-diff',
      { 'sessionId': sessionId, 'seq': seq, 'index': index }, 15000);
  }

  /** 回合文件变更摘要（对齐小程序 requestChangesSummary）：返回帧带 value{ turn,total,added,deleted,files[] }。 */
  requestChangesSummary(sessionId: string, seq: number): Promise<GatewayFrame> {
    return this.requestPlugin('workspace-changes-summary', { 'sessionId': sessionId, 'seq': seq }, 15000);
  }

  /**
   * 向网关要当前 EasyTier 网络参数（含密钥）：网关是唯一权威来源。
   * 连上后自动调用；EasyTier 页「重新连接」前也会调用一次。
   */
  requestGatewayEasytier(): boolean {
    if (!this.isConnected()) {
      return false;
    }
    return this.sendRequest(GatewayRequestFactory.make('gateway-easytier', 'easytier-config', {},
      undefined, undefined, GatewayRequestLanePolicy.REJECT_IF_BUSY), 8000);
  }

  /** 部署级默认配置（Agent 预设 / 模型 / 权限）。 */
  requestDefaults(): boolean {
    if (!this.isConnected()) {
      return false;
    }
    return this.sendRequest(GatewayRequestFactory.simple('defaults'));
  }

  /**
   * 部署级默认模型选择（selection{provider,model,reasoningEffort}）。
   * 网关的 defaults 帧不含 model，必须单独发 default-model，否则会话设置里的
   * 「默认模型」右侧一直没有内容（只有保存过一次后才显示）。
   */
  requestDefaultModel(): boolean {
    if (!this.isConnected()) {
      return false;
    }
    return this.sendRequest(GatewayRequestFactory.simple('default-model'));
  }

  /**
   * 模型目录。
   * 带上 sessionId 才会拿到该会话的 current（当前模型）——网关无 sessionId 时只返回全局目录。
   */
  requestModelsCatalog(sessionId?: string): boolean {
    if (!this.isConnected()) {
      return false;
    }
    if (sessionId !== undefined && sessionId.length > 0) {
      return this.sendRequest(GatewayRequestFactory.make('models', 'models', { 'sessionId': sessionId }, sessionId));
    }
    return this.sendRequest(GatewayRequestFactory.simple('models'));
  }

  /** Agent 预设目录。 */
  requestAgentPresets(): boolean {
    if (!this.isConnected()) {
      return false;
    }
    return this.sendRequest(GatewayRequestFactory.simple('agent-presets'));
  }

  /**
   * 权限选项。带 sessionId 时网关才会顺带返回该会话的 sessionPermissions（当前值），
   * 不带只回全局目录 —— 进会话时必须传，否则页面只能显示全局默认。
   */
  requestPermissionOptions(sessionId?: string): boolean {
    if (!this.isConnected()) {
      return false;
    }
    if (sessionId !== undefined && sessionId.trim().length > 0) {
      const fields: Record<string, Object> = { 'sessionId': sessionId };
      return this.sendRequest(GatewayRequestFactory.make('permission-options', 'permission-options', fields, sessionId));
    }
    return this.sendRequest(GatewayRequestFactory.simple('permission-options'));
  }

  /** 目录浏览（添加工作区用）。 */
  requestDirectories(path: string): boolean {
    if (!this.isConnected()) {
      return false;
    }
    const fields: Record<string, Object> = {};
    if (path.length > 0) fields['path'] = path;
    return this.sendRequest(GatewayRequestFactory.make('directories', 'directories', fields));
  }

  /** 新建目录。 */
  createDirectory(path: string, name: string): boolean {
    if (!this.isConnected()) {
      return false;
    }
    return this.sendRequest(GatewayRequestFactory.make('directory-create', 'directory-create', { 'path': path, 'name': name }, undefined, undefined, GatewayRequestLanePolicy.REJECT_IF_BUSY));
  }

  /** 把目录添加为工作区。 */
  createWorkspace(path: string): boolean {
    if (!this.isConnected()) {
      return false;
    }
    return this.sendRequest(GatewayRequestFactory.make('workspace-create', 'workspace-create', { 'path': path }, undefined, undefined, GatewayRequestLanePolicy.REJECT_IF_BUSY));
  }

  /** 拉自动化任务目录。 */
  requestScheduleCatalog(): boolean {
    return this.sendRequest(GatewayRequestFactory.scheduleCatalog());
  }

  /**
   * 拉自动化任务目录（Promise 版）：页面据此控制「加载中 / 失败重试」与 12s 兜底超时，
   * 目录解析仍由 ScheduleStore.consume 完成（对齐小程序 requestScheduleCatalog）。
   */
  requestScheduleCatalogAsync(timeoutMs: number = 12000): Promise<GatewayFrame> {
    if (!this.isConnected()) {
      return Promise.reject(new Error('未连接网关'));
    }
    return this.requestGateway(GatewayRequestFactory.scheduleCatalog(), timeoutMs);
  }

  /** 任务运行记录（对齐小程序 requestScheduleHistory；按 requestId 关联，超时不视为断线） */
  requestScheduleHistory(sessionId: string, id: string, before?: string): Promise<GatewayFrame> {
    if (!this.isConnected()) {
      return Promise.reject(new Error('未连接网关'));
    }
    this.scheduleRequestSeq += 1;
    const requestId: string = 'schedule-history-' + this.scheduleRequestSeq;
    const request: GatewayRequest = GatewayRequestFactory.scheduleHistory(sessionId, id, 20, before, requestId);
    request.timeoutIsFatal = false;
    return this.requestGateway(request, 15000);
  }

  /**
   * 更新自动化任务：expected 为任务原始记录（乐观并发），change 只在时间规则变化时下发。
   * 回执 kind=schedule-update（updated 布尔），失败走 error 帧（reject）。
   */
  updateScheduleTask(task: ScheduleTask, title: string, prompt: string,
    change: Record<string, Object> | undefined): Promise<GatewayFrame> {
    if (!this.isConnected()) {
      return Promise.reject(new Error('未连接网关'));
    }
    this.scheduleRequestSeq += 1;
    const requestId: string = 'schedule-update-' + this.scheduleRequestSeq;
    const request: GatewayRequest = GatewayRequestFactory.scheduleUpdate(task.sessionId, task.id,
      task.raw, title, prompt, change, requestId);
    return this.requestGateway(request, 15000);
  }

  /** 删除自动化任务及其投递记录（回执 kind=schedule-delete, deleted 布尔） */
  deleteScheduleTask(task: ScheduleTask): Promise<GatewayFrame> {
    if (!this.isConnected()) {
      return Promise.reject(new Error('未连接网关'));
    }
    this.scheduleRequestSeq += 1;
    const requestId: string = 'schedule-delete-' + this.scheduleRequestSeq;
    const request: GatewayRequest = GatewayRequestFactory.scheduleDelete(task.sessionId, task.id, requestId);
    return this.requestGateway(request, 15000);
  }

  /** 启用/停用自动化任务。 */
  setScheduleEnabled(id: string, enabled: boolean): boolean {
    if (!this.isConnected()) {
      return false;
    }
    this.pluginRequestSeq += 1;
    const request: GatewayRequest = GatewayRequestFactory.make('schedule-update', 'schedule-update', {
      'requestId': 'schedule-toggle-' + this.pluginRequestSeq, 'id': id, 'enabled': enabled
    }, undefined, 'schedule-toggle-' + this.pluginRequestSeq, GatewayRequestLanePolicy.REJECT_IF_BUSY);
    return this.sendRequest(request);
  }

  /** 请求可配置的模型提供商列表。 */
  requestProviders(): Promise<GatewayFrame> {
    return this.requestGateway(GatewayRequestFactory.providers(), 15000);
  }

  /** 读取 llm 插件命名空间（模型配置）。 */
  /**
   * 通用插件请求（对齐小程序 requestPlugin）：type 即帧类型，响应 kind 由网关决定。
   * 语音输入用到的三种：speech-catalog→speech-catalog、speech-transcribe→speech-transcript、
   * speech-cancel→speech-cancelled。
   */
  requestPlugin(type: string, payload: Record<string, Object>, timeoutMs: number = 15000,
    requestIdOverride?: string): Promise<GatewayFrame> {
    this.pluginRequestSeq += 1;
    const requestId: string = requestIdOverride !== undefined && requestIdOverride.length > 0
      ? requestIdOverride : ('plugin-' + this.pluginRequestSeq);
    const fields: Record<string, Object> = { 'requestId': requestId };
    const keys: string[] = Object.keys(payload);
    for (const key of keys) {
      if (key !== 'type' && key !== 'requestId') {
        fields[key] = payload[key];
      }
    }
    const expectedKind: string = type === 'speech-transcribe' ? 'speech-transcript'
      : (type === 'speech-cancel' ? 'speech-cancelled'
      : (type === 'speech-synthesize' ? 'speech-audio'
      : (type === 'speech-stop' ? 'speech-stopped' : type)));
    // 插件请求（尤其语音）在插件未安装/未连接时可能永远不回执，
    // 不能因为超时就把整条网关连接打断。
    const request: GatewayRequest = GatewayRequestFactory.make(type, expectedKind, fields, undefined, requestId,
      GatewayRequestLanePolicy.REJECT_IF_BUSY, timeoutMs);
    request.timeoutIsFatal = false;
    return this.requestGateway(request, timeoutMs);
  }

  /** 朗读合成：请求 host DeepSeek TTS，返回 speech-audio{requestId,pcmBase64}（24k/mono/s16le）。 */
  requestSpeechSynthesize(text: string, requestId: string): Promise<GatewayFrame> {
    return this.requestPlugin('speech-synthesize', { 'text': text }, 65000, requestId);
  }

  /** 取消在途朗读合成请求（targetRequestId 是 speech-synthesize 的 requestId）。 */
  requestSpeechStop(targetRequestId: string, requestId: string): Promise<GatewayFrame> {
    return this.requestPlugin('speech-stop', { 'targetRequestId': targetRequestId }, 8000, requestId);
  }

  /** 网页搜索/获取已注册的提供方（动态列表，替代硬编码） */
  requestWebProviders(): Promise<GatewayFrame> {
    this.pluginRequestSeq += 1;
    return this.requestGateway(GatewayRequestFactory.webProviders(), 15000);
  }

  requestPluginSettings(ns: string): Promise<GatewayFrame> {
    this.pluginRequestSeq += 1;
    return this.requestGateway(GatewayRequestFactory.pluginSettings(ns, 'plugin-settings-' + this.pluginRequestSeq), 15000);
  }

  /** 自动获取可用模型（对齐小程序 discoverModels）。 */
  discoverModels(ns: string, provider: string, baseURL: string, api: string, apiKey: string): Promise<GatewayFrame> {
    this.pluginRequestSeq += 1;
    return this.requestGateway(
      GatewayRequestFactory.modelDiscover(ns, provider, baseURL, api, apiKey, 'llm-discover-' + this.pluginRequestSeq), 30000);
  }

  /** 提交 ops 变更（模型增删改，对齐小程序 plugin-settings-mutate）。 */
  mutatePluginSettings(ns: string, expectedRevision: number, ops: Object[]): Promise<GatewayFrame> {
    this.pluginRequestSeq += 1;
    return this.requestGateway(
      GatewayRequestFactory.pluginSettingsMutate(ns, expectedRevision, ops, 'plugin-settings-mutate-' + this.pluginRequestSeq), 20000);
  }

  /** 拉插件目录。 */
  requestPlugins(): boolean {
    if (!this.isConnected()) {
      return false;
    }
    let seq: number = 1;
    this.pluginRequestSeq += 1;
    seq = this.pluginRequestSeq;
    const sent: boolean = this.sendRequest(GatewayRequestFactory.pluginCatalog('plugin-' + seq));
    Logger.info('requestPlugins connected=' + this.isConnected() + ' sent=' + sent);
    return sent;
  }

  /** 启用/停用插件。 */
  setPluginEnabled(name: string, enabled: boolean): boolean {
    if (!this.isConnected()) {
      return false;
    }
    this.pluginRequestSeq += 1;
    return this.sendRequest(GatewayRequestFactory.pluginBundleSetEnabled('plugin-toggle-' + this.pluginRequestSeq, name, enabled));
  }

  /** 插件详情（plugin-detail） */
  requestPluginDetail(name: string, language: string): Promise<GatewayFrame> {
    this.pluginRequestSeq += 1;
    return this.requestGateway(GatewayRequestFactory.pluginDetail('plugin-detail-' + this.pluginRequestSeq, name, language), 20000);
  }

  /** 插件可用版本（plugin-versions） */
  requestPluginVersions(name: string): Promise<GatewayFrame> {
    this.pluginRequestSeq += 1;
    return this.requestGateway(GatewayRequestFactory.pluginVersions('plugin-versions-' + this.pluginRequestSeq, name), 20000);
  }

  /** 更新插件（plugin-update） */
  updatePlugin(name: string, version: string, registry?: string): Promise<GatewayFrame> {
    this.pluginRequestSeq += 1;
    return this.requestGateway(GatewayRequestFactory.pluginUpdate('plugin-update-' + this.pluginRequestSeq, name, version, registry), 600000);
  }

  /** 安装前检查（plugin-inspect） */
  inspectPlugin(spec: string, registry?: string): Promise<GatewayFrame> {
    this.pluginRequestSeq += 1;
    return this.requestGateway(GatewayRequestFactory.pluginInspect('plugin-inspect-' + this.pluginRequestSeq, spec, registry), 60000);
  }

  /** 安装插件（plugin-install） */
  installPlugin(spec: string, registry: string | null, enable: boolean): Promise<GatewayFrame> {
    this.pluginRequestSeq += 1;
    return this.requestGateway(GatewayRequestFactory.pluginInstall('plugin-install-' + this.pluginRequestSeq, spec, registry, enable), 600000);
  }

  /** 卸载插件（plugin-remove，旧网关回退 plugin-uninstall） */
  removePlugin(name: string): Promise<GatewayFrame> {
    this.pluginRequestSeq += 1;
    return this.requestGateway(GatewayRequestFactory.pluginRemove('plugin-remove-' + this.pluginRequestSeq, name), 120000)
      .catch((error: Error) => {
        Logger.warn('plugin-remove failed, fallback: ' + error.message);
        this.pluginRequestSeq += 1;
        return this.requestGateway(GatewayRequestFactory.pluginUninstall('plugin-uninstall-' + this.pluginRequestSeq, name), 120000);
      });
  }

  /** 查询安装状态（plugin-install-status） */
  requestPluginInstallStatus(installId: string): Promise<GatewayFrame> {
    this.pluginRequestSeq += 1;
    return this.requestGateway(GatewayRequestFactory.pluginInstallStatus('plugin-install-status-' + this.pluginRequestSeq, installId), 600000);
  }

  /** 取消安装（plugin-install-cancel） */
  cancelPluginInstall(installId: string): Promise<GatewayFrame> {
    this.pluginRequestSeq += 1;
    return this.requestGateway(GatewayRequestFactory.pluginInstallCancel('plugin-install-cancel-' + this.pluginRequestSeq, installId), 60000);
  }

  /** 读取凭据状态（plugin-credential-describe） */
  describePluginCredential(ref: string): Promise<GatewayFrame> {
    this.pluginRequestSeq += 1;
    return this.requestGateway(GatewayRequestFactory.pluginCredentialDescribe('plugin-credential-describe-' + this.pluginRequestSeq, ref), 20000);
  }

  /** 写入凭据（plugin-credential-set） */
  setPluginCredential(ref: string, secret: string): Promise<GatewayFrame> {
    this.pluginRequestSeq += 1;
    return this.requestGateway(GatewayRequestFactory.pluginCredentialSet('plugin-credential-set-' + this.pluginRequestSeq, ref, secret), 30000);
  }

  /** 组件级启用/停用（plugin-entry-set-enabled） */
  setPluginEntryEnabled(entryId: string, enabled: boolean): Promise<GatewayFrame> {
    this.pluginRequestSeq += 1;
    return this.requestGateway(GatewayRequestFactory.pluginEntrySetEnabled('plugin-entry-' + this.pluginRequestSeq, entryId, enabled), 20000);
  }

  /** 插件市场索引源 */
  requestMarketIndexes(): Promise<GatewayFrame> {
    this.pluginRequestSeq += 1;
    return this.requestGateway(GatewayRequestFactory.pluginMarketIndexes('plugin-market-indexes-' + this.pluginRequestSeq), 20000);
  }

  /** 插件安装源选项（registry / fallbackRegistries / resolved） */
  requestPluginRegistries(): Promise<GatewayFrame> {
    this.pluginRequestSeq += 1;
    return this.requestGateway(GatewayRequestFactory.pluginRegistries('plugin-registries-' + this.pluginRequestSeq), 15000);
  }

  /** 插件市场搜索 */
  searchMarket(indexUrl: string, query: string, category: string, cursor: string, limit: number): Promise<GatewayFrame> {
    this.pluginRequestSeq += 1;
    return this.requestGateway(GatewayRequestFactory.pluginMarketSearch('plugin-market-search-' + this.pluginRequestSeq,
      indexUrl, query, category, cursor, limit), 30000);
  }

  /** 写入插件市场索引源 */
  setMarketIndexes(urls: string[]): Promise<GatewayFrame> {
    this.pluginRequestSeq += 1;
    return this.requestGateway(GatewayRequestFactory.pluginMarketSetIndexes('plugin-market-set-' + this.pluginRequestSeq, urls), 20000);
  }

  /**
   * 分页加载更早历史（beforeSeq 之前）。
   * maxMessages/maxBytes 可放大：会话节点预热时一次多取几页的量，减少来回次数。
   */
  /**
   * 只补拉历史，不动订阅。
   * 关键：不要用 openSession() 做补拉 —— 那会重发 subscribe，
   * 网关每收到一次 subscribe 都会重建订阅（快照 + 重新挂流），
   * 8 秒一次的重订阅会让实时事件永远接不上（这正是「只有退出重进才刷新」的根因）。
   */
  /**
   * 重新订阅当前会话（真正的自救入口）。
   * 实测：手机端的订阅会在运行途中悄悄失效 —— 之后只有 sessions 轮询和补拉的历史帧到达，
   * 实时事件（tool/call、assistant-stream）全部收不到，表现就是「鲸尾用时在跳、步骤一行不动」，
   * 退出重进（= 重新 openSession/subscribe）才恢复。这里把它自动化。
   */
  resubscribe(sessionId: string): void {
    if (!this.isConnected() || sessionId.length === 0) {
      return;
    }
    this.rememberOpenSession(sessionId);
    Logger.info('gateway resubscribe session=' + sessionId);
    this.requestGateway(GatewayRequestFactory.subscribe(sessionId)).catch((error: Error) => Logger.warn(error.message));
  }

  requestHistoryRefresh(sessionId: string): void {
    if (!this.isConnected() || sessionId.length === 0) {
      return;
    }
    this.rememberOpenSession(sessionId);
    this.request(GatewayRequests.history(sessionId), 'history').catch((error: Error) => Logger.warn(error.message));
  }

  requestOlderHistory(sessionId: string, beforeSeq: number, historyFormatVersion: number,
    maxMessages: number = 30, maxBytes: number = 262144): boolean {
    const frame: Record<string, Object> = {
      'type': 'history',
      'sessionId': sessionId,
      'beforeSeq': beforeSeq,
      'maxMessages': maxMessages,
      'maxBytes': maxBytes,
      'view': 'conversation'
    };
    if (historyFormatVersion > 0) frame['historyFormatVersion'] = historyFormatVersion;
    return this.send(JSON.stringify(frame));
  }

  /** Read the remote file list for the active session workspace. */
  requestFileList(sessionId: string, path?: string): Promise<GatewayFrame> {
    this.requestSeq += 1;
    const request: GatewayRequest = GatewayRequestFactory.fileList(sessionId, path, 'file-list-' + this.requestSeq);
    return this.enqueueRequest(request, 30000);
  }

  /** Open a validated remote file download transfer. */
  openFileDownload(sessionId: string, path: string): Promise<GatewayFrame> {
    this.requestSeq += 1;
    const request: GatewayRequest = GatewayRequestFactory.fileDownloadOpen(sessionId, path, 'file-download-open-' + this.requestSeq);
    return this.enqueueRequest(request, 30000);
  }

  /**
   * 把 Markdown 里的文件链接（可能是绝对路径 / 工作区相对路径）解析成工作区相对路径。
   * 网关的 file-resolve 允许绝对路径，file-download-open 只接受相对路径，所以链接预览先解析再下载。
   */
  resolveFile(sessionId: string, path: string): Promise<GatewayFrame> {
    this.requestSeq += 1;
    const frame: Record<string, Object> = {
      'type': 'file-resolve', 'requestId': 'file-resolve-' + this.requestSeq,
      'sessionId': sessionId, 'path': path
    };
    return this.request(JSON.stringify(frame), 'file-resolved', 30000);
  }

  /** 提交整批问题答案（question-answer → question-response），供会话页「确认选择」弹窗使用。 */
  answerQuestion(rpcId: string, sessionId: string, answers: GatewayQuestionAnswer[]): Promise<GatewayFrame> {
    this.requestSeq += 1;
    const encoded: Record<string, Object>[] = [];
    for (const answer of answers) {
      const item: Record<string, Object> = { 'id': answer.id, 'selected': answer.selected };
      if (answer.custom !== undefined && answer.custom.trim().length > 0) {
        item['custom'] = answer.custom.trim();
      }
      encoded.push(item);
    }
    const frame: Record<string, Object> = {
      'type': 'question-answer', 'requestId': 'question-answer-' + this.requestSeq,
      'rpcId': rpcId, 'sessionId': sessionId, 'answers': encoded
    };
    return this.request(JSON.stringify(frame), 'question-response', 30000);
  }

  /** 取消等待中的问题（question-cancel → question-response）。 */
  cancelQuestion(rpcId: string, sessionId: string): Promise<GatewayFrame> {
    this.requestSeq += 1;
    const frame: Record<string, Object> = {
      'type': 'question-cancel', 'requestId': 'question-cancel-' + this.requestSeq,
      'rpcId': rpcId, 'sessionId': sessionId
    };
    return this.request(JSON.stringify(frame), 'question-response', 30000);
  }

  /** 提交工具审批决定（approval-response → approval-response 帧）。 */
  approvalResponse(rpcId: string, sessionId: string, approvalId: string, outcome: string): Promise<GatewayFrame> {
    this.requestSeq += 1;
    const frame: Record<string, Object> = {
      'type': 'approval-response', 'requestId': 'approval-response-' + this.requestSeq,
      'rpcId': rpcId, 'sessionId': sessionId, 'approvalId': approvalId, 'outcome': outcome
    };
    return this.request(JSON.stringify(frame), 'approval-response', 30000);
  }

  /** Read the next bounded base64 chunk from a download transfer. */
  readFileDownload(transferId: string, offset: number): Promise<GatewayFrame> {
    this.requestSeq += 1;
    const frame: Record<string, Object> = {
      'type': 'file-download-read', 'requestId': 'file-download-read-' + this.requestSeq,
      'transferId': transferId, 'offset': offset
    };
    return this.request(JSON.stringify(frame), 'file-download-chunk', 30000);
  }

  cancelFileDownload(transferId: string): Promise<GatewayFrame> {
    this.requestSeq += 1;
    const frame: Record<string, Object> = {
      'type': 'file-download-cancel', 'requestId': 'file-download-cancel-' + this.requestSeq,
      'transferId': transferId
    };
    return this.request(JSON.stringify(frame), 'file-download-cancelled', 10000);
  }

  /** Start an upload; caller must validate name, size and digest before invoking. */
  openFileUpload(sessionId: string, name: string, size: number, sha256: string, mediaType: string = ''): Promise<GatewayFrame> {
    this.requestSeq += 1;
    const frame: Record<string, Object> = {
      'type': 'file-upload-open', 'requestId': 'file-upload-open-' + this.requestSeq,
      'sessionId': sessionId, 'name': name, 'size': size, 'sha256': sha256
    };
    if (mediaType.length > 0) frame['mediaType'] = mediaType;
    return this.request(JSON.stringify(frame), 'file-upload-opened', 30000);
  }

  /** Send one sequential base64 upload chunk and require nextOffset from the caller. */
  uploadFileChunk(sessionId: string, uploadId: string, offset: number, data: string): Promise<GatewayFrame> {
    this.requestSeq += 1;
    const frame: Record<string, Object> = {
      'type': 'file-upload-chunk', 'requestId': 'file-upload-chunk-' + this.requestSeq,
      'sessionId': sessionId, 'uploadId': uploadId, 'offset': offset, 'data': data
    };
    return this.request(JSON.stringify(frame), 'file-upload-chunk-accepted', 30000);
  }

  finishFileUpload(sessionId: string, uploadId: string): Promise<GatewayFrame> {
    this.requestSeq += 1;
    const frame: Record<string, Object> = {
      'type': 'file-upload-finish', 'requestId': 'file-upload-finish-' + this.requestSeq,
      'sessionId': sessionId, 'uploadId': uploadId
    };
    return this.request(JSON.stringify(frame), 'file-upload-completed', 60000);
  }

  // ── 导入网页会话（实验性）：ZIP 分块上传后交给电脑端官方导入路由 ──
  openDeepseekImport(name: string, size: number, workspaceId: string): Promise<GatewayFrame> {
    this.requestSeq += 1;
    const frame: Record<string, Object> = {
      'type': 'deepseek-import-open', 'requestId': 'deepseek-import-open-' + this.requestSeq,
      'name': name, 'size': size, 'workspaceId': workspaceId
    };
    return this.request(JSON.stringify(frame), 'deepseek-import-opened', 30000);
  }

  uploadDeepseekImportChunk(uploadId: string, offset: number, data: string): Promise<GatewayFrame> {
    this.requestSeq += 1;
    const frame: Record<string, Object> = {
      'type': 'deepseek-import-chunk', 'requestId': 'deepseek-import-chunk-' + this.requestSeq,
      'uploadId': uploadId, 'offset': offset, 'data': data
    };
    return this.request(JSON.stringify(frame), 'deepseek-import-chunk-accepted', 60000);
  }

  finishDeepseekImport(uploadId: string): Promise<GatewayFrame> {
    this.requestSeq += 1;
    const frame: Record<string, Object> = {
      'type': 'deepseek-import-finish', 'requestId': 'deepseek-import-finish-' + this.requestSeq,
      'uploadId': uploadId
    };
    return this.request(JSON.stringify(frame), 'deepseek-imported', 900000);
  }

  cancelDeepseekImport(uploadId: string): Promise<GatewayFrame> {
    this.requestSeq += 1;
    const frame: Record<string, Object> = {
      'type': 'deepseek-import-cancel', 'requestId': 'deepseek-import-cancel-' + this.requestSeq,
      'uploadId': uploadId
    };
    return this.request(JSON.stringify(frame), 'deepseek-import-cancelled', 10000);
  }

  cancelFileUpload(sessionId: string, uploadId: string): Promise<GatewayFrame> {
    this.requestSeq += 1;
    const frame: Record<string, Object> = {
      'type': 'file-upload-cancel', 'requestId': 'file-upload-cancel-' + this.requestSeq,
      'sessionId': sessionId, 'uploadId': uploadId
    };
    return this.request(JSON.stringify(frame), 'file-upload-cancelled', 10000);
  }

  /** 拉上下文面板与编队快照。 */
  requestContextPanels(sessionId: string): void {
    this.sendRequest(GatewayRequestFactory.sessionControl('context-dashboard', sessionId));
    this.sendRequest(GatewayRequestFactory.sessionControl('context-fleet', sessionId));
    this.sendRequest(GatewayRequestFactory.sessionControl('context-usage', sessionId));
  }

  /**
   * 会话统计（轮次 / 步骤 / LLM 与工具耗时 / 首 token）。
   * 网关把 context-dashboard、context-fleet 划成小程序专属（App 会拿到 capability-not-enabled），
   * 但 session-stats 对 App 仍然开放，所以统计走这一帧。
   */
  requestSessionStats(sessionId: string): void {
    this.sendRequest(GatewayRequestFactory.make('session-stats', 'session-stats', { 'sessionId': sessionId }, sessionId));
  }

  requestQueue(sessionId: string): Promise<GatewayFrame> {
    const frame: Record<string, Object> = { 'type': 'session-queue', 'sessionId': sessionId };
    return this.request(JSON.stringify(frame), 'session-queue', 10000, true);
  }

  /** action: steer（立刻发送）/ remove（删除）。 */
  queueUpdate(sessionId: string, itemId: string, action: string): boolean {
    return this.sendRequest(GatewayRequestFactory.queueUpdate(sessionId, itemId, action));
  }

  /** 队列操作并等待回执：页面据此立刻反馈成功/失败（失败要把本地乐观删掉的行恢复回来）。 */
  queueUpdateAndWait(sessionId: string, itemId: string, action: string, timeoutMs: number = 10000): Promise<GatewayFrame> {
    return this.requestGateway(GatewayRequestFactory.queueUpdate(sessionId, itemId, action), timeoutMs);
  }

  /** 会话任务列表（todo_write 投影）：对齐小程序 client.requestTasks。 */
  requestTasks(sessionId: string): Promise<GatewayFrame> {
    const frame: Record<string, Object> = { 'type': 'tasks', 'sessionId': sessionId };
    return this.request(JSON.stringify(frame), 'tasks', 10000, true);
  }

  /** 会话目标快照：对齐小程序 client.requestGoal。 */
  requestGoal(sessionId: string): Promise<GatewayFrame> {
    const frame: Record<string, Object> = { 'type': 'goal', 'sessionId': sessionId };
    return this.request(JSON.stringify(frame), 'goal', 10000, true);
  }

  /** 就地编辑目标（compare-and-set：带当前 revision）。 */
  goalEdit(sessionId: string, reference: GatewayGoalReference, objective: string): boolean {
    return this.sendRequest(GatewayRequestFactory.editGoal(sessionId, reference, objective));
  }

  /** 暂停 / 继续 / 清除目标。 */
  goalAction(type: string, sessionId: string, reference: GatewayGoalReference): boolean {
    return this.sendRequest(GatewayRequestFactory.goalAction(type, sessionId, reference));
  }

  sendUserMessage(text: string, sessionId: string): boolean {
    if (!this.isConnected()) return false;
    const request: GatewayRequest = GatewayRequestFactory.message(text, [], sessionId, undefined, 'Asia/Shanghai');
    // 乐观置为「运行中」：turns 可能要几百毫秒才回第一帧事件，
    // 这段时间里首页列表不该还显示「已完成」。
    // 运行中发消息 = 进入消息队列（由用户点「立即发送」才插话）；
    // 这里不要再本地回显成会话里的用户气泡，否则看起来像「已经直接发出去了」。
    const store: SessionStore = SessionStore.get();
    if (!store.isRunning()) {
      store.notifySessionStarted(sessionId);
      // 立即本地回显（对齐小程序 appendLocalUserRow）：不等网关 echo
      store.appendOptimisticUser(text, 0);
    }
    this.requestGateway(request, 60000).then((frame: GatewayFrame) => {
      SessionStore.get().noteMessageSentAck(sessionId, frame.agentPreset);
    }).catch((error: Error) => Logger.warn('message request failed: ' + error.message));
    return true;
  }

  sendUserMessageWithAttachments(text: string, sessionId: string, files: Object[]): Promise<GatewayFrame> {
    const store: SessionStore = SessionStore.get();
    if (!store.isRunning()) {
      store.notifySessionStarted(sessionId);
      store.appendOptimisticUser(text, files.length);
    }
    this.requestSeq += 1;
    const requestId: string = 'message-' + this.requestSalt + '-' + this.requestSeq.toString();
    const payload: Record<string, Object> = { 'type': 'message', 'requestId': requestId, 'sessionId': sessionId,
      'text': text, 'images': [], 'attachments': [], 'files': files, 'clientTimeZone': 'Asia/Shanghai' };
    const pending: Promise<GatewayFrame> = this.request(JSON.stringify(payload), 'sent', 60000);
    pending.then((frame: GatewayFrame) => {
      SessionStore.get().noteMessageSentAck(sessionId, frame.agentPreset);
    }).catch(() => {
    });
    return pending;
  }

  /**
   * 带图片/文件发送：图片走 images(base64) —— 网关会把它建成 type=image 的内容块，
   * 这样 host 的「按 id 回读附件」才能命中（file 块不在 host 的引用索引里，重进会话就只剩空白）。
   * 文件仍走上传回执 receipts。
   */
  /**
   * mode 传 'steer' 表示本轮插话：会话正在运行时也能立即送达并保留图片内容；
   * 不传则主机按 'queue' 处理 —— 队列项不保留图片，运行中发图会丢（无回复、重进消失）。
   */
  sendUserMessageWithMedia(text: string, sessionId: string, images: Object[], files: Object[],
    mode: string = ''): Promise<GatewayFrame> {
    this.requestSeq += 1;
    const requestId: string = 'message-' + this.requestSalt + '-' + this.requestSeq.toString();
    const payload: Record<string, Object> = { 'type': 'message', 'requestId': requestId, 'sessionId': sessionId,
      'text': text, 'images': images, 'attachments': [], 'files': files, 'clientTimeZone': 'Asia/Shanghai' };
    if (mode.length > 0) {
      payload['mode'] = mode;
    }
    const pending: Promise<GatewayFrame> = this.request(JSON.stringify(payload), 'sent', 60000);
    pending.then((frame: GatewayFrame) => {
      SessionStore.get().noteMessageSentAck(sessionId, frame.agentPreset);
    }).catch(() => {
    });
    return pending;
  }

  cancelSession(sessionId: string): boolean {
    return this.sendRequest(GatewayRequestFactory.sessionCancel(sessionId));
  }

  disconnect(): void {
    this.stopHeartbeat();
    this.connectionGeneration++;
    this.rejectPending('连接已断开，请重试');
    SessionStore.get().clearPendingPrompts();
    this.intentionalClose = true;
    this.reconnectEnabled = false;
    this.clearTailnetSwitchTimer();
    if (this.reconnectTimer !== 0) {
      clearTimeout(this.reconnectTimer);
      this.reconnectTimer = 0;
    }
    const socket: webSocket.WebSocket | null = this.ws;
    this.ws = null;
    if (socket !== null) {
      try {
        socket.off('open');
        socket.off('message');
        socket.off('close');
        socket.off('error');
        socket.close();
      } catch (err) {
        Logger.warn('disconnect error: ' + JSON.stringify(err));
      }
    }
    this.relaySession = null;
    AppStorage.setOrCreate<string>('publicAccessState', '未连接');
    AppStorage.setOrCreate<string>('transportKind', '');
    AppStorage.setOrCreate<boolean>('transportTailnet', false);
    AppStorage.setOrCreate<boolean>('transportEasyTier', false);
    AppStorage.setOrCreate<string>('connectionRoute', '');
    this.publish(ConnectionState.DISCONNECTED);
  }

  /** 订阅解码后的控制帧；返回取消订阅函数。 */
  /** 临时诊断状态（定位实时事件链路用，问题解决后删除） */
  private frameKindCounts: Map<string, number> = new Map<string, number>();
  /** 帧种类累计（不清零）：诊断信息面板的「帧统计」 */
  private frameKindTotals: Map<string, number> = new Map<string, number>();
  private framesWithSession: number = 0;
  private diagLastAt: number = 0;

  /** 帧种类累计统计（诊断信息）：kind×count，最多前 12 类。 */
  frameStatsSummary(): string {
    if (this.frameKindTotals.size === 0) {
      return '（暂无）';
    }
    const parts: string[] = [];
    this.frameKindTotals.forEach((count: number, kind: string) => {
      parts.push(kind + '×' + count.toString());
    });
    parts.sort();
    return parts.slice(0, 8).join('  ');
  }

  onFrame(listener: (frame: GatewayFrame) => void): () => void {
    this.frameListeners.push(listener);
    return () => {
      const index: number = this.frameListeners.indexOf(listener);
      if (index >= 0) {
        this.frameListeners.splice(index, 1);
      }
    };
  }

  /** 文本帧统一入口：fail-closed 解码，非法帧只记日志、不进业务层。 */
  /** 供 RTC 层把 DataChannel 收到的业务帧交回主流程（与 WS 收到的帧同等处理） */
  handleTextFrame(text: string): void {
    this.lastRtcFrameAt = Date.now();
    let frame: GatewayFrame;
    try {
      frame = decodeFrame(text);
    } catch (err) {
      Logger.warn('gateway frame rejected: ' + (err instanceof Error ? err.message : String(err)));
      return;
    }
    // WebRTC 协商帧（transport-*）由 rtcFrameHook 消费：这些不是业务帧，
    // 交给下方业务分支只会被当成未知类型丢弃，还可能把 hello 之前的握手状态搞乱。
    if (this.rtcFrameHook !== null && typeof frame.kind === 'string' &&
        (frame.kind as string).indexOf('transport-') === 0) {
      if (this.rtcFrameHook(text)) {
        return;
      }
    }
    if (frame.kind === 'paired' && (!this.handshakeNeedsPair || frame.token === undefined || frame.token.length === 0)) {
      Logger.warn('gateway paired frame rejected: missing valid pairing token');
      return;
    }
    this.publishHello(frame);
    if (frame.kind === 'paired') {
      this.handshakePaired = true;
    }
    if (frame.kind === 'hello') {
      this.handshakeHello = true;
      // 网关每次 hello 都会下发当前可达入口：合并进候选并持久化，
      // 这样蜂窝切换后「公网入口」不会只剩配对时那批旧地址（Cloudflare 隧道换了 URL 也能跟上）。
      const helloEndpoints: string[] = Array.isArray(frame.endpoints) ? frame.endpoints as string[] : [];
      if (helloEndpoints.length > 0) {
        // 整池替换，不再追加：以前是「合并进已有池并持久化」，导致历史上每个
        // Cloudflare quick tunnel（每次重启换 URL）和每次换网产生的地址都永久堆着。
        // 后果就是切蜂窝/外网 WiFi 时，tailnet 首选失败后会逐个重试这些死地址，
        // 表现成「一直在试 cloudflare / 一直在试公网」。
        // hello 是网关此刻真实的入口列表，直接以它为准。
        this.allEndpoints = helloEndpoints.slice();
        // 单独留一份「本次 hello 下发的」，供连接方式列表判断可用线路
        this.helloEndpointsNow = helloEndpoints.slice();
        const activeSaved: SavedGateway | null = CredentialStore.get().load();
        if (activeSaved !== null) {
          // 落盘同样整份换掉，只额外保留 EasyTier 私网地址（10.x，它不由 hello 下发，
          // 而是 app 侧根据 easytier-config 帧派生后写进来的）。
          // 不清理的话，下次启动又会把一堆失效 URL 读回来，问题复发。
          const prev: string[] = activeSaved.endpoints !== undefined ? activeSaved.endpoints : [];
          const eps: string[] = helloEndpoints.slice();
          for (const old of prev) {
            const host: string = old.indexOf('://') >= 0 ? old.split('://')[1] : old;
            if (host.indexOf('10.') === 0 && eps.indexOf(old) < 0) {
              eps.push(old);
            }
          }
          let changed: boolean = false;
          if (prev.length !== eps.length) {
            changed = true;
          } else {
            for (let i = 0; i < eps.length; i++) {
              if (prev[i] !== eps[i]) {
                changed = true;
                break;
              }
            }
          }
          if (changed) {
            activeSaved.endpoints = eps;
            CredentialStore.get().update(activeSaved);
          }
        }
        Logger.info('hello endpoints: ' + helloEndpoints.join(','));
      }
      // 收到 hello 才证明「这条线路真的能用」：清零 EasyTier 的失败计数与冷却，
      // 下次切网可以重新优先它。只在 EasyTier 链路上算，避免别的线路成功也把它洗白。
      if (this.usingEasyTierRoute) {
        this.easyTierFailureCount = 0;
        this.easyTierBlockedUntil = 0;
      }
      // auto plugin catalog: 握手成功后自动拉取插件目录（对齐小程序连接后 refreshPlugins）
      setTimeout(() => {
        this.requestPlugins();
      }, 600);
      // 网关只有在 webrtc.enabled 时才会在 hello 里宣告 RTC 能力；未宣告就别开信令连接。
      const caps: Object[] = Array.isArray(frame.capabilities) ? frame.capabilities as Object[] : [];
      this.rtcAdvertised = caps.indexOf('webrtc-upgrade-v1') >= 0;
      // RTC transport-bind 需要网关实例 id：必须在 rtcStartHook 之前就绪
      if (frame.gatewayId !== undefined && frame.gatewayId.length > 0) {
        AppStorage.setOrCreate<string>('gatewayId', frame.gatewayId);
        this.helloGatewayIdOwn = frame.gatewayId;
      }
      // 通知 app 层可以尝试 WebRTC 协商（hello 之后才协商，不干扰握手本身）
      if (this.rtcStartHook !== null) {
        try {
          this.rtcStartHook();
        } catch (startErr) {
          Logger.warn('rtc start hook failed: ' + ((startErr as Error).message ?? ''));
        }
      }
    }
    if (frame.kind === 'easytier-config') {
      this.applyGatewayEasytierConfig(frame);
    }
    if (frame.kind === 'plugins-changed') {
      // dsh 端插件变化实时推送：目录自动刷新（手机侧改动同样会让 dsh 端收到 plugins-changed）
      AppStorage.setOrCreate<number>('pluginCatalogRevision', Date.now());
      this.requestPlugins();
    }
    if (frame.kind === 'plugin-settings-changed') {
      // dsh 端插件设置变化：打开中的详情实时跟随
      AppStorage.setOrCreate<number>('pluginSettingsRevision', Date.now());
    }
    this.settlePending(frame);
    if (frame.kind === 'session-created' || frame.kind === 'session-renamed' || frame.kind === 'session-archived') {
      this.send(GatewayRequests.sessions());
    }
    PluginStore.get().consume(frame);
    ScheduleStore.get().consume(frame);

    // 配对成功：保存服务端下发的长期 token（直连）或 accessToken（中继）。
    if (frame.kind === 'paired') {
      const token: string = frame.token !== undefined ? frame.token : '';
      if (token.length > 0 && this.currentProfile !== null) {
        this.currentProfile.token = token;
        this.currentProfile.pairCode = '';
      }
      this.persistProfile(token, '');
      AppStorage.setOrCreate<string>('pairingHint', '配对成功，凭据已保存');
    }
    if (frame.kind === 'relay-authorized') {
      AppStorage.setOrCreate<string>('publicAccessState', '已授权');
      AppStorage.setOrCreate<string>('transportKind', 'relay');
      const accessToken: string = frame.accessToken !== undefined ? frame.accessToken : '';
      if (accessToken.length > 0 && this.currentProfile !== null) {
        this.currentProfile.accessToken = accessToken;
        this.currentProfile.inviteToken = '';
      }
      this.persistProfile('', accessToken);
      AppStorage.setOrCreate<string>('pairingHint', '中继授权成功，凭据已保存');
    }
    if (frame.gatewayName !== undefined && frame.gatewayName.length > 0) {
      AppStorage.setOrCreate<string>('gatewayName', frame.gatewayName);
    }
    if (frame.gatewayId !== undefined && frame.gatewayId.length > 0) {
      // 网关实例 id：跨网络稳定，用作主机档案的稳定身份，避免换 IP 就多一条主机
      AppStorage.setOrCreate<string>('gatewayId', frame.gatewayId);
      this.helloGatewayIdOwn = frame.gatewayId;
    }
    AppStorage.setOrCreate<string>('lastFrameKind', frame.kind);
    // 临时诊断：每 5 秒打一次「收到的帧种类直方图 + 是否带 sessionId」，
    // 用于判断实时事件到底有没有从网关发到手机（问题定位后移除）。
    this.frameKindCounts.set(frame.kind, (this.frameKindCounts.get(frame.kind) ?? 0) + 1);
    this.frameKindTotals.set(frame.kind, (this.frameKindTotals.get(frame.kind) ?? 0) + 1);
    if (frame.sessionId !== undefined && frame.sessionId.length > 0) {
      this.framesWithSession += 1;
    }
    const nowMs: number = Date.now();
    if (this.diagLastAt === 0) {
      this.diagLastAt = nowMs;
    } else if (nowMs - this.diagLastAt > 5000) {
      let report: string = '';
      this.frameKindCounts.forEach((count: number, kind: string) => {
        report += kind + '=' + count.toString() + ' ';
      });
      Logger.info('frame diag 5s: ' + report + 'withSession=' + this.framesWithSession.toString()
        + ' lastKind=' + frame.kind + ' lastSession=' + (frame.sessionId !== undefined ? frame.sessionId : '-'));
      this.frameKindCounts.clear();
      this.framesWithSession = 0;
      this.diagLastAt = nowMs;
    }
    for (const listener of this.frameListeners) {
      try {
        listener(frame);
      } catch (err) {
        Logger.error('frame listener failed: ' + (err instanceof Error ? err.message : String(err)));
      }
    }
    this.notifyBackground(frame);
    this.maybeActivate();
  }

  private notifyBackground(frame: GatewayFrame): void {
    const lifecycle: string = AppStorage.get<string>('appLifecycle') ?? 'foreground';
    if (lifecycle !== 'background') return;
    let title: string = '';
    let body: string = '';
    if (frame.kind === 'approval-requested') {
      title = '需要批准';
      body = frame.toolName ?? '网关请求了工具批准';
    } else if (frame.kind === 'question-requested') {
      title = '需要回答';
      body = '会话有一个问题等待你的选择';
    } else if (frame.kind === 'event' && frame.event !== undefined && frame.event.type === 'turn/end') {
      title = '会话已完成';
      body = '网关中的任务已经结束';
    }
    if (title.length > 0) {
      const sessionId: string = frame.sessionId ?? '';
      AppStorage.setOrCreate('notifySessionId', sessionId);
      AppStorage.setOrCreate('notifyTitle', title);
      AppStorage.setOrCreate('notifyBody', body);
      AppStorage.setOrCreate('notifyRequestId', 7001);
      const ctx: common.UIAbilityContext | undefined = AppStorage.get<common.UIAbilityContext>('uiAbilityContext');
      if (ctx !== undefined) {
        NotificationService.publishSessionUpdate(ctx, title, body, sessionId, 7001).catch(() => { });
      }
    }
  }

  /** 中继 E2EE：AgentHello 验签 → relay-auth → 业务帧解密。 */
  private handleRelayPacket(packet: Uint8Array): void {
    const session = this.relaySession;
    if (session === null) {
      return;
    }
    if (!session.isReady()) {
      if (session.acceptAgentHello(packet)) {
        AppStorage.setOrCreate<string>('pairingHint', 'E2EE 已建立，正在认证设备…');
        this.sendRelayJson({ 'type': 'relay-auth', 'deviceId': this.deviceId(), 'deviceName': 'HarmonyOS 原生客户端' });
      } else {
        Logger.error('relay agent hello rejected');
        AppStorage.setOrCreate<string>('pairingHint', '中继身份校验失败（agentPubKey 不匹配）');
        this.disconnect();
      }
      return;
    }
    const text: string = session.open(packet);
    if (text.length === 0) {
      Logger.warn('relay packet rejected');
      return;
    }
    this.handleTextFrame(text);
  }

  private deviceId(): string {
    if (this.deviceIdCache.length > 0) {
      return this.deviceIdCache;
    }
    const stored: string = PreferencesStore.get().getString('deviceId', '');
    if (stored.length > 0) {
      this.deviceIdCache = stored;
      return stored;
    }
    const bytes: Uint8Array = randomBytes(16);
    let id: string = '';
    for (const b of bytes) {
      id += (b < 16 ? '0' : '') + b.toString(16);
    }
    PreferencesStore.get().putString('deviceId', id);
    this.deviceIdCache = id;
    return id;
  }

  private sendRelayJson(frame: Record<string, Object>): boolean {
    return this.send(JSON.stringify(frame));
  }

  private sendBinary(bytes: Uint8Array): boolean {
    if (this.ws === null || this.state !== ConnectionState.CONNECTED) {
      return false;
    }
    const buffer: ArrayBuffer = bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength) as ArrayBuffer;
    this.ws.send(buffer, (err: BusinessError) => {
      if (err) {
        Logger.error('send binary failed: ' + JSON.stringify(err));
      }
    });
    return true;
  }

  /** 把当前连接参数持久化，供下次免扫码重连。 */
  private persistProfile(token: string, accessToken: string): void {
    const profile = this.currentProfile;
    if (profile === null) {
      Logger.warn('PERSIST_SKIP_NULL_PROFILE');
      return;
    }
    // 注意：这里以前对「tailnet IP 入口（ws://100.x）」直接 return 不落盘，
    // 结果扫码配对换来的 token 根本没存下来 —— 杀掉 App 重启后拿旧 token 连接就是 401。
    // 现在照常落盘，只在记录里避免把临时 IP 当成主入口（wsUrl 复用已有记录）。
    const transientUrl: boolean = this.isTailnetAddress(profile.wsUrl) && profile.wsUrl.indexOf('.ts.net') < 0;
    Logger.info('PERSIST_ENTER ws=' + profile.wsUrl + ' cached=' + CredentialStore.get().list().length);
    const relayNodeId: string = profile.relayNodeId !== undefined ? profile.relayNodeId : '';
    const helloName: string = AppStorage.get<string>('gatewayName') ?? this.pairingGatewayName;
    // 同一台物理主机在不同网络下地址不同（局域网 IP / *.ts.net / 中继）：
    // 以前直接拿地址当 id，换一次网络就多一条「新主机」，切换列表重复、
    // 「最近使用」也永远落在最后一条地址档案上。这里按 中继 id → 网关名 → 地址 复用既有档案。
    const helloGatewayId: string = this.helloGatewayIdOwn.length > 0
      ? this.helloGatewayIdOwn : (AppStorage.get<string>('gatewayId') ?? '');
    const freshPairing: boolean = this.pendingPairHostId.length > 0;
    // 对齐 iOS 的 profile 匹配顺序：
    //   1) 网关实例 UUID（hello.gatewayId）命中 → 同一台主机，更新该档案；
    //   2) 中继 id 命中 → 同一台主机；
    //   3) 只有「非新配对」（自动重连）才允许按地址/历史端点复用；
    //   4) 新配对且以上都不命中 → 用本次的新 id 追加一条，绝不覆盖旧主机。
    let existing: SavedGateway | null = null;
    // ① 用户显式切换过主机：这条连接只准写回他选中的档案。
    //    同一台网关可能同时存在「局域网 IP」和「EasyTier/隧道地址」两条档案，
    //    hello.gatewayId 相同；按 gatewayId 匹配会命中另一条并把活动主机改过去，
    //    用户看到的就是「切到别的主机，又自动切回来了」。
    if (this.explicitHostId.length > 0) {
      existing = CredentialStore.get().findById(this.explicitHostId);
    }
    if (existing === null && this.explicitHostId.length === 0 && helloGatewayId.length > 0) {
      existing = CredentialStore.get().findByGatewayId(helloGatewayId);
    }
    if (existing === null && relayNodeId.length > 0) {
      existing = CredentialStore.get().findExisting(relayNodeId, '', '');
    }
    if (existing === null && !freshPairing) {
      const byAddress: SavedGateway | null = CredentialStore.get().findExisting('', '', profile.wsUrl);
      // 只在「记录自己没登记网关实例 id」或「id 与本次 hello 一致」时才复用，
      // 否则会把 B 机的 token 写进 A 机的记录（下次切回 A 必然 401）。
      const addressOwner: string = byAddress !== null && byAddress.gatewayId !== undefined ? byAddress.gatewayId : '';
      if (byAddress !== null && addressOwner.length > 0 && helloGatewayId.length > 0 &&
          addressOwner !== helloGatewayId) {
        Logger.warn('persist: ' + profile.wsUrl + ' belongs to gateway ' + addressOwner +
          ', not merging into record ' + byAddress.id + ' (this is ' + helloGatewayId + ')');
        // 端点归位：这条地址属于 hello 报出的那台网关，从误存的记录里摘掉，
        // 免得下次切到那台主机时又拿这条地址去拨（然后 401 / 连错机器）。
        const leftover: string[] = (byAddress.endpoints !== undefined ? byAddress.endpoints : [])
          .filter((one: string) => one !== profile.wsUrl);
        const pruned: SavedGateway = {
          id: byAddress.id,
          name: byAddress.name,
          wsUrl: byAddress.wsUrl === profile.wsUrl ? (leftover.length > 0 ? leftover[0] : byAddress.wsUrl) : byAddress.wsUrl,
          endpoints: leftover,
          pairCode: byAddress.pairCode,
          token: byAddress.token,
          relayNodeId: byAddress.relayNodeId,
          relayAgentPubKey: byAddress.relayAgentPubKey,
          inviteToken: byAddress.inviteToken,
          accessToken: byAddress.accessToken,
          pairedAt: byAddress.pairedAt,
          lastConnectedAt: byAddress.lastConnectedAt,
          alias: byAddress.alias,
          deviceKind: byAddress.deviceKind,
          gatewayId: byAddress.gatewayId,
          preferredEndpoint: byAddress.preferredEndpoint
        };
        // 必须用 update：save() 会把活动主机设成这条记录，
        // 用户刚切过去的主机会被「自己跳回来」（本次事故的直接原因）。
        CredentialStore.get().update(pruned);
        Logger.warn('persist: removed cross-host endpoint from record ' + byAddress.id +
          ', left=' + leftover.join(','));
      } else {
        existing = byAddress;
      }
    }
    const gatewayId: string = existing !== null
      ? existing.id
      : (freshPairing ? this.pendingPairHostId
        : (relayNodeId.length > 0 ? relayNodeId
          : (helloGatewayId.length > 0 ? helloGatewayId : profile.wsUrl)));
    // 端点取并集：换网络时既要记住新地址，也不能丢掉之前能用的地址
    const endpoints: string[] = existing !== null && existing.endpoints !== undefined
      ? existing.endpoints.slice() : [];
    const candidates: string[] = this.allEndpoints.length > 0 ? this.allEndpoints.slice() : [profile.wsUrl];
    for (const url of candidates) {
      if (url.length > 0 && endpoints.indexOf(url) < 0) {
        endpoints.push(url);
      }
    }
    if (endpoints.indexOf(profile.wsUrl) < 0) {
      endpoints.push(profile.wsUrl);
    }
    const gateway: SavedGateway = {
      id: gatewayId,
      name: helloName.length > 0 ? helloName : (existing !== null ? existing.name : ''),
      wsUrl: (transientUrl && existing !== null && !this.isTailnetAddress(existing.wsUrl)) ? existing.wsUrl : profile.wsUrl,
      endpoints: endpoints,
      pairCode: profile.pairCode,
      token: token.length > 0 ? token : (existing !== null ? existing.token : ''),
      relayNodeId: relayNodeId.length > 0 ? relayNodeId : (existing !== null ? existing.relayNodeId : ''),
      relayAgentPubKey: profile.relayAgentPubKey !== undefined ? profile.relayAgentPubKey : '',
      inviteToken: profile.inviteToken,
      accessToken: accessToken.length > 0 ? accessToken
        : (existing !== null ? existing.accessToken : profile.accessToken),
      pairedAt: existing !== null ? existing.pairedAt : Date.now(),
      lastConnectedAt: Date.now(),
      // 用户起的备注名和主机类型必须原样保留：以前每次重连都会新建档案把它们冲掉
      alias: existing !== null ? existing.alias : undefined,
      deviceKind: existing !== null ? existing.deviceKind : undefined,
      gatewayId: helloGatewayId.length > 0 ? helloGatewayId
        : (existing !== null ? existing.gatewayId : undefined),
      preferredEndpoint: (this.isTailnetAddress(profile.wsUrl) && profile.wsUrl.indexOf('.ts.net') < 0)
        ? (existing !== null ? existing.preferredEndpoint : undefined)
        : profile.wsUrl
    };
    // 只有「用户显式选的那台」才允许夺取活动主机；
    // 旧主机的迟到握手（切换后 A 的 hello 才回来）只更新内容、不改活动主机，
    // 否则用户刚切到 B 就被拽回 A —— 这正是「一切换就自己跳回来」的根因。
    if (this.explicitHostId.length === 0 || this.explicitHostId === gateway.id) {
      CredentialStore.get().save(gateway);
    } else {
      Logger.warn('persist: late handshake for ' + gateway.id + ' (explicit=' +
        this.explicitHostId + '), update without switching');
      CredentialStore.get().update(gateway);
    }
    // 关键：配对/认证可能轮换 token，内存里的 profile 必须同步更新，
    // 否则后续切蜂窝/切端点重连会拿旧 token → 网关 401。
    if (this.currentProfile !== null) {
      this.currentProfile.token = gateway.token;
      this.currentProfile.accessToken = gateway.accessToken;
      this.currentProfile.pairCode = gateway.pairCode;
      this.currentProfile.relayNodeId = gateway.relayNodeId;
      this.currentProfile.relayAgentPubKey = gateway.relayAgentPubKey;
    }
    this.pendingPairHostId = '';
    this.explicitHostId = '';
    Logger.info('PERSIST_SAVED id=' + gateway.id + ' gw=' + (gateway.gatewayId ?? '') +
      ' total=' + CredentialStore.get().list().length);
  }

  /** 使用已保存凭据自动重连（免扫码）。返回是否发起了连接。 */
  autoConnect(): boolean {
    // 先去重：同名的重复记录会让「切换主机」看起来有两台同一台机器，
    // 也会让活动主机在两条之间来回跳。
    this.dedupeHosts();
    const saved: SavedGateway | null = CredentialStore.get().load();
    if (saved === null) {
      return false;
    }
    this.ensureNetworkMonitor();
    // 清理历史遗留的无效入口（ws://100.x:3081），避免蜂窝切换后污染当前连接。
    // 只删除「所有候选都已失效」的记录：旧逻辑只要命中一个 100.x 候选就整条删除，
    // 会把还带着局域网 / *.ts.net / 公网地址的主机误删（表现为「连接记录自己消失」）。
    for (const one of CredentialStore.get().list()) {
      let valid: number = this.isTransientTailnetUrl(one.wsUrl) ? 0 : 1;
      const endpoints: string[] | undefined = one.endpoints;
      if (endpoints !== undefined) {
        for (const url of endpoints) {
          if (!this.isTransientTailnetUrl(url)) {
            valid += 1;
          }
        }
      }
      if (valid === 0) {
        // 只告警、不删除：端点归位/网络变化都可能让一条记录暂时「全是临时地址」，
        // 自动删除会直接把用户的主机从列表里抹掉（本次「另一台主机被删除」的根因）。
        // 真要删由用户在「切换主机 → 编辑」里自己删。
        Logger.warn('saved gateway has only transient endpoints, keep it: ' + one.wsUrl);
      }
    }
    const savedAfterClean: SavedGateway | null = CredentialStore.get().load();
    if (savedAfterClean === null) {
      return false;
    }
    // 免扫码重连能不能成功，取决于这条记录里还有没有可用的 token；
    // 打印长度便于下次直接从日志判断凭据是不是空的/被轮换过。
    Logger.info('auto connect credential: tokenLen=' + savedAfterClean.token.length
      + ' pairCodeLen=' + savedAfterClean.pairCode.length
      + ' accessTokenLen=' + savedAfterClean.accessToken.length);
    let candidates: string[] = (savedAfterClean.endpoints !== undefined && savedAfterClean.endpoints.length > 0
      ? savedAfterClean.endpoints.slice() : [savedAfterClean.wsUrl])
      .filter((url: string) => !this.isTransientTailnetUrl(url));
    const tailscaleOn: boolean = AppStorage.get<boolean>('tailscaleTunnelEnabled') ?? false;
    const preferredRoute: string = AppStorage.get<string>('preferredRoute') ?? '';
    // 两条内嵌隧道同时开着时的优先级：EasyTier > Tailscale。
    // EasyTier 直接覆盖网关的私有地址（多数场景与网关同局域网，链路最短），
    // Tailscale 的 ts.net 入口作次选；用户上一次显式选的排在最前面。
    const easyTierUrl: string = this.easyTierCandidateProvider(savedAfterClean.wsUrl);
    const tailnetUrl: string = tailscaleOn ? this.tailnetUrlFromApp() : '';
    const tunnelOrder: string[] = [];
    if (preferredRoute === 'lan') {
      // 用户明确选了局域网：不把隧道入口提前，保持局域网优先（隧道仅作兜底候选）。
    } else if (preferredRoute === 'tailscale') {
      if (tailnetUrl.length > 0) {
        tunnelOrder.push(tailnetUrl);
      }
      if (easyTierUrl.length > 0) {
        tunnelOrder.push(easyTierUrl);
      }
    } else if (preferredRoute === 'public' || preferredRoute === 'cloudflare'
      || preferredRoute === 'easytier') {
      // 用户明确选了公网 / Cloudflare / EasyTier：不要把 Tailscale/EasyTier 入口提前，
      // 否则 WiFi 下冷启动/重启后又先连 Tailscale，看起来就是「选公网却连到 Tailscale」。
    } else {
      if (easyTierUrl.length > 0) {
        tunnelOrder.push(easyTierUrl);
      }
      if (tailnetUrl.length > 0) {
        tunnelOrder.push(tailnetUrl);
      }
    }
    for (let i = tunnelOrder.length - 1; i >= 0; i--) {
      const one: string = tunnelOrder[i];
      if (candidates.indexOf(one) < 0) {
        candidates = [one].concat(candidates);
      }
    }
    if (tunnelOrder.length > 0) {
      Logger.info('auto connect tunnel order=' + tunnelOrder.join(',') + ' preferred=' + preferredRoute);
    }
    // 上次成功连接的端点优先（对齐 iOS preferredEndpoint）：冷启动命中率更高。
    const preferred: string = (savedAfterClean.preferredEndpoint ?? '').trim();
    if (preferred.length > 0 && candidates.indexOf(preferred) >= 0) {
      const usable: boolean = this.networkBearer !== 'cellular' || !this.isLocalEndpoint(preferred);
      if (usable && candidates[0] !== preferred) {
        candidates = [preferred].concat(candidates.filter((one: string) => one !== preferred));
        Logger.info('prioritize preferred endpoint ' + preferred);
      }
    }
    this.allEndpoints = candidates;
    // 按当前网络类型决定先连局域网还是公网
    let ordered: string[] = this.orderEndpoints(candidates);
    // 用户上次明确选了 EasyTier：隧道入口直接优先，别先连局域网再切一次
    if (preferredRoute === 'easytier' && easyTierUrl.length > 0) {
      ordered = [easyTierUrl].concat(ordered.filter((one: string) => one !== easyTierUrl));
    } else if (preferredRoute === 'tailscale' && tailnetUrl.length > 0) {
      ordered = [tailnetUrl].concat(ordered.filter((one: string) => one !== tailnetUrl));
    } else if (preferredRoute === 'lan') {
      // 明确选局域网：本地端点排最前（蜂窝下没有局域网端点时沿用原顺序）
      const locals: string[] = ordered.filter((one: string) => this.isLocalEndpoint(one));
      if (locals.length > 0) {
        ordered = locals.concat(ordered.filter((one: string) => !this.isLocalEndpoint(one)));
      }
    } else if (preferredRoute === 'public' || preferredRoute === 'cloudflare') {
      // 明确选公网/Cloudflare：把公网入口排最前，不能再用 WiFi 下的「局域网优先」。
      const pinned: string[] = ordered.filter((one: string) => {
        try {
          if (preferredRoute === 'cloudflare' && this.isCloudflareEndpoint(one)) {
            return true;
          }
          if (preferredRoute === 'public') {
            return !this.isTailnetAddress(one) && !this.isLocalEndpoint(one)
              && !this.endpointTunnelDetector(one) && !this.isCloudflareEndpoint(one);
          }
        } catch (pinErr) {
        }
        return false;
      });
      if (pinned.length > 0) {
        ordered = pinned.concat(ordered.filter((one: string) => pinned.indexOf(one) < 0));
        Logger.info('auto connect pinned ' + preferredRoute + ' first=' + pinned[0]);
      }
    }
    const target: string = ordered.length > 0 ? ordered[0] : saved.wsUrl;
    Logger.info('auto connect endpoints=' + ordered.join(',') + ' bearer=' + this.networkBearer);
    // 保留候选地址用于失败切换（首个地址正在连接，pairIndex 从 1 开始）
    this.pairCandidates = ordered.slice();
    this.pairIndex = 1;
    const profile: GatewayProfile = {
      wsUrl: target,
      pairCode: saved.pairCode,
      leaseToken: '',
      inviteToken: saved.accessToken.length > 0 ? '' : saved.inviteToken,
      accessToken: saved.accessToken,
      token: saved.token,
      relayNodeId: saved.relayNodeId,
      relayAgentPubKey: saved.relayAgentPubKey
    };
    Logger.info('auto connect saved gateway ' + target);
    this.connect(profile, true);
    return true;
  }

  /** 忘记网关：断开并清除本地凭据。 */
  forgetSaved(): void {
    CredentialStore.get().clear();
    AppStorage.setOrCreate<string>('gatewayName', '');
    this.disconnect();
  }

  savedGatewayName(): string {
    const saved: SavedGateway | null = CredentialStore.get().load();
    return saved !== null ? saved.name : '';
  }

  /** hello 帧：发布网关标识信息，供设置页展示。 */
  private publishHello(frame: GatewayFrame): void {
    if (frame.kind !== 'hello') {
      return;
    }
    // 默认配置由 maybeActivate 在完成 paired/hello 握手后统一拉取。
    // 网关插件版本（frame.gatewayVersion）才是「已连接网关版本」的正确来源，
    // dshVersion 是主机 DSH 内核版本，老网关可能缺字段。
    const pluginVersion: string = frame.gatewayVersion !== undefined ? frame.gatewayVersion : '';
    const dshVersion: string = frame.dshVersion !== undefined ? frame.dshVersion : '';
    const version: string = pluginVersion.length > 0 ? pluginVersion : dshVersion;
    const protocol: number = frame.protocol !== undefined ? frame.protocol : 0;
    const pkg: string = frame.gatewayPackage !== undefined ? frame.gatewayPackage : '';
    AppStorage.setOrCreate<string>('gatewayVersion', version);
    AppStorage.setOrCreate<string>('gatewayPluginVersion', pluginVersion);
    AppStorage.setOrCreate<string>('gatewayDshVersion', dshVersion);
    if (pkg.length > 0) {
      AppStorage.setOrCreate<string>('gatewayPackage', pkg);
    }
    const cfUrl: string = frame.cloudflarePublicUrl !== undefined ? frame.cloudflarePublicUrl : '';
    AppStorage.setOrCreate<string>('cloudflarePublicUrl', cfUrl);
    AppStorage.setOrCreate<number>('gatewayProtocol', protocol);
  }

  private matchesPendingResponse(req: PendingRequest, frame: GatewayFrame): boolean {
    if (frame.kind === 'error') {
      if (frame.requestId !== undefined && frame.requestId.length > 0) return frame.requestId === req.id;
      if (frame.requestType !== req.requestType) return false;
      if (req.rpcId.length > 0) return frame.rpcId === req.rpcId;
      if (req.transferId.length > 0) return frame.transferId === req.transferId;
      if (req.correlationId !== undefined) return frame.itemId === req.correlationId;
      return frame.sessionId === undefined || req.sessionId === '' || frame.sessionId === req.sessionId;
    }
    if (frame.kind !== req.matchType) return false;
    if (frame.sessionId !== undefined && req.sessionId.length > 0 && frame.sessionId !== req.sessionId) return false;
    if (req.rpcId.length > 0) return frame.rpcId === req.rpcId;
    if (req.transferId.length > 0) {
      return frame.transferId === req.transferId && (req.offset < 0 || frame.offset === req.offset);
    }
    if (req.itemId !== undefined && req.itemId.length > 0) return frame.itemId === req.itemId;
    if (req.command !== undefined && req.command.length > 0) return typeof frame.command === 'string' && frame.command === req.command;
    if (req.hasRequestId) return frame.requestId === req.id;
    if (req.correlationId !== undefined && req.correlationId.length > 0) return frame.requestId === req.correlationId;
    return true;
  }

  private settlePending(frame: GatewayFrame): void {
    const matched: string[] = [];
    this.pending.forEach((req: PendingRequest, key: string) => {
      if (this.matchesPendingResponse(req, frame)) matched.push(key);
    });
    if (matched.length !== 1) return;
    const key: string = matched[0];
    const req: PendingRequest | undefined = this.pending.get(key);
    if (req === undefined) return;
    clearTimeout(req.timer);
    this.pending.delete(key);
    if (frame.kind === 'error') req.reject(new Error(frame.message ?? '网关请求失败'));
    else req.resolve(frame);
  }

  private publish(state: ConnectionState): void {
    if (state === ConnectionState.CONNECTING && this.state !== ConnectionState.CONNECTING) {
      this.connectingSince = Date.now();
    } else if (state === ConnectionState.CONNECTED) {
      this.connectingSince = 0;
      this.lastActivatedAt = Date.now();
    } else if (state === ConnectionState.DISCONNECTED) {
      this.connectingSince = 0;
    }
    this.state = state;
    AppStorage.setOrCreate<string>(KEY_CONNECTION, state as string);
  }
}
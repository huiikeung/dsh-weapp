import { Logger } from 'nativecore';
import { GatewayClient } from 'nativecore';
import { RtcTransport } from './RtcTransport';
import { EasyTierTunnelStore } from './EasyTierTunnelStore';
import { TailscaleTunnelStore } from './TailscaleTunnelStore';

/**
 * WebRTC 传输桥：把 RtcTransport 接到 GatewayClient。
 *
 * 关键约束（实测网关行为）：RTC 必须走**独立 WS 连接**。
 * 网关的 rtc.attach 会接管这条连接的 message 事件，只接受 transport-* 帧；
 * 如果把 intent 放在业务连接上，业务帧（hello/sessions/connectors）会被判成
 * transport/bootstrap-only 并直接 close 4003。因此：
 *  - 业务 WS：channel=mobile，始终保持现状（作为降级通路）；
 *  - RTC WS：channel=control + X-DSH-Transport-Intent=negotiate-v1，独立建连；
 *  - 选中 webrtc 后：网关在该连接上激活业务适配器，业务帧走 DataChannel；
 *    主业务 WS 静默关闭，状态保持 connected；RTC 断线自动回退重连业务 WS。
 */
export class RtcBridge {
  private static instance: RtcBridge | null = null;
  private transport: RtcTransport | null = null;
  private started: boolean = false;
  /** 一次协商从 start 到 onSettled 之间为 true：期间绝不能再 start 第二个 transport */
  private negotiating: boolean = false;
  /** 最近一次协商发起/失败时间（失败后冷却，避免 churn） */
  private lastAttemptAt: number = 0;
  private failedAt: number = 0;
  /** 当前网络类型：切网（Wi-Fi↔蜂窝）后允许重新协商 RTC */
  private lastBearer: string = '';
  /** 本网络下已尝试次数（每网络最多 3 次，避免蜂窝打洞失败时无限重试） */
  private attempts: number = 0;
  private monitorTimer: number = -1;

  static get(): RtcBridge {
    if (RtcBridge.instance === null) {
      RtcBridge.instance = new RtcBridge();
    }
    return RtcBridge.instance;
  }

  install(): void {
    const client: GatewayClient = GatewayClient.get();
    client.setRtcTextSender((text: string): boolean => {
      const transport: RtcTransport | null = this.transport;
      if (transport === null) {
        return false;
      }
      return transport.sendText(text);
    });
    client.setRtcStartHook((): void => this.maybeStart());
    this.startNetworkWatch();
    Logger.info('rtc: bridge installed (independent signal socket)');
  }

  /** 监听切网：RTC 在网期间换了网络（Wi-Fi→蜂窝）会 ICE 失败，先主动回退 WS，再在新网络重协商。 */
  private startNetworkWatch(): void {
    if (this.monitorTimer >= 0) {
      return;
    }
    this.monitorTimer = setInterval(() => {
      const bearer: string = AppStorage.get<string>('networkBearer') ?? '';
      // 开关关闭后即使网络类型没变，也要把已有的 WiFi RTC 降级。
      const wifiOptIn: boolean = AppStorage.get<boolean>('webRtcOnWifi') ?? false;
      if (bearer !== 'cellular' && bearer.length > 0 && !wifiOptIn
        && GatewayClient.get().isRtcActive()) {
        this.applyWifiOptOut();
        return;
      }
      if (bearer.length === 0 || bearer === this.lastBearer) {
        return;
      }
      const previous: string = this.lastBearer;
      this.lastBearer = bearer;
      this.failedAt = 0;
      this.started = false;
      this.attempts = 0;
      if (previous.length > 0) {
        Logger.info('rtc: network changed ' + previous + ' -> ' + bearer + ', renegotiate');
      }
      const client: GatewayClient = GatewayClient.get();
      if (client.isRtcActive()) {
        // 旧 ICE 已随网络切换失效：立刻回退 WS，随后 hello 会触发新网络下的重新协商。
        client.dropRtcTransport('network-changed');
      }
      // 旧协商若还没结束，先销毁，避免它晚到的 onSettled(true) 把新 transport 顶掉。
      if (this.transport !== null) {
        this.transport.dispose();
        this.transport = null;
      }
      this.negotiating = false;
      if (bearer === 'cellular') {
        // 切到蜂窝后自动重新协商 WebRTC（离开 EasyTier/公网过渡时一起做）；
        // hello 钩子也会触发，这里再补两次，覆盖「切网后握手晚到」的情况。
        setTimeout(() => {
          try {
            this.maybeStart();
          } catch (rtcErr) {
            Logger.warn('rtc: cellular auto start failed ' + JSON.stringify(rtcErr));
          }
        }, 2500);
        setTimeout(() => {
          try {
            this.maybeStart();
          } catch (rtcErr2) {
            Logger.warn('rtc: cellular auto retry failed ' + JSON.stringify(rtcErr2));
          }
        }, 8000);
      }
    }, 2000);
  }

  /** hello 之后调用：决定是否发起 RTC 协商。 */
  maybeStart(): void {
    const client: GatewayClient = GatewayClient.get();
    if (client.isRtcActive()) {
      // WiFi 下用户关掉了「Wi-Fi 下也尝试 WebRTC」：已经接管的 RTC 必须降级回 WS，
      // 不能因为「已激活」就直接 return，否则开关关了仍然一直显示 WebRTC。
      const activeBearer: string = AppStorage.get<string>('networkBearer') ?? '';
      const optIn: boolean = AppStorage.get<boolean>('webRtcOnWifi') ?? false;
      if (activeBearer !== 'cellular' && !optIn) {
        this.applyWifiOptOut();
      }
      return;
    }
    // 协商未结束前（DC 建连/绑定/选路最长可达 12s）不要再起第二个：
    // 旧代码只按 5s 防抖，5s 后会把正在绑定的 transport 销毁重建，
    // 表现就是 bound 到一个通道就断、反复协商却始终不 adopt。
    if (this.negotiating) {
      return;
    }
    const bearer: string = AppStorage.get<string>('networkBearer') ?? '';
    if (bearer !== this.lastBearer) {
      this.lastBearer = bearer;
      this.failedAt = 0;
      this.started = false;
      this.attempts = 0;
    }
    if (this.started && Date.now() - this.lastAttemptAt < 5000) {
      return;
    }
    if (this.failedAt > 0 && Date.now() - this.failedAt < 8000) {
      return;
    }
    if (this.attempts >= 3) {
      return;
    }
    const enabled: boolean = AppStorage.get<boolean>('webRtcTransportEnabled') ?? true;
    if (!enabled) {
      AppStorage.setOrCreate<string>('webRtcState', 'disabled');
      return;
    }
    // 智能默认：只在「蜂窝 / 非局域网链路」尝试 RTC。Wi-Fi 局域网用 WS 更省电，
    // 速度也几乎一样；想在 Wi-Fi 下也试可在设置里打开「Wi-Fi 下也尝试 WebRTC」。
    const route: string = AppStorage.get<string>('connectionRoute') ?? '';
    // Wi-Fi 下是否尝试 WebRTC 完全由设置「Wi-Fi 下也尝试 WebRTC」控制：
    // 开关关闭时任何 Wi-Fi（局域网/外部/尚未判定）都不协商，避免用户没开却被自动升级到 RTC；
    // 蜂窝不受这个开关影响（蜂窝始终自动尝试）。
    const wifiOptIn: boolean = AppStorage.get<boolean>('webRtcOnWifi') ?? false;
    if (bearer !== 'cellular' && !wifiOptIn) {
      AppStorage.setOrCreate<string>('webRtcState', 'idle');
      Logger.info('rtc: skip on wifi (webRtcOnWifi=false), route=' + route + ' bearer=' + bearer);
      return;
    }
    const probe: string = AppStorage.get<string>('webRtcProbe') ?? '';
    const bearerNow: string = AppStorage.get<string>('networkBearer') ?? '';
    // 蜂窝下不依赖启动时探测（探测可能早于网关启用 RTC）：直接尝试一次，
    // 网关不支持时会快速回 gateway-rtc-not-enabled 并自动回退 WS。
    if (probe !== 'ok' && bearerNow !== 'cellular') {
      AppStorage.setOrCreate<string>('webRtcState', 'unavailable');
      Logger.warn('rtc: skip negotiate, probe=' + probe);
      return;
    }
    // 业务 hello 不宣告 RTC 能力（只有 rtc.attach 的 hello 才带），因此不能靠它判断；
    // 直接尝试独立连接：若网关未启用 RTC，会把它当普通 control 业务连接并回 hello，
    // RtcTransport 收到 hello 会立即失败（不白等 8s 超时）。
    const plan = client.rtcConnectPlan();
    if (plan !== null) {
      // hello 已到：把网关实例 id 填进 plan（transport-bind 校验用）
      plan.gatewayId = client.currentGatewayIdForRtc();
    }
    if (plan === null) {
      AppStorage.setOrCreate<string>('webRtcState', 'unavailable');
      Logger.warn('rtc: skip negotiate, no connect plan (token missing?)');
      return;
    }
    this.started = true;
    this.negotiating = true;
    this.lastAttemptAt = Date.now();
    this.attempts += 1;
    AppStorage.setOrCreate<string>('webRtcState', 'negotiating');
    // 上一轮协商可能还挂着（5s 防抖后重试/网络抖动）：先销毁，避免两个 transport 同时
    // 走到 onSettled(true)，后一个 adopt 时 rtcTextSender 指向的却是另一个未激活的 transport，
    // 表现就是 adopt 后第一帧立刻 send-failed、回退 WS。
    if (this.transport !== null) {
      Logger.warn('rtc: dispose previous transport before new negotiate');
      this.transport.dispose();
      this.transport = null;
    }
    const transport: RtcTransport = new RtcTransport(plan, {
      onSettled: (ok: boolean, reason: string): void => {
        // 只认当前 transport：旧协商晚到的成功/失败不能影响新一代。
        if (this.transport !== transport) {
          Logger.warn('rtc: ignore stale settle ok=' + String(ok) + ' reason=' + reason);
          return;
        }
        this.negotiating = false;
        AppStorage.setOrCreate<string>('webRtcReason', reason);
        Logger.info('rtc settled ok=' + String(ok) + ' reason=' + reason);
        if (ok) {
          // 网关已把业务承载切到 DataChannel：主 WS 静默关闭，状态保持 connected。
          client.adoptRtcTransport();
          this.releaseTunnelsOnCellular();
          return;
        }
        // 失败/DC 断开：如果之前已接管，恢复普通 WS；否则只是本次协商失败，业务 WS 不受影响。
        this.started = false;
        this.failedAt = Date.now();
        // 启动帧竞态（网关把首个业务帧当成启动帧）属于可自愈问题：短延迟重试一次，
        // 不要像真实网络失败那样等 8 秒冷却。
        if (reason.indexOf('start-required') >= 0) {
          this.failedAt = 0;
          setTimeout(() => {
            this.maybeStart();
          }, 1500);
        }
        if (client.isRtcActive()) {
          client.dropRtcTransport(reason);
        }
        this.transport = null;
        AppStorage.setOrCreate<string>('webRtcState', 'websocket');
      },
      onMessage: (text: string): void => {
        client.notifyRtcFrame();
        client.handleTextFrame(text);
      }
    });
    this.transport = transport;
    transport.start();
  }

  /** 用户在设置里开启 WebRTC：立即尝试一次协商（当前已连接时无需等重连）。 */
  retryOnEnable(): void {
    this.started = false;
    this.maybeStart();
  }

  /**
   * 蜂窝下 RTC 已接管业务流量：隧道只剩「信令牵线」作用，可以停掉省电；
   * RTC 掉线回退 WS 时 GatewayClient 会按需重新拉起 EasyTier/Tailscale。
   */
  private releaseTunnelsOnCellular(): void {
    if ((AppStorage.get<string>('networkBearer') ?? '') !== 'cellular') {
      return;
    }
    setTimeout(() => {
      if (!GatewayClient.get().isRtcActive()) {
        return;
      }
      try {
        EasyTierTunnelStore.get().stop();
        Logger.info('rtc: released easytier tunnel (cellular, rtc active)');
      } catch (etErr) {
        Logger.warn('rtc: stop easytier failed: ' + String(etErr));
      }
      try {
        TailscaleTunnelStore.get().stop();
        Logger.info('rtc: released tailscale tunnel (cellular, rtc active)');
      } catch (tsErr) {
        Logger.warn('rtc: stop tailscale failed: ' + String(tsErr));
      }
    }, 4000);
  }

  /** 关闭「Wi-Fi 下也尝试 WebRTC」：立即把已接管的 RTC 降级回 WebSocket（蜂窝不受影响）。 */
  applyWifiOptOut(): void {
    const bearer: string = AppStorage.get<string>('networkBearer') ?? '';
    if (bearer === 'cellular') {
      return;
    }
    const client: GatewayClient = GatewayClient.get();
    if (client.isRtcActive()) {
      Logger.info('rtc: wifi opt-out, drop active transport');
      client.dropRtcTransport('wifi-opt-out');
    }
    if (this.transport !== null) {
      try {
        this.transport.dispose();
      } catch (disposeErr) {
      }
      this.transport = null;
    }
    this.started = false;
    this.negotiating = false;
    if (!client.isRtcActive()) {
      AppStorage.setOrCreate<string>('webRtcState', 'websocket');
    }
  }

  /** 连接断开/切主机时重置，下次连接可重新协商。 */
  reset(): void {
    const transport: RtcTransport | null = this.transport;
    if (transport !== null) {
      transport.dispose();
    }
    this.transport = null;
    this.started = false;
    this.negotiating = false;
    AppStorage.setOrCreate<string>('webRtcState', 'disabled');
  }

  isActive(): boolean {
    const transport: RtcTransport | null = this.transport;
    return transport !== null && transport.isActive();
  }
}

import { AbilityConstant, Configuration, UIAbility, Want } from '@kit.AbilityKit';
import { display, window, uiMaterial } from '@kit.ArkUI';
import { BusinessError } from '@kit.BasicServicesKit';
import { TailscaleTunnelStore } from '../services/TailscaleTunnelStore';
import { EasyTierTunnelStore } from '../services/EasyTierTunnelStore';
import { WebRtcProbe } from '../services/WebRtcProbe';
import { RtcBridge } from '../services/RtcBridge';
import { TsnetBridge } from '../services/TsnetBridge';
import { BackgroundKeepAlive } from '../services/BackgroundKeepAlive';
import { AlarmSelfTest } from '../services/AlarmSelfTest';
import { ConnectorSelfTest } from '../services/ConnectorSelfTest';
import { PushService, GatewaySendBridge } from '../services/PushService';
import { StatusBarStyle } from '../services/StatusBarStyle';
import { PrivacyConsent } from '../services/PrivacyConsent';
import { handleShareWant, isShareWant } from '../services/IncomingShare';
import {
  AppState, AttachmentImageCache, DeviceConnectors, MergedConnectorAdapter, locationConnector, calendarConnector, remindersConnector, photosConnector, alarmsConnector,
  musicConnector, healthConnector, mapsConnector, mapMarkersConnector,
  BOT_BG_DEFAULT, BotStore, CredentialStore, GatewayClient, Logger, NotificationService, PreferencesStore, SessionStore, ThemeManager, ThemeMode,
  parsePairingPayload, sodiumSelfTest, EasyTierPairingInfo, setAvatarShown
} from 'nativecore';
export default class EntryAbility extends UIAbility {
  /** 调试/深度链接传入的配对载荷：同意协议后才发起连接 */
  private pendingPairPayload: string = '';
  /** 挂起的 dshmobile://session 深链（冷启动凭据未就绪时等重试） */
  private pendingSessionDeepLink: string = '';
  /** 网络/隧道初始化只执行一次 */
  private networkingStarted: boolean = false;

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    // TEMP-DEBUG: 沉浸光感诊断（应用材质模式 + 设备材质等级），验证后删除
    try {
      const info: uiMaterial.MaterialInfo = uiMaterial.getMaterialInfo();
      Logger.info('immersive-debug state=' + info.state + ' type=' + info.type
        + ' globalLevel=' + uiMaterial.getGlobalMaterialLevel());
    } catch (error) {
      Logger.info('immersive-debug getMaterialInfo failed: ' + JSON.stringify(error));
    }
    AppState.init();
    // 会话目录缓存体积大，放到首帧之后再读，避免阻塞启动
    setTimeout(() => {
      SessionStore.restoreCatalogCache();
    }, 80);
    // 图片附件缓存目录：必须在这里注入 filesDir，否则 AttachmentImageCache.isReady() 永远是 false，
    // 所有缩略图都会以「图片附件信息不完整」失败 —— 表现就是「图片加载失败，点击重试」。
    // （小程序用 wx.env.USER_DATA_PATH 直接算路径，所以它一直正常。）
    AttachmentImageCache.configure(this.context.filesDir);
    Logger.info('UIBOOT onCreate imageCache=' + this.context.filesDir);
    AppStorage.setOrCreate<string>('appLifecycle', 'foreground');
    // 后台保持连接（默认开）：设置页可关，关掉后后台挂起 socket 省电、回前台自动重连。
    try {
      AppStorage.setOrCreate<boolean>('backgroundRealtime', PreferencesStore.get().getBoolean('backgroundRealtime', true));
    } catch (prefErr) {
      AppStorage.setOrCreate<boolean>('backgroundRealtime', true);
    }
    AppStorage.setOrCreate<Context>('uiAbilityContext', this.context);
    // 系统通知需要在后台无页面上下文时也能发：把 UIAbilityContext 交给通知服务
    NotificationService.attachContext(this.context);
    const deepSession: string = want.parameters !== undefined && want.parameters['sessionId'] !== undefined
      ? String(want.parameters['sessionId']) : '';
    if (deepSession.length > 0) {
      AppStorage.setOrCreate<string>('pendingSessionId', deepSession);
    }
    // 系统分享面板拉起（Share Kit 目标应用）：解析分享内容，落地附件后交给会话页发送
    if (isShareWant(want)) {
      handleShareWant(want, this.context);
    }
    if (want.parameters !== undefined && String(want.parameters['flukitAlarmTest'] ?? '') === '1') {
      Logger.info('ALARMTEST triggered via launch param');
      void AlarmSelfTest.run(this.context);
    }
    if (want.parameters !== undefined && String(want.parameters['flukitConnectorTest'] ?? '') === '1') {
      Logger.info('CONNTEST triggered via launch param');
      void ConnectorSelfTest.run();
    }
    const pageRoute: string = want.parameters !== undefined && want.parameters['pageRoute'] !== undefined
      ? String(want.parameters['pageRoute']) : '';
    if (want.parameters !== undefined && String(want.parameters['loginNow'] ?? '') === '1') {
      AppStorage.setOrCreate<boolean>('pendingTailscaleLogin', true);
    }
    if (pageRoute.length > 0) {
      AppStorage.setOrCreate<string>('pendingPageRoute', pageRoute);
    }
    if (want.parameters !== undefined && String(want.parameters['genuiDebugCard'] ?? '') === '1') {
      AppStorage.setOrCreate<boolean>('genuiDebugCard', true);
    }
    // 深链：dshmobile://session?...（冷启动）
    this.routeSessionDeepLink(want);
    // 调试/深度链接：aa start --ps pairPayload <base64> 可直接传入配对载荷
    const paramPayload: string = want.parameters !== undefined && want.parameters['pairPayload'] !== undefined
      ? String(want.parameters['pairPayload']) : '';
    if (paramPayload.length > 0) {
      // 不在这里直接连接：必须等用户同意《用户协议》《隐私政策》后才允许联网（见 startNetworking）
      Logger.info('pairing payload from launch param, length=' + paramPayload.length);
      this.pendingPairPayload = paramPayload;
    }
    SessionStore.get().attach(GatewayClient.get());
    BotStore.get().attach(GatewayClient.get());
    // 启动自检：X25519 + XSalsa20-Poly1305 与 tweetnacl 向量比对（失败会打日志）。
    // 注意：纯 JS 的 curve25519 自检很吃 CPU，放在 onCreate 里同步跑会把主线程堵住、
    // 启动窗口内点哪都没反应（甚至触发系统的 AppFreeze 判定）。这里挪到首帧之后再跑。
    // 默认不跑：纯 JS 的 curve25519 自检实测单次要 ~280ms，且偶发长时间不返回，
    // 会把主线程（UI 线程）堵住 —— 表现就是「打开 App/对话页后点哪都没反应」。
    // 需要验证算法时手动触发：hdc shell aa start -a EntryAbility -b com.flukit.app --ps selfTest 1
    const selfTestWanted: boolean = want.parameters !== undefined && String(want.parameters['selfTest'] ?? '') === '1';
    if (selfTestWanted) {
      setTimeout(() => {
        const selfTestAt: number = Date.now();
        try {
          sodiumSelfTest();
          Logger.info('sodium self-test ok in ' + (Date.now() - selfTestAt) + 'ms');
        } catch (err) {
          Logger.error('sodium self-test threw: ' + JSON.stringify(err));
        }
      }, 1200);
    }
    Logger.info('EntryAbility onCreate');
    // Push Kit：拿 pushToken 并上报网关（未在 AGC 关联推送时静默降级，不影响其他功能）
    GatewaySendBridge.setGateway((text: string): boolean => GatewayClient.get().send(text));
    void PushService.init();
    DeviceConnectors.bind();
    // 位置、地图与地点标记共用 location 模块（网关 MODULES 无独立 maps 模块，maps.* 归 location）
    DeviceConnectors.registerAdapter(new MergedConnectorAdapter('location', [locationConnector, mapsConnector, mapMarkersConnector]));
    DeviceConnectors.registerAdapter(calendarConnector);
    DeviceConnectors.registerAdapter(remindersConnector);
    DeviceConnectors.registerAdapter(photosConnector);
    DeviceConnectors.registerAdapter(alarmsConnector);
    DeviceConnectors.registerAdapter(musicConnector);
    DeviceConnectors.registerAdapter(healthConnector);
    PreferencesStore.get().init(this.context).then(() => {
      // 偏好就绪：重新读一次连接器开关（冷启动时 onConnected 可能早于这里）
      DeviceConnectors.reloadEnabled();
      // 会话内容字号（小/标准/大/特大）→ AppStorage，供对话页与设置预览统一读取
      AppStorage.setOrCreate<string>('contentFontSize', PreferencesStore.get().getString('contentFontSize', '标准'));
      // Bot 模式：上次停留在 Bot 模式时冷启动自动进入（Bot 页返回会写回 0）
      AppStorage.setOrCreate<string>('botMode', PreferencesStore.get().getString('botMode', '0'));
      // 新会话权限：启动即同步到 AppStorage，对话页输入框直接显示
      AppStorage.setOrCreate<string>('defaultPermission',
        PreferencesStore.get().getString('defaultPermission', 'workspace-write'));
      // 默认模型/思考强度：冷启动从偏好恢复，设置页与对话页首帧就能显示
      // 默认 Agent 预设：冷启动从偏好恢复，设置页/预设页首帧就显示已选项
      const storedDefaultPreset: string = PreferencesStore.get().getString('defaultAgentPreset', '');
      if (storedDefaultPreset.length > 0) {
        AppStorage.setOrCreate<string>('defaultAgentPreset', storedDefaultPreset);
      }
      const storedDefaultModel: string = PreferencesStore.get().getString('defaultModel', '');
      if (storedDefaultModel.length > 0) {
        AppStorage.setOrCreate<string>('defaultModel', storedDefaultModel);
      }
      const storedDefaultProvider: string = PreferencesStore.get().getString('defaultProvider', '');
      if (storedDefaultProvider.length > 0) {
        AppStorage.setOrCreate<string>('defaultProvider', storedDefaultProvider);
      }
      const storedDefaultEffort: string = PreferencesStore.get().getString('defaultEffort', '');
      if (storedDefaultEffort.length > 0) {
        AppStorage.setOrCreate<string>('defaultEffort', storedDefaultEffort);
      }
      // Bot 首页背景配色：必须在 init 之后立刻写进 AppStorage，
      // 否则 Bot 页首帧先用默认配色、等设置页读到偏好再跳色（进页面会看到一次明显变色）
      AppStorage.setOrCreate<string>('botBgTheme', PreferencesStore.get().getString('botBgTheme', BOT_BG_DEFAULT));
      // 工作步骤展示偏好 → AppStorage（对话页 StorageProp 响应式读取）
      AppStorage.setOrCreate<string>('workStepMode', PreferencesStore.get().getString('workStepMode', 'detailed'));
      AppStorage.setOrCreate<string>('workStepTiming', PreferencesStore.get().getString('workStepTiming', 'completion'));
      // 外观偏好：必须在 init 完成后再读，否则读到的是兜底值（重启后回默认色就是这个问题）
      // 语音输入开关：设置页关掉之后要能跨重启生效（会话页靠 @StorageLink 首帧读取）
      AppStorage.setOrCreate<boolean>('voiceInputEnabled', PreferencesStore.get().getBoolean('voiceInputEnabled', true));
      // 智感握姿开关（设置 → 对话，默认开启）：关闭后输入胶囊/置底按钮/会话节点卡带不再随握持手换边
      AppStorage.setOrCreate<boolean>('holdingHandEnabled', PreferencesStore.get().getBoolean('holdingHandEnabled', true));
      AppStorage.setOrCreate<boolean>('webRtcTransportEnabled', PreferencesStore.get().getBoolean('webRtcTransportEnabled', true));
      AppStorage.setOrCreate<boolean>('webRtcOnWifi', PreferencesStore.get().getBoolean('webRtcOnWifi', false));
      // 对话页「AI 生成内容，仅供参考」标识开关（设置 → 对话，默认开启）
      AppStorage.setOrCreate<boolean>('aiContentLabelEnabled', PreferencesStore.get().getBoolean('aiContentLabelEnabled', true));
      // 对话状态条默认改为「简约」（original）：
      // 一次性把上一版默认值 dsh（DSH 扫光）与历史遗留的空值/ios 迁到 original；
      // 用户自己选过的其它样式（经典流光/霓虹等）保持不动。
      const statusMigrated: boolean = PreferencesStore.get().getBoolean('statusAppearanceSimpleMigrated', false);
      if (!statusMigrated) {
        const storedStatus: string = PreferencesStore.get().getString('statusAppearance', '');
        if (storedStatus.length === 0 || storedStatus === 'dsh' || storedStatus === 'ios') {
          PreferencesStore.get().putString('statusAppearance', 'original');
        }
        PreferencesStore.get().putBoolean('statusAppearanceSimpleMigrated', true);
      }
      AppStorage.setOrCreate<string>('statusAppearance', PreferencesStore.get().getString('statusAppearance', 'original'));
      // 执行图标：新增「默认（系统加载图）」并作为默认选项。
      // 首次升级时把旧选择统一重置为 default（一次性迁移），之后保留用户自己的选择。
      let storedProcIcon: string = PreferencesStore.get().getString('procIconStyle', 'default');
      if (!PreferencesStore.get().getBoolean('procIconDefaultMigrated', false)) {
        storedProcIcon = 'default';
        PreferencesStore.get().putString('procIconStyle', 'default');
        PreferencesStore.get().putBoolean('procIconDefaultMigrated', true);
      }
      if (storedProcIcon === 'cells' || storedProcIcon.length === 0) {
        storedProcIcon = 'default';
      }
      AppStorage.setOrCreate<string>('procIconStyle', storedProcIcon);
      // TEMP-DEBUG 遗留修复：调试期曾把主题强制成 dark 并落盘，导致切浅色无效；一次性还原成跟随系统
      if (!PreferencesStore.get().getBoolean('themeForceDarkRepaired', false)) {
        PreferencesStore.get().putString('themeMode', 'system');
        PreferencesStore.get().putBoolean('themeForceDarkRepaired', true);
      }
      ThemeManager.get().init(this.context.config.colorMode);
      // 首次启动隐私同意已改由系统隐私弹窗（AGC 隐私声明）承担：
      // 应用内不再自绘同意弹窗，启动即视为已同意并直接联网。
      // PrivacyConsent 仍保留（记录版本、供设置页协议入口复用），需要时可恢复为版本化确认。
      PrivacyConsent.agree();
      this.startNetworking();
    })
    .catch((err: BusinessError) => {
      Logger.error('init preferences failed: ' + JSON.stringify(err));
      // 偏好读不出来时同样无法落盘同意状态：按「需要同意」处理
      AppStorage.setOrCreate<string>('privacyConsentState', 'required');
      ThemeManager.get().init(this.context.config.colorMode);
    });
  }

  /**
   * 网络/隧道初始化：只在用户同意协议后执行，且只执行一次。
   * 推迟到首帧之后：先让页面秒开，再在后台连网。
   */
  private startNetworking(): void {
    if (this.networkingStarted) {
      return;
    }
    this.networkingStarted = true;
    setTimeout(() => {
    TailscaleTunnelStore.get().start(this.context.filesDir + '/tailscale', this.context);
    // EasyTier：读设置并发一次状态；用户开过就直接拉起节点（失败时页面可见原因）。
    EasyTierTunnelStore.get().load();
    if (EasyTierTunnelStore.get().enabledValue()) {
      EasyTierTunnelStore.get().start();
    }
    // 网关下发的 10.x 私有地址（route=easytier）改写成引擎的本机转发地址。
    GatewayClient.get().setEndpointTunnelDetector((url: string): boolean => {
      try {
        return EasyTierTunnelStore.get().covers(url);
      } catch (detectErr) {
        return false;
      }
    });
    GatewayClient.get().setEndpointRewriter((url: string): string => {
      try {
        return EasyTierTunnelStore.get().proxyUrlFor(url);
      } catch (rewriteErr) {
        Logger.warn('easytier rewrite failed: ' + JSON.stringify(rewriteErr));
        return '';
      }
    });
    // 用户选「连接方式 → EasyTier」时，把局域网/公网地址换算成虚拟网网关地址
    // 恢复上次用户显式选择的连接方式（EasyTier/Tailscale 需要它来优先连隧道入口）
    const savedPreferredRoute: string = PreferencesStore.get().getString('preferredRoute', '');
    if (savedPreferredRoute.length > 0) {
      AppStorage.setOrCreate<string>('preferredRoute', savedPreferredRoute);
    }
    GatewayClient.get().setEasyTierCandidateProvider((url: string): string => {
      try {
        return EasyTierTunnelStore.get().gatewayProxyCandidate(url);
      } catch (candidateErr) {
        Logger.warn('easytier candidate failed: ' + JSON.stringify(candidateErr));
        return '';
      }
    });
    // 配对载荷自带 EasyTier 参数时（网关 route=easytier 的二维码）直接落库：
    // 网络名/密钥省得手抄，虚拟 IP 按网关地址顺延一位。
    GatewayClient.get().setEasyTierApplier((info: EasyTierPairingInfo): void => {
      try {
        const store: EasyTierTunnelStore = EasyTierTunnelStore.get();
        const applied: boolean = store.applyFromGateway(info.network, info.secret,
          info.gatewayIpv4, info.peers ?? '');
        if (applied) {
          Logger.info('easytier: gateway params applied network=' + info.network + ' gateway=' + info.gatewayIpv4);
          // 已启用但引擎还没就绪（密钥过期/引擎失败）：用新参数重启一次，无需重新扫码。
          store.restartIfEnabledNotReady();
        }
      } catch (applyErr) {
        Logger.warn('easytier: applying pairing payload failed ' + JSON.stringify(applyErr));
      }
    });
    // 探测 WebRTC 能力：蜂窝下 EasyTier 依赖的公共中继不可达，RTCDataChannel 是备选直连通路。
    // 只探测不建连，结果写 AppStorage('webRtcProbe')，不阻塞启动。
    void WebRtcProbe.probe();
    // 安装 RTC 桥接：注册信令钩子与发送器。
    // 默认开启（Auto 策略：蜂窝/跨网才尝试，Wi-Fi 局域网跳过；失败自动回退 WS）。
    RtcBridge.get().install();
    // 需要走 EasyTier 线路时才拉起引擎（未启用时什么都不做，与 Tailscale 的 enabler 同策略）。
    GatewayClient.get().setEasyTierEnabler((): void => {
      try {
        EasyTierTunnelStore.get().startIfEnabled();
      } catch (enableErr) {
        Logger.warn('easytier enabler failed ' + JSON.stringify(enableErr));
      }
    });
    // 换网络（Wi-Fi ↔ 蜂窝）后重建引擎：旧 socket 已失效，不重建会一直卡在死链路。
    GatewayClient.get().setEasyTierRebinder((): void => {
      try {
        EasyTierTunnelStore.get().onNetworkChanged();
      } catch (rebindErr) {
        Logger.warn('easytier rebind failed ' + JSON.stringify(rebindErr));
      }
    });
    GatewayClient.get().setTailnetEnabler(() => {
      // 只在用户开启过隧道时才拉起；关闭状态下切蜂窝保持直连（Cloudflare/局域网）
      TailscaleTunnelStore.get().startIfEnabled();
    });
    // 换网络 / 回前台重连前重建 tsnet 引擎：后台会释放网络，旧 socket 失效但状态仍报 Running，
    // 不重建就会一直对着僵尸引擎重试（用户只能杀 App 重开）。
    GatewayClient.get().setTailnetRebinder((): void => {
      try {
        TailscaleTunnelStore.get().rebuildAfterNetworkChange();
      } catch (rebuildErr) {
        Logger.warn('tailnet rebuild failed ' + JSON.stringify(rebuildErr));
      }
    });
    GatewayClient.get().setTailnetDialer((url: string): string => {
      const stage: string = AppStorage.get<string>('tailscaleStage') ?? 'disabled';
      if (stage !== 'ready') {
        return '';
      }
      // 统一使用轻量 tsnet 引擎的本地代理（避免两个引擎争用 18080 端口导致连接被踢）
      const dialed: string = TsnetBridge.startFastProxyForWsUrl(url, 18080);
      Logger.info('tailnet dial result=' + (dialed.length > 0 ? dialed : 'EMPTY'));
      Logger.info('tailnet dial ' + url + ' -> ' + (dialed.length > 0 ? dialed : 'FAILED'));
      return dialed;
    });
      // 有已保存的配对凭据时自动重连，无需重新扫码。
      if (!GatewayClient.get().autoConnect()) {
        Logger.info('no saved gateway, waiting for scan');
      }
      this.runPendingPairing();
    }, 120);
  }

  /** 调试/深度链接传入的配对载荷：同意协议后发起连接 */
  private runPendingPairing(): void {
    const payload: string = this.pendingPairPayload;
    if (payload.length === 0) {
      return;
    }
    this.pendingPairPayload = '';
    try {
      const parsed = parsePairingPayload(payload);
      if (parsed.ok) {
        GatewayClient.get().connectPairing(parsed);
      } else {
        Logger.error('payload invalid: ' + parsed.error);
      }
    } catch (e) {
      Logger.error('payload parse failed: ' + JSON.stringify(e));
    }
  }

  /**
   * 会话深链（对齐 iOS/Android）：
   *   dshmobile://session?gatewayId=<网关实例UUID>&id=<会话ID>
   *   dshmobile://session?gateway=<本机主机ID>&id=<会话ID>（旧参数，只允许当前主机）
   * gatewayId 大小写不敏感匹配已保存主机的 gatewayId（或本机档案 id）；不匹配则忽略。
   */
  private routeSessionDeepLink(want: Want): void {
    const uri: string = want.uri !== undefined ? want.uri : '';
    if (uri.length === 0 || !uri.startsWith('dshmobile://session')) {
      return;
    }
    // 冷启动时凭据/网关连接还没就绪，先挂起，稍后重试（最多 ~6s）
    this.pendingSessionDeepLink = uri;
    this.tryResumeSessionDeepLink();
    for (let i = 1; i <= 6; i++) {
      setTimeout(() => {
        this.tryResumeSessionDeepLink();
      }, i * 800);
    }
  }

  /** 解析并执行挂起的 dshmobile://session 深链；凭据未就绪时保持挂起等待下次重试。 */
  private tryResumeSessionDeepLink(): void {
    const uri: string = this.pendingSessionDeepLink;
    if (uri.length === 0) {
      return;
    }
    try {
      const q: number = uri.indexOf('?');
      const query: string = q >= 0 ? uri.substring(q + 1) : '';
      const params: Map<string, string> = new Map<string, string>();
      const pairs: string[] = query.split('&');
      for (const pair of pairs) {
        const eq: number = pair.indexOf('=');
        if (eq <= 0) {
          continue;
        }
        const name: string = pair.substring(0, eq);
        const raw: string = pair.substring(eq + 1);
        let value: string = raw;
        try {
          value = decodeURIComponent(raw);
        } catch (err) {
          value = raw;
        }
        if (!params.has(name)) {
          params.set(name, value);
        }
      }
      const sessionId: string = params.has('id') ? String(params.get('id')) : '';
      if (sessionId.length === 0) {
        this.pendingSessionDeepLink = '';
        return;
      }
      const activeId: string = GatewayClient.get().activeGatewayId();
      let localId: string = '';
      if (params.has('gateway')) {
        const legacy: string = String(params.get('gateway'));
        if (activeId.length === 0) {
          return;
        }
        if (legacy !== activeId) {
          this.pendingSessionDeepLink = '';
          return;
        }
        localId = activeId;
      } else {
        const identity: string = params.has('gatewayId') ? String(params.get('gatewayId')) : '';
        if (identity.length === 0) {
          this.pendingSessionDeepLink = '';
          return;
        }
        const saved = CredentialStore.get().findByGatewayId(identity);
        if (saved === null) {
          // 凭据还没加载（冷启动）或网关未知：保持挂起，等重试
          return;
        }
        localId = saved.id;
      }
      if (localId.length === 0) {
        return;
      }
      if (localId !== activeId) {
        const switched: boolean = GatewayClient.get().switchGateway(localId);
        if (!switched) {
          this.pendingSessionDeepLink = '';
          return;
        }
      }
      this.pendingSessionDeepLink = '';
      AppStorage.setOrCreate<string>('pendingSessionId', sessionId);
      Logger.info('deeplink session gateway=' + localId.substring(0, 12) + ' session=' + sessionId.substring(0, 18));
    } catch (err) {
      Logger.warn('deeplink parse failed: ' + JSON.stringify(err));
    }
  }

  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    const sessionId: string = want.parameters !== undefined && want.parameters['sessionId'] !== undefined
      ? String(want.parameters['sessionId']) : '';
    if (sessionId.length > 0) AppStorage.setOrCreate<string>('pendingSessionId', sessionId);
    if (want.parameters !== undefined && String(want.parameters['genuiDebugCard'] ?? '') === '1') {
      AppStorage.setOrCreate<boolean>('genuiDebugCard', true);
    }
    // 深链：dshmobile://session?...（App 已在前台/后台时再次被拉起）
    this.routeSessionDeepLink(want);
    // 应用已在前台/后台时再次从分享面板进入：同样走分享接收链路
    if (isShareWant(want)) {
      handleShareWant(want, this.context);
    }
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    Logger.info('UIBOOT onWindowStageCreate');
    // 先把窗口做成沉浸式并写入安全区，再 loadContent：
    // 页面首帧就能拿到真实 safeTop/safeBottom，不会先按兜底值排一遍再被顶一下（打开页面时「抖」）。
    windowStage.getMainWindow((werr: BusinessError, win: window.Window) => {
      if (!win) {
        Logger.error('getMainWindow failed: ' + JSON.stringify(werr));
      } else {
        try {
          win.setWindowLayoutFullScreen(true);
          win.setWindowBackgroundColor('#07182B');
          win.setWindowSystemBarProperties({
            statusBarColor: '#00000000',
            statusBarContentColor: '#FFFFFF',
            navigationBarColor: '#00000000',
            navigationBarContentColor: '#FFFFFF'
          });
          const sysArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
          const navArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
          const density: number = display.getDefaultDisplaySync().densityPixels;
          // 监听输入法高度：弹层据此上浮，避免输入框被键盘盖住
          try {
            win.on('keyboardHeightChange', (height: number) => {
              Logger.info('IMEKB event raw=' + height);
              const density: number = display.getDefaultDisplaySync().densityPixels;
              AppStorage.setOrCreate<number>('keyboardHeightVp', height > 0 ? height / density : 0);
            });
          } catch (ignored) {
          }
          // 第二事件源：avoidAreaChange 的键盘区域（部分版本 keyboardHeightChange 不回调时兜底）
          try {
            win.on('avoidAreaChange', (data: window.AvoidAreaOptions) => {
              if (data.type !== window.AvoidAreaType.TYPE_KEYBOARD) {
                return;
              }
              const density: number = display.getDefaultDisplaySync().densityPixels;
              const raw: number = data.area.bottomRect.height;
              Logger.info('AVOIDKB bottom=' + raw + ' top=' + data.area.topRect.height);
              AppStorage.setOrCreate<number>('keyboardHeightVp', raw > 0 ? raw / density : 0);
            });
          } catch (ignored) {
          }
          AppStorage.setOrCreate<number>('safeTopVp', sysArea.topRect.height / density);
          AppStorage.setOrCreate<number>('safeBottomVp', navArea.bottomRect.height / density);
          Logger.info('immersive ok: top=' + (sysArea.topRect.height / density) + ' bottom=' + (navArea.bottomRect.height / density));
        } catch (e) {
          Logger.error('immersive failed: ' + JSON.stringify(e));
        }
      }
      windowStage.loadContent('pages/Index', (err: BusinessError) => {
        if (err.code) {
          Logger.error('loadContent failed: ' + JSON.stringify(err));
          return;
        }
        Logger.info('loadContent done');
      });
    });
  }

  onForeground(): void {
    // 深链在后台/冷启动送达时，回到前台再试一次（凭据/连接此时通常已就绪）
    this.tryResumeSessionDeepLink();
    // 回到前台：连接器未注册时自动重试，不用每次手动点「重新注册」
    try {
      DeviceConnectors.setForeground(true);
      DeviceConnectors.onAppForeground();
    } catch (err) {
    }
    const fgStart: number = Date.now();
    Logger.info('FG_TIMING start');
    void BackgroundKeepAlive.stop();
    Logger.info('FG_TIMING keepalive-stopped +' + (Date.now() - fgStart));
    // 回前台时系统会按当前 colorMode 重刷状态栏，按当前页面重新写回正确颜色
    StatusBarStyle.refresh();
    Logger.info('FG_TIMING statusbar +' + (Date.now() - fgStart));
    GatewayClient.get().revalidateOnForeground();
    Logger.info('FG_TIMING revalidate +' + (Date.now() - fgStart));
    AppStorage.setOrCreate<string>('appLifecycle', 'foreground');
    // 通知首页：回到前台了。首次启动的系统隐私弹窗点完后，自己的同意弹窗可能在
    // 窗口未前台时被打开成「隐形模态」，这里让首页重来一次（见 Index.onConsentNudge）。
    AppStorage.setOrCreate<number>('consentNudge', (AppStorage.get<number>('consentNudge') ?? 0) + 1);
    // 回到前台：清掉任务完成的桌面角标
    NotificationService.clearBadge().catch(() => {
    });
    // 后台期间桌面端可能开跑或跑完：回前台立刻校准一次会话列表，
    // 不要再等下一拍轮询（用户看到的第一眼就是旧状态）。
    SessionStore.get().refreshSessionsNow();
    BotStore.get().setForeground(true);
    // 动态头像：回到前台，标记的时钟继续走（后台已停帧省电）
    setAvatarShown(true);
    Logger.info('FG_TIMING refresh-sessions +' + (Date.now() - fgStart));
    const state: string = AppStorage.get<string>('connectionState') ?? 'disconnected';
    if (state === 'connected') {
      DeviceConnectors.onConnected();
      // 连接重建：pushToken 允许重新上报（网关重启会丢 token 表）
      PushService.resetReported();
      void PushService.reportToken();
    } else {
      DeviceConnectors.onDisconnected();
    }
    // 未同意隐私协议前不自动重连
    if (PrivacyConsent.isAgreed() && PreferencesStore.get().isReady() && state !== 'connected' && state !== 'connecting') {
      GatewayClient.get().autoConnect();
    }
    Logger.info('FG_TIMING auto-connect +' + (Date.now() - fgStart));
    Logger.info('EntryAbility foreground: reconnect checked +' + (Date.now() - fgStart));
  }

  onBackground(): void {
    AppStorage.setOrCreate<string>('appLifecycle', 'background');
    BotStore.get().setForeground(false);
    // 动态头像：退后台停帧省电，回前台继续
    setAvatarShown(false);
    // 后台立即中断在途连接器调用（写类工具回 outcome_unknown，照片选择器除外）
    try {
      DeviceConnectors.setForeground(false);
    } catch (err) {
    }
    Logger.info('EntryAbility background: websocket lifecycle retained');
    // 用户可在「设置 → 后台与省电」关掉后台保持连接：关了就挂起 socket 并退出常驻，回前台自动重连。
    const realtime: boolean = AppStorage.get<boolean>('backgroundRealtime') ?? true;
    if (!realtime) {
      try {
        GatewayClient.get().suspendInBackground();
      } catch (suspendErr) {
        Logger.warn('suspend in background failed ' + JSON.stringify(suspendErr));
      }
      void BackgroundKeepAlive.stop();
      Logger.info('EntryAbility background: silent mode, connection suspended');
      return;
    }
    // 只要内嵌隧道开启就保持后台存活：回到 App 时无需等隧道冷启动（约 8–10 秒）。
    const tunnelOn: boolean = AppStorage.get<boolean>('tailscaleTunnelEnabled') ?? false;
    const agentWork: boolean = AppStorage.get<boolean>('agentWorkActive') ?? false;
    // 连接器已注册时同样保活：否则 App 退后台租约断开，主机侧所有 phone_* 调用
    // （定闹钟/建日程等）都会失败——这是「连着却指令收不到」的根因。
    const connectorsOn: boolean = (AppStorage.get<string>('connectorsState') ?? '') === 'registered';
    if (tunnelOn || agentWork || connectorsOn) {
      BackgroundKeepAlive.start(this.context).catch(() => {});
    } else {
      Logger.info('BGKEEP skipped (tunnel off)');
    }
  }

  onConfigurationUpdate(newConfig: Configuration): void {
    ThemeManager.get().applySystemColorMode(newConfig.colorMode);
    // 系统配色变化（含强制浅色/深色）会让状态栏回到默认色，重新计算并写回
    StatusBarStyle.refresh();
  }
}
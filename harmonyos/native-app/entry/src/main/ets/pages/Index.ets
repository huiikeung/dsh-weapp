import { BackgroundKeepAlive } from '../services/BackgroundKeepAlive';
import { common, ConfigurationConstant } from '@kit.AbilityKit';
import { Logger } from 'nativecore';
import { noteAvatarInput } from 'nativecore';
import { SessionStore, PreferencesStore, GatewayClient } from 'nativecore';
import { HomePage } from './HomePage';
import { GenuiBlockView } from '../components/GenuiBlockView';
import { AddNodePage } from './AddNodePage';
import { ConversationPage } from './ConversationPage';
import { BotHomePage } from './BotHomePage';
import { BotChatPage } from './BotChatPage';
import { BotRolePage } from './BotRolePage';
import { BotCreatePage } from './BotCreatePage';
import { BotManagePage } from './BotManagePage';
import { BotNewChatPage } from './BotNewChatPage';
import { BotFindPage } from './BotFindPage';
import { ModeWave } from '../components/ModeWave';

import { NodeManagePage } from './NodeManagePage';
import { PluginsPage } from './PluginsPage';
import { SchedulePage } from './SchedulePage';
import { SessionDefaultModelPage } from './SessionDefaultModelPage';
import { AddProviderPage } from './AddProviderPage';
import { SessionSettingsPage } from './SessionSettingsPage';
import { AppSettingsPage } from './AppSettingsPage';
import { SettingsPage } from './SettingsPage';
import { ModelsPage } from './ModelsPage';
import { TailscalePage } from './TailscalePage';
import { EasyTierPage } from './EasyTierPage';
import { StatusStylesPage } from './StatusStylesPage';
import { GlassMaterialPage } from './GlassMaterialPage';
import { PreferencePickerPage } from './PreferencePickerPage';
import { FontSizePage } from './FontSizePage';
import { ClawbotPage } from './ClawbotPage';
import { DeepSeekImportPage } from './DeepSeekImportPage';
import { StorageSpacePage } from './StorageSpacePage';
import { ConnectorsPage } from './ConnectorsPage';
import { ConnectorStatusPage } from './ConnectorStatusPage';
import { NetworkPage } from './NetworkPage';
import { PrivacyPolicyPage } from './PrivacyPolicyPage';
import { UserAgreementPage } from './UserAgreementPage';
import { openSessionRoute } from '../common/SessionRoute';
import { peekIncomingShareDraft } from '../services/IncomingShare';
import { StatusBarStyle } from '../services/StatusBarStyle';
import { PrivacyConsent } from '../services/PrivacyConsent';
import { promptAction } from '@kit.ArkUI';
import { BusinessError } from '@kit.BasicServicesKit';
import { PrivacyConsentDialog, consentDialogMaterial } from '../components/PrivacyConsentDialog';

// TEMP GenUI 调试样例（--ps genuiDebugCard 1 时渲染，验收后移除；正常启动不加载）
const GENUI_DEBUG_RAW: string = '{"root":{"type":"Text","props":{"text":"GenUI debug","fontSize":16}}}';
const GENUI_DEBUG_CV: string = '';

@Entry
@Component
struct Index {
  @Provide('pageStack') pageStack: NavPathStack = new NavPathStack();
  @StorageLink('isDark') isDark: boolean = false;
  /** 首次启动隐私同意：unknown / required / granted，未同意前不自动联网（见 EntryAbility.startNetworking） */
  @StorageLink('privacyConsentState') @Watch('onConsentStateChanged') consentState: string = 'unknown';
  /** 回到前台的自增计数：EntryAbility 每次 onForeground +1，用来重试被系统弹窗挡住的同意弹窗 */
  @StorageLink('consentNudge') @Watch('onConsentNudge') consentNudge: number = 0;
  /** 正在查看《用户协议》/《隐私政策》：此时不弹同意弹窗，返回首页后再弹 */
  @State consentDocOpen: boolean = false;
  /** 系统同意弹窗的 id（openCustomDialog 返回）；-1 表示没在显示 */
  private consentDialogId: number = -1;
  /** 正在打开或已经显示：启动时 aboutToAppear 和首页 didShow 都会触发，避免重复弹 */
  private consentDialogShown: boolean = false;
  /** 系统弹窗打不开时的兜底：改用自绘同意层，保证用户始终能看到并同意 */
  @State consentFallback: boolean = false;
  @StorageLink('themeMode') @Watch('applyAppColorMode') themeMode: string = 'system';
  @StorageLink('pendingSessionId') @Watch('openPendingSession') pendingSessionId: string = '';
  @StorageLink('pendingPageRoute') @Watch('openPendingPageRoute') pendingPageRoute: string = '';
  /** 系统分享落地的待发送草稿到达（自增计数）：由这里负责打开/新建会话 */
  @StorageLink('incomingShareSeq') @Watch('onIncomingShareArrived') incomingShareSeq: number = 0;
  /** 正在为分享打开会话（防重入） */
  private shareSessionOpening: boolean = false;

  /** 把 App 主题同步到窗口 colorMode：仅显式浅/深色时强制，跟随系统时设 NOT_SET */
  private applyAppColorMode(): void {
    try {
      const ctx = getContext(this) as common.ApplicationContext;
      let target: ConfigurationConstant.ColorMode = ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET;
      if (this.themeMode === 'dark') {
        target = ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
      } else if (this.themeMode === 'light') {
        target = ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT;
      }
      ctx.setColorMode(target);
      // setColorMode 会让系统按新 colorMode 重刷状态栏内容色（浅色 → 黑字），
      // 且这次重刷是异步的；页面已经显示时不会再触发 onShown，必须在这里补写回页面登记的颜色。
      setTimeout(() => StatusBarStyle.refresh(), 60);
      setTimeout(() => StatusBarStyle.refresh(), 600);
      setTimeout(() => StatusBarStyle.refresh(), 1200);
    } catch (err) {
      // 旧系统忽略
    }
  }

  @StorageLink('agentWorkActive') @Watch('onAgentWorkActive') agentWorkActive: boolean = false;

  /**
   * Bot 模式：'1' 时 Navigation 的**根内容**就是 Bot 首页。
   * 以前是 push 一层 bot-home 盖在工作首页上，结果手势返回 / 关闭 App 会先掉回工作首页。
   */
  @StorageLink('botMode') @Watch('onBotModeRootChanged') botModeRoot: string = '0';
  private botModeSeeded: boolean = false;
  /** 工作首页是否已经挂载过：挂载后常驻，Bot 模式只是盖在它上面，切回来不再重建整页 */
  @State private homeMounted: boolean = false;
  /** TEMP GenUI 验证浮层（--ps genuiDebugCard 1）：开关、加载失败回退、实测高度 */
  @State genuiDebugCard: boolean = false;
  @State genuiDebugFailed: boolean = false;
  @State genuiDebugHeight: number = 0;

  /**
   * 从 Bot 模式切回工作模式时，首页不能重新挂载：
   * 重建会把深海背景的 Canvas、品牌图、会话列表全部重做一遍（真机上黑屏 1 秒多再闪一下），
   * 所以首页首次显示后就常驻，Bot 首页作为覆盖层挂在同一个 Stack 里。
   */
  onBotModeRootChanged(): void {
    if (this.botModeRoot === '1') {
      // 首页被盖住：停掉深海背景动效，省电
      AppStorage.setOrCreate<boolean>('homePageVisible', false);
      return;
    }
    this.homeMounted = true;
    AppStorage.setOrCreate<boolean>('homePageVisible', true);
  }

  onAgentWorkActive(): void {
    const lifecycle: string = AppStorage.get<string>('appLifecycle') ?? 'foreground';
    if (this.agentWorkActive && lifecycle === 'background') {
      const context = getContext(this) as common.UIAbilityContext;
      BackgroundKeepAlive.start(context).catch(() => {});
    }
  }

  aboutToAppear(): void {
    Logger.info('UIBOOT Index aboutToAppear');
    // 让 NavBackButton 能自己 pop：组件内部读这个共享栈，不依赖各页面挂 onClick
    AppStorage.setOrCreate<NavPathStack>('navPathStack', this.pageStack);
    // 路由切换时同步状态栏归属页面：首页 NavBar 记为 ''，其它记 NavDestination 名字
// 必须用箭头函数包一层：直接传方法引用会丢 this（回调里的 this 不是页面实例），
    // 之后在回调里读写页面状态会抛 TypeError，框架回调里的异常无法捕获，进程会被直接杀掉。
    this.pageStack.setInterception({
      didShow: (from: NavDestinationContext | NavBar, to: NavDestinationContext | NavBar, operation: NavigationOperation,
        isAnimated: boolean) => {
        this.syncStatusBarRoute(from, to, operation, isAnimated);
      }
    });
    // 大缓存放到首帧后读，避免堵住启动
    setTimeout(() => {
      SessionStore.restoreCatalogCache();
    }, 80);
    this.applyAppColorMode();
    if (this.pendingSessionId.length > 0) this.openPendingSession();
    this.syncConsentDialog();
    if (this.pendingPageRoute.length > 0) {
      setTimeout(() => this.openPendingPageRoute(), 700);
    }
    // 冷启动直接被系统分享拉起：草稿可能先于本页落好（@Watch 不为初始同步触发），补一次检查
    setTimeout(() => this.onIncomingShareArrived(), 500);
    // 上次停留在 Bot 模式：直接换根内容，不再往栈里 push 一层。
    // StorageLink 的默认值是 '0'，区分不了「没存过」，所以这里以偏好里的值为准。
    if (!this.botModeSeeded) {
      this.botModeSeeded = true;
      const stored: string = PreferencesStore.get().getString('botMode', this.botModeRoot);
      this.botModeRoot = stored === '1' ? '1' : '0';
    }
    // 非 Bot 模式启动：首页立刻挂载；Bot 模式启动则等第一次切回工作模式再挂载（不拖慢冷启动）
    this.homeMounted = this.botModeRoot !== '1';
  }

  private openPendingPageRoute(): void {
    const route: string = this.pendingPageRoute;
    if (route.length === 0) return;
    this.pendingPageRoute = '';
    // 深链 bot-home 现在等价于「切到 Bot 模式」，不再 push 一层
    if (route === 'bot-home') {
      this.botModeRoot = '1';
      return;
    }
    this.pageStack.pushPathByName(route, null);
  }

  private openPendingSession(): void {
    const sessionId: string = this.pendingSessionId;
    if (sessionId.length === 0) return;
    this.pendingSessionId = '';
    SessionStore.get().open(sessionId);
    openSessionRoute(this.pageStack);
  }

  /**
   * 系统分享草稿到达（分享面板 → 本应用）：进入会话页发送。
   * 会话页已挂在路由栈里时由它自己消费草稿（重复 push 会叠出第二个会话页实例）；
   * 否则这里打开当前会话，没有当前会话就新建一个（对齐 iOS 分享默认进「新会话」）。
   */
  private onIncomingShareArrived(): void {
    if (peekIncomingShareDraft() === undefined) {
      return;
    }
    const names: string[] = this.pageStack.getAllPathName();
    if (names.indexOf('session') >= 0) {
      return;
    }
    // Bot 模式下分享进来：切回工作模式（会话页属于工作模式）
    if (this.botModeRoot === '1') {
      this.botModeRoot = '0';
    }
    if (!this.homeMounted) {
      this.homeMounted = true;
    }
    this.openShareTargetSession(0);
  }

  /** 为分享内容打开会话：有当前会话直接进；没有则等网关连上后新建 */
  private openShareTargetSession(attempt: number): void {
    if (peekIncomingShareDraft() === undefined || this.shareSessionOpening) {
      return;
    }
    const currentSession: string = SessionStore.get().currentSessionId();
    if (currentSession.length > 0) {
      openSessionRoute(this.pageStack);
      return;
    }
    if (!GatewayClient.get().isConnected()) {
      // 冷启动被分享拉起时网关可能还在连接：最多等约 7.5 秒
      if (attempt >= 5) {
        Logger.warn('[SHARE] gateway not ready, draft kept for later');
        try {
          this.getUIContext().getPromptAction()
            .showToast({ message: '已接收分享内容，连接网关后打开会话即可发送', duration: 3000 });
        } catch (ignored) {
        }
        return;
      }
      setTimeout(() => this.openShareTargetSession(attempt + 1), 1500);
      return;
    }
    this.shareSessionOpening = true;
    // 新会话按「新会话默认配置 → Agent 预设」创建（与首页新建会话同一条链路）
    const defaultPreset: string = AppStorage.get<string>('defaultAgentPreset') ?? '';
    const presetToUse: string = defaultPreset.length > 0
      ? defaultPreset : PreferencesStore.get().getString('defaultAgentPreset', '');
    GatewayClient.get().createSession('', presetToUse).then((id: string) => {
      this.shareSessionOpening = false;
      SessionStore.rememberBlankSession(id);
      SessionStore.get().open(id);
      SessionStore.get().refreshSessionsNow();
      openSessionRoute(this.pageStack);
    }).catch((error: Error) => {
      this.shareSessionOpening = false;
      Logger.error('[SHARE] create session failed: ' + error.message);
      try {
        this.getUIContext().getPromptAction()
          .showToast({ message: '打开会话失败：' + error.message, duration: 3000 });
      } catch (ignored) {
      }
    });
  }

  @Builder
  PageMap(name: string) {
    if (name === 'bot-home') {
      BotHomePage();
    } else if (name === 'bot-chat') {
      BotChatPage();
    } else if (name === 'bot-role') {
      BotRolePage();
    } else if (name === 'bot-manage') {
      BotManagePage();
    } else if (name === 'bot-create') {
      BotCreatePage();
    } else if (name === 'bot-new-chat') {
      BotNewChatPage();
    } else if (name === 'bot-find') {
      BotFindPage();
    } else if (name === 'session') {
      ConversationPage();
    } else if (name === 'connectors') {
      ConnectorsPage();
    } else if (name === 'connector-status') {
      ConnectorStatusPage();
    } else if (name === 'plugins') {
      PluginsPage();
    } else if (name === 'schedule') {
      SchedulePage();
    } else if (name === 'node-manage') {
      NodeManagePage();
    } else if (name === 'add-node') {
      AddNodePage();
    } else if (name === 'session-settings') {
      SessionSettingsPage();
    } else if (name === 'session-model') {
      SessionDefaultModelPage();
    } else if (name === 'app-settings') {
      AppSettingsPage();
    } else if (name === 'settings') {
      SettingsPage();
    } else if (name === 'add-provider') {
      AddProviderPage();
    } else if (name === 'models') {
      ModelsPage();
    } else if (name === 'tailscale') {
      TailscalePage();
    } else if (name === 'easytier') {
      EasyTierPage();
    } else if (name === 'glass-material') {
      GlassMaterialPage();
    } else if (name === 'status-styles') {
      StatusStylesPage();
    } else if (name === 'pref-picker') {
      PreferencePickerPage();
    } else if (name === 'font-size') {
      FontSizePage();
    } else if (name === 'clawbot') {
      ClawbotPage();
    } else if (name === 'deepseek-import') {
      DeepSeekImportPage();
    } else if (name === 'storage-space') {
      StorageSpacePage();
    } else if (name === 'network') {
      NetworkPage();
    } else if (name === 'privacy-policy') {
      PrivacyPolicyPage();
    } else if (name === 'user-agreement') {
      UserAgreementPage();
    }
  }

  /** 路由切换回调：把「当前显示的是哪个页面」同步给状态栏样式（首页 NavBar 记为 ''） */
  private syncStatusBarRoute(from: NavDestinationContext | NavBar,
    to: NavDestinationContext | NavBar, operation: NavigationOperation, isAnimated: boolean): void {
    const ctx: NavDestinationContext | undefined = to as NavDestinationContext;
    const routeName: string = ctx !== undefined && ctx.pathInfo !== undefined &&
      ctx.pathInfo !== null ? ctx.pathInfo.name : '';
    StatusBarStyle.setRoute(routeName);
    // 首页是否可见：进入二级页后暂停首页背景动效，降低后台绘制发热
    AppStorage.setOrCreate<boolean>('homePageVisible', routeName === '');
    // 协议页在前台时先不弹同意弹窗（它是在弹窗收起后推入的）；其它任何页面显示时（首页、会话页、
    // 设置页……），还没同意就把同意弹窗重新弹出来。
    // 不能只认首页：深链可能先打开了别的页面，协议页是在它上面推入的，返回时回到的是那个页面而不是首页。
    this.consentDocOpen = routeName === 'privacy-policy' || routeName === 'user-agreement';
    this.syncConsentDialog();
  }


  /** 偏好里的同意状态同步到 AppStorage 后触发 */
  onConsentStateChanged(): void {
    this.syncConsentDialog();
  }

  /**
   * 回到前台的自增计数（EntryAbility.onForeground 里 +1）。
   * 首次启动时系统隐私弹窗会盖在应用窗口上：那期间 openCustomDialog 成功但窗口未前台，
   * 弹窗「打开了却看不见」且 modal 拦截输入 —— 表现就是系统弹窗点完、我们的弹不出来还卡死。
   * 这里在回到前台时强制重来一次：先关掉可能存在的隐形弹窗，再重新弹。
   */
  onConsentNudge(): void {
    if (this.consentState !== 'required' || this.consentDocOpen) {
      return;
    }
    Logger.info('CONSENT nudge on foreground, reopen dialog');
    this.closeConsentDialog();
    setTimeout(() => {
      this.syncConsentDialog();
    }, 120);
  }

  /**
   * 同意状态：unknown（偏好还没读出来）/ required（需要用户同意）/ granted（已同意）。
   * 由 EntryAbility 在偏好初始化后写入，用户点同意后由 PrivacyConsent.agree() 改成 granted。
   */
  private syncConsentDialog(): void {
    // 自绘同意弹窗已下线：首次启动的隐私同意由系统隐私弹窗（AGC 隐私声明）承担，
    // 启动流程在这里只会关闭可能残留的弹窗，不再主动弹出。
    // 《用户协议》《隐私政策》仍可在「设置 → 关于」里查看。
    this.closeConsentDialog();
  }

  /** 同意弹窗内容（openCustomDialog 的 builder 必须写成 () => { this.内部builder() } 的形式） */
  @Builder
  consentDialogContent() {
    PrivacyConsentDialog({
      onAgree: () => {
        PrivacyConsent.agree();
      },
      onDisagree: () => {
        Logger.info('CONSENT disagree (system dialog) -> terminateSelf');
        // 不同意则退出应用；下次启动仍会看到同意弹窗
        const ctx = getContext(this) as common.UIAbilityContext;
        ctx.terminateSelf().catch(() => {
        });
      },
      onOpenDoc: (route: string) => {
        this.openConsentDoc(route);
      }
    })
  }

  /**
   * 首次启动隐私同意弹窗：全局自定义弹窗（promptAction.openCustomDialog）+ 沉浸光感材质，
   * 模态且不会被返回键/遮罩关掉。
   *
   * 不用 CustomDialogController：这个 SDK 下它的 builder 写成组件调用时，编译器不会转成 builder 闭包，
   * 运行时会以「class constructor cannot called without new」崩溃。
   */
  private showConsentDialog(): void {
    if (this.consentState !== 'required' || this.consentDocOpen || this.consentFallback || this.consentDialogShown) {
      return;
    }
    this.consentDialogShown = true;
    Logger.info('CONSENT opening dialog');
    try {
      this.getUIContext().getPromptAction().openCustomDialog({
        builder: () => {
          this.consentDialogContent();
        },
        onWillAppear: () => {
          Logger.info('CONSENT dialog will appear');
        },
        alignment: DialogAlignment.Center,
        autoCancel: false,
        isModal: true,
        systemMaterial: consentDialogMaterial(),
        onWillDismiss: (action: DismissDialogAction) => {
          // 注册了这个回调后，返回键/点遮罩不会直接关闭；未同意前什么都不做，弹窗保持打开
        }
      }).then((dialogId: number) => {
        Logger.info('CONSENT dialog opened id=' + dialogId);
        this.consentDialogId = dialogId;
        // 打开动画期间用户已经同意、或点了协议链接：拿到 id 后立刻补关
        if (this.consentState === 'granted' || this.consentDocOpen) {
          this.closeConsentDialog();
        }
      }).catch((err: BusinessError) => {
        Logger.error('consent dialog failed: code=' + err.code + ' message=' + err.message);
        this.consentDialogShown = false;
        this.consentFallback = true;
      });
    } catch (err) {
      const fail = err as BusinessError;
      Logger.error('consent dialog failed: code=' + fail.code + ' message=' + fail.message);
      this.consentDialogShown = false;
      this.consentFallback = true;
    }
  }

  private closeConsentDialog(): void {
    this.consentDialogShown = false;
    if (this.consentDialogId >= 0) {
      Logger.info('CONSENT close dialog id=' + this.consentDialogId + ' state=' + this.consentState);
      try {
        this.getUIContext().getPromptAction().closeCustomDialog(this.consentDialogId);
      } catch (err) {
        Logger.error('consent dialog close failed: ' + JSON.stringify(err));
      }
      this.consentDialogId = -1;
    }
  }

  /** 打开协议页查看全文：先收起弹窗，返回首页时 syncConsentDialog 会重新弹出来 */
  private openConsentDoc(route: string): void {
    Logger.info('CONSENT open doc ' + route);
    this.consentDocOpen = true;
    this.closeConsentDialog();
    this.pageStack.pushPathByName(route, null);
  }
  /** 自绘同意层：和系统弹窗同一份内容，外面套一层半透明遮罩 + 奶白/深色玻璃卡片 */
  @Builder
  consentFallbackOverlay() {
    Stack({ alignContent: Alignment.Center }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('rgba(0,0,0,0.45)')
        .hitTestBehavior(HitTestMode.Block)
      Column() {
        PrivacyConsentDialog({
          onAgree: () => {
            PrivacyConsent.agree();
          },
          onDisagree: () => {
            Logger.info('CONSENT disagree (fallback overlay) -> terminateSelf');
            const ctx = getContext(this) as common.UIAbilityContext;
            ctx.terminateSelf().catch(() => {
            });
          },
          onOpenDoc: (route: string) => {
            this.openConsentDoc(route);
          }
        })
      }
      // 留白由 PrivacyConsentDialog 自己带（和系统弹窗里保持一致）
      .width('calc(100% - 48vp)')
      .borderRadius(20)
      .backgroundColor(this.isDark ? 'rgba(44,46,52,0.70)' : 'rgba(255,255,255,0.72)')
      .backgroundBlurStyle(BlurStyle.COMPONENT_THICK, {
        colorMode: this.isDark ? ThemeColorMode.DARK : ThemeColorMode.LIGHT
      })
      .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.22)' : 'rgba(255,255,255,0.65)' })
      .shadow({ radius: 28, color: 'rgba(0,0,0,0.28)', offsetY: 12 })
      .clip(true)
    }
    .width('100%')
    .height('100%')
  }

  build() {
    Stack() {
      Navigation(this.pageStack) {
        Stack() {
          // 工作首页：挂载后常驻，Bot 模式下只是隐藏（不是销毁）
          if (this.homeMounted) {
            Column() {
              HomePage()
            }
            .width('100%')
            .height('100%')
            .visibility(this.botModeRoot === '1' ? Visibility.None : Visibility.Visible)
          }
          // Bot 首页：盖在工作首页之上；返回手势/关闭 App 仍然不会先露出工作首页
          if (this.botModeRoot === '1') {
            BotHomePage()
          }
        }
        .width('100%')
        .height('100%')
      }
      .navDestination(this.PageMap)
      .hideTitleBar(true)
      .mode(NavigationMode.Stack)
      .width('100%')
      .height('100%')
      .backgroundColor(this.isDark ? '#000000' : '#F2F2F7')

      // 模式切换波纹（工作 ⇄ Bot，对齐 iOS WorkspaceModeWave）
      ModeWave()

      // TEMP GenUI 验证浮层（--ps genuiDebugCard 1 时显示，验收后移除）
      if (this.genuiDebugCard) {
        Column({ space: 10 }) {
          Text('GenUI debug · ' + (this.genuiDebugFailed ? 'FAILED(回退)' : ('h=' + this.genuiDebugHeight.toFixed(0) + 'vp')))
            .fontSize(13)
            .fontColor('#FFFFFF')
          if (!this.genuiDebugFailed) {
            GenuiBlockView({
              segmentId: 'debug-genui-0',
              rawJson: GENUI_DEBUG_RAW,
              contentVersion: GENUI_DEBUG_CV,
              interactive: true,
              isDark: true,
              fontScale: 1,
              onAction: (blockId: string, contentVersion: string, actionJson: string) => {
                console.info('GENUI_DEBUG_ACTION ' + actionJson);
              },
              onHeight: (blockId: string, heightVp: number) => {
                this.genuiDebugHeight = heightVp;
              },
              onFailed: (blockId: string) => {
                this.genuiDebugFailed = true;
                console.info('GENUI_DEBUG_FAILED ' + blockId);
              }
            })
            .width('100%')
          }
        }
        .width('100%')
        .height('100%')
        .padding(16)
        .backgroundColor('#05101f')
        .alignItems(HorizontalAlign.Start)
      }


    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.isDark ? '#000000' : '#F2F2F7')
    // 动态头像的时钟靠触摸续命：任何触摸都算「有人在看」，
    // 否则首个头像挂载 30 秒后进入静息态，头像永久静止（idle/asleep hold still）。
    .onTouch((event: TouchEvent) => {
      noteAvatarInput();
    })
  }
}

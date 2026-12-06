import { KeyboardAvoidMode, uiMaterial } from '@kit.ArkUI';
import { currentGlassLevel, currentGlassMaterialLevel } from '../common/GlassMaterial';
import { bundleManager, common } from '@kit.AbilityKit';
import { pasteboard } from '@kit.BasicServicesKit';
import type { GatewayFrame, ThemeMode, WorkStepOption } from 'nativecore';
import { HdsNavDestination, HdsTitleBarContentStyle, ScrollEffectType, hdsMaterial } from '@kit.UIDesignKit';
import { SETTINGS_MAX_WIDTH } from '../common/Responsive';
import {
  applyMenuKeepKeyboard, ensureMenuKeepKeyboard, MENU_KEEP_DEFAULT, MENU_KEEP_KEY
} from '../common/MenuPopupSetting';
import { ensureGlassLevel, glassLevelLabel, GLASS_LEVEL_DEFAULT, GLASS_LEVEL_KEY } from '../common/GlassMaterial';
import { NodeManageSheet } from '../components/NodeManageSheet';
import { HostGlyph, ServerGlyph } from '../components/GlyphIcons';
import { TailscaleMarkView } from '../components/TailscaleMarkView';
import { consumeSettingsDirty } from '../services/SettingsRefresh';
import { EasyTierMarkView } from '../components/EasyTierMarkView';
import { Haptics } from '../services/Haptics';
import { RtcBridge } from '../services/RtcBridge';
import { AttachmentCache, BOT_BG_DEFAULT, BOT_PALETTES, CredentialStore, GatewayClient, Logger, NotificationService, PreferencesStore, SessionStore, SessionSummary, ThemeManager, WorkStepPresentation, WorkspaceRow } from 'nativecore';
import type { SavedGateway } from 'nativecore';

// 标题栏内容风格：滚动模糊生效时保持正文色标题（系统默认会切成白字）
const TITLE_BAR_CONTENT: HdsTitleBarContentStyle = {
  titleStyle: { mainTitleColor: $r('sys.color.font_primary') },
  menuStyle: { iconColor: $r('sys.color.icon_primary'), backgroundColor: $r('sys.color.comp_background_tertiary') }
};

/**
 * 工作步骤档位文案：作为独立组件直接订阅 AppStorage，
 * 二级选择页写入后这个 Text 一定会自己重绘（不依赖父页面的 @Builder 参数是否重算）。
 */
@Component
struct WorkStepValueText {
  @Prop kind: string = 'mode';
  @Prop textColor: string = '';
  @StorageProp('workStepMode') workStepMode: string = 'reading';
  @StorageProp('workStepTiming') workStepTiming: string = 'completion';

  build() {
    Text(this.kind === 'mode'
      ? WorkStepPresentation.modeLabel(this.workStepMode)
      : WorkStepPresentation.timingLabel(this.workStepTiming))
      .fontSize(15)
      .fontColor(this.textColor)
      .maxLines(1)
      .textOverflow({ overflow: TextOverflow.Ellipsis })
      .constraintSize({ maxWidth: 200 })
  }
}

/**
 * 设置行右侧值：独立组件直接订阅 AppStorage，二级页写入后自己重绘
 * （与 WorkStepValueText 同一思路，覆盖外观/状态条/执行图标/语言/震动/字号）。
 */
@Component
struct PrefValueText {
  @Prop kind: string = '';
  @Prop textColor: string = '';
  @StorageProp('appearanceMode') appearanceMode: string = 'auto';
  @StorageProp('statusAppearance') statusAppearance: string = 'original';
  @StorageProp('procIconStyle') procIconStyle: string = 'default';
  @StorageProp('appLanguage') appLanguage: string = 'system';
  @StorageProp('hapticsLevel') hapticsLevel: string = 'medium';
  @StorageProp('contentFontSize') contentFontSize: string = '标准';
  @StorageProp('clawbotStatusSummary') clawbotStatusSummary: string = '未读取';

  private pick(ids: string[], labels: string[], id: string): string {
    for (let i = 0; i < ids.length; i++) {
      if (ids[i] === id) {
        return labels[i];
      }
    }
    return labels.length > 0 ? labels[0] : '';
  }

  private label(): string {
    if (this.kind === 'appearance') {
      return this.pick(['auto', 'light', 'dark'], ['跟随系统', '浅色', '深色'], this.appearanceMode);
    }
    if (this.kind === 'status') {
      return this.pick(['dsh', 'classic', 'neon', 'terminal', 'candy', 'glitch', 'original'],
        ['DSH 默认', '经典流光', '霓虹', '终端', '糖果', '故障', '简约'], this.statusAppearance);
    }
    if (this.kind === 'procion') {
      return this.pick(['default', 'spin-ring', 'terra', 'morph', 'grid', 'orbit', 'ripple', 'wave', 'pulse-ring', 'breathe-bars', 'spin-square', 'typing-dots', 'scan-line'],
        ['默认', '旋转圆环', '思考球', '变形方', '点阵', '轨道', '波纹', '声波', '脉冲环', '呼吸条', '旋方', '打字点', '扫描线'], this.procIconStyle);
    }
    if (this.kind === 'language') {
      return this.pick(['system', 'zh', 'en'], ['跟随系统', '简体中文', 'English'], this.appLanguage);
    }
    if (this.kind === 'haptics') {
      return this.pick(['off', 'light', 'medium', 'heavy'], ['关闭', '轻', '中', '重'], this.hapticsLevel);
    }
    if (this.kind === 'fontsize') {
      return this.contentFontSize;
    }
    if (this.kind === 'clawbot') {
      return this.clawbotStatusSummary;
    }
    return '';
  }

  build() {
    Text(this.label())
      .fontSize(15)
      .fontColor(this.textColor)
      .maxLines(1)
      .textOverflow({ overflow: TextOverflow.Ellipsis })
      .constraintSize({ maxWidth: 200 })
  }
}

/**
 * 设置（左侧栏「设置」）：逐行对齐小程序 pages/settings。
 * 分组顺序：连接 → 外观 → 通用设置 → 对话 → 实验性功能 → 关于（逐行对齐 settings.wxml）。
 * 无原生数据源的行在本页用 AppStorage（小写驼峰键）保存开关，并同步 PreferencesStore 持久化。
 */
@Component
export struct AppSettingsPage {
  @Consume('pageStack') pageStack: NavPathStack;
  @StorageLink('isDark') isDark: boolean = false;
  @StorageLink('themeMode') themeMode: string = 'dark';
  @StorageLink('connectionState') connection: string = 'disconnected';
  @StorageLink('gatewayName') gatewayName: string = '';
  @StorageLink('transportKind') transportKind: string = '';
  @StorageLink('publicAccessState') publicAccessState: string = '';
  @StorageLink('sessions') sessions: SessionSummary[] = [];
  @StorageLink('workspaces') workspaces: WorkspaceRow[] = [];
  @StorageLink('safeTopVp') safeTopStorage: number = 0;
  // 内嵌网络（从会话设置移到这里）：隧道状态在进入/回到本页时从偏好 + AppStorage 显式同步。
  // NavDestination 返回时本页实例是复用的，页面隐藏期间收到的状态/AppStorage 变更
  // 不会把这一帧标脏，卡片会停在旧值（必须退出设置再进才更新）。
  // 所以二级页进入时打脏标记，本页 onShown 消费后按同路由重建自己。
  @State tailscaleEnabled: boolean = false;
  @State tailscaleStage: string = 'disabled';
  @State easyTierEnabled: boolean = false;
  @State easyTierStage: string = 'disabled';
  @StorageLink('networkBearer') networkBearer: string = '';
  @StorageLink('activeEndpoint') activeEndpoint: string = '';
  @StorageLink('endpointKind') endpointKind: string = '';
  // 实际走的链路（GatewayClient 每次拨号前发布）：内嵌 Tailscale / EasyTier 私有网
  @StorageLink('transportTailnet') transportTailnet: boolean = false;
  @StorageLink('transportEasyTier') transportEasyTier: boolean = false;
  /** 实际链路（GatewayClient 发布）：lan / tailscale / easytier / public */
  @StorageLink('connectionRoute') connectionRoute: string = '';
  @StorageLink('modelList') modelCountList: string[] = [];
  // 连接方式（公网 / Tailscale / EasyTier）：选择后由 GatewayClient 换端点重连
  @StorageLink('preferredRoute') preferredRoute: string = '';
  @State routeHint: string = '';
  /** 沉浸光感材质档位：改这里，所有 HdsGlassSurface（首页两钮、置底按钮、模式按钮、队列/任务/目标面板）一起换 */
  @StorageLink(GLASS_LEVEL_KEY) glassLevel: number = GLASS_LEVEL_DEFAULT;
  /** 模型菜单弹出方式：关闭 = 原生玻璃菜单；开启 = 自绘弹层（不收起输入法） */
  @StorageLink(MENU_KEEP_KEY) menuKeepKeyboard: boolean = MENU_KEEP_DEFAULT;
  private scroller: Scroller = new Scroller();
  @StorageLink('gatewayVersion') gatewayVersion: string = '';
  /** 网关插件自报版本（hello.gatewayVersion），为空时回落到插件目录 */
  @StorageLink('gatewayPluginVersion') gatewayPluginVersion: string = '';
  /** 主机 DSH 内核版本（hello.dshVersion） */
  @StorageLink('gatewayDshVersion') gatewayDshVersion: string = '';
  @StorageLink('pluginBundles') pluginBundles: Object[] = [];
  @StorageLink('scheduleTasks') scheduleTasks: Object[] = [];

  // ── 对齐小程序的本地偏好：AppStorage 键名小写驼峰，PreferencesStore 持久化 ──
  @StorageLink('settingsGlassEnabled') settingsGlassEnabled: boolean = true;
  @StorageLink('sessionGlassEnabled') sessionGlassEnabled: boolean = true;
  @StorageLink('bottomSheetGlassEnabled') bottomSheetGlassEnabled: boolean = true;
  @StorageLink('homeAnimationEnabled') homeAnimationEnabled: boolean = true;
  /** Bot 模式背景配色（与 BotBackground 通过 AppStorage 联动） */
  @StorageLink('botBgTheme') botBgTheme: string = BOT_BG_DEFAULT;
  @StorageLink('voiceInputEnabled') voiceInputEnabled: boolean = true;
  /** 智感握姿：左手握持时输入胶囊/置底按钮换到拇指侧、会话节点卡带贴左缘（默认开启） */
  @StorageLink('holdingHandEnabled') holdingHandEnabled: boolean = true;
  @StorageLink('webRtcTransportEnabled') webRtcTransportEnabled: boolean = true;
  @StorageLink('webRtcState') webRtcState: string = 'disabled';
  @StorageLink('webRtcReason') webRtcReason: string = '';
  @StorageLink('webRtcPath') webRtcPath: string = '';
  @StorageLink('webRtcOnWifi') webRtcOnWifi: boolean = false;
  /** 对话页每轮 AI 回复开头的「AI 生成内容，仅供参考」标识（默认开启） */
  @StorageLink('aiContentLabelEnabled') aiContentLabelEnabled: boolean = true;
  @StorageLink('showAccountCard') showAccountCard: boolean = false;
  /** 会话节点胶囊：默认展开显示（关闭则默认收起成贴边把手） */
  @StorageLink('capsuleDefaultExpanded') capsuleDefaultExpanded: boolean = false;
  /** 胶囊常显：关闭后会话页不再显示侧边胶囊 */
  @StorageLink('capsuleAlwaysVisible') capsuleAlwaysVisible: boolean = true;
  /** 对话页右上角按钮合并成胶囊（关闭 = 恢复独立圆钮） */
  @StorageLink('convHeaderCapsule') convHeaderCapsule: boolean = true;
  /** 后台是否保持连接：关掉 = 退后台挂起 socket 省电，回前台自动重连 */
  @StorageLink('backgroundRealtime') backgroundRealtime: boolean = true;
  /** 对话页返回按钮右置：开启后返回并入右上角按钮组最左、标题贴最左 */
  @StorageLink('convHeaderBackRight') convHeaderBackRight: boolean = false;
  @StorageLink('notifyEnabled') notifyEnabled: boolean = false;
  @StorageLink('clawbotBridgeEnabled') clawbotBridgeEnabled: boolean = false;
  /** 实验性：导入 DeepSeek 会话记录（开启后左侧栏连接器下方出现「导入」入口） */
  @StorageLink('deepseekImportEnabled') deepseekImportEnabled: boolean = false;
  @StorageLink('appLanguage') appLanguage: string = 'system';
  @StorageLink('appearanceMode') appearanceMode: string = 'auto';
  @StorageLink('statusAppearance') statusAppearance: string = 'original';
  @StorageLink('procIconStyle') procIconStyle: string = 'default';
  /** 二级页回传的选择（kind\u0001id），@Watch 复用 applyOptionChoice */
  @StorageLink('prefPickerChoice') @Watch('onPrefPickerChoice') prefPickerChoice: string = '';

  @State fontSize: string = '标准';
  @State haptics: string = 'medium';
  @State textFont: string = '';
  @State codeFont: string = '';
  @State terminalFont: string = '';
  @State codeSize: string = '';
  @State terminalSize: string = '';
  @State hint: string = '';
  @State notificationHint: string = '';
  @State appVersion: string = '1.0.2';
  // 直接绑 AppStorage：选择页（PreferencePickerPage）写 AppStorage 后，本页行文案立刻刷新，
  // 不依赖返回时的 @Watch/onShown 是否触发。
  @StorageProp('workStepMode') @Watch('onWorkStepStorage') workStepMode: string = 'reading';
  @StorageProp('workStepTiming') @Watch('onWorkStepStorage') workStepTiming: string = 'completion';
  /** 选择页写入后递增：用作「偏好已变化」的可靠信号，让本页行文案立即刷新 */
  @StorageProp('prefPickerRevision') @Watch('onPickerRevision') prefPickerRevision: number = 0;
  /** 行文案镜像（@State），避免 @Builder 参数不随 @StorageProp 重算 */
  @State workStepLabel: string = '详细';
  @State workStepTimingLabel: string = '回答结束后';
  @State glassStylePreset: string = 'glass-default';
  @State nativeStylePreset: string = 'default';
  @State cardStylePreset: string = 'float';

  /** 行内说明的 ⓘ 弹窗：当前打开的键（空=关闭）与文案 */
  @State hintMenuOpen: string = '';
  @State hintText: string = '';

  // 页内轻量弹层（复用半模态写法）
  @State pickerOpen: boolean = false;
  @State pickerKind: string = '';
  @State pickerTitle: string = '';
  @State pickerSubtitle: string = '';
  @State fontSheetOpen: boolean = false;
  @State infoOpen: boolean = false;
  /** 节点管理底部弹窗 */
  @State nodeSheetOpen: boolean = false;
  @State infoTitle: string = '';
  @State infoText: string = '';

  // 连接相关弹层（保留公网访问 / 公网权限）
  @State connectionSheetOpen: boolean = false;
  @State connectionSheetKind: string = '';
  @State connectionHint: string = '';

  private textColor(): string {
    return this.isDark ? '#F1F4FA' : '#101318';
  }

  private subColor(): string {
    return this.isDark ? 'rgba(241,244,250,0.55)' : 'rgba(16,19,24,0.55)';
  }

  private cardBg(): string {
    return this.isDark ? 'rgba(255,255,255,0.06)' : '#FFFFFF';
  }

  private pageBg(): string {
    return this.isDark ? '#000000' : '#F2F2F7';
  }

  private dividerColor(): string {
    return this.isDark ? 'rgba(255,255,255,0.10)' : 'rgba(16,19,24,0.08)';
  }

  private chipBg(selected: boolean): string {
    if (selected) {
      return this.isDark ? 'rgba(76,108,224,0.24)' : 'rgba(76,108,224,0.12)';
    }
    return this.isDark ? 'rgba(255,255,255,0.06)' : 'rgba(16,19,24,0.04)';
  }

  private chipBorder(selected: boolean): string {
    return selected ? 'rgba(76,108,224,0.55)' : this.dividerColor();
  }

  private innerFill(): string {
    return this.isDark ? 'rgba(255,255,255,0.08)' : 'rgba(16,19,24,0.05)';
  }

  private faintColor(): string {
    return this.isDark ? 'rgba(241,244,250,0.40)' : 'rgba(16,19,24,0.40)';
  }

  aboutToAppear(): void {
    const prefs: PreferencesStore = PreferencesStore.get();
    this.syncTunnelTiles();
    // 玻璃材质档位：把落盘值灌回 AppStorage（所有 HdsGlassSurface 一起生效）
    ensureGlassLevel();
    // 模型菜单弹出方式：落盘值灌回 AppStorage
    ensureMenuKeepKeyboard();
    this.fontSize = prefs.getString('contentFontSize', '标准');
    this.haptics = this.normalizeHaptics(prefs.getString('hapticsLevel', 'medium'));
    const storedMode: string = WorkStepPresentation.ensureDefaultMode(prefs);
    const storedTiming: string = WorkStepPresentation.normalizeTiming(prefs.getString(WorkStepPresentation.TIMING_KEY, 'completion'));
    AppStorage.setOrCreate<string>('workStepMode', storedMode);
    AppStorage.setOrCreate<string>('workStepTiming', storedTiming);
    this.workStepMode = storedMode;
    this.workStepTiming = storedTiming;
    this.syncWorkStepLabels();
    this.textFont = prefs.getString('fontFamilyText', '');
    this.codeFont = prefs.getString('fontFamilyCode', '');
    this.terminalFont = prefs.getString('fontFamilyTerminal', '');
    this.codeSize = prefs.getString('codeFontSize', '');
    this.terminalSize = prefs.getString('terminalFontSize', '');

    this.settingsGlassEnabled = prefs.getBoolean('settingsGlassEnabled', true);
    this.sessionGlassEnabled = prefs.getBoolean('sessionGlassEnabled', true);
    this.bottomSheetGlassEnabled = prefs.getBoolean('bottomSheetGlassEnabled', true);
    this.homeAnimationEnabled = prefs.getBoolean('homeAnimationEnabled', true);
    this.botBgTheme = prefs.getString('botBgTheme', BOT_BG_DEFAULT);
    AppStorage.setOrCreate<string>('botBgTheme', this.botBgTheme);
    this.voiceInputEnabled = prefs.getBoolean('voiceInputEnabled', true);
    this.holdingHandEnabled = prefs.getBoolean('holdingHandEnabled', true);
    this.webRtcTransportEnabled = prefs.getBoolean('webRtcTransportEnabled', true);
    this.aiContentLabelEnabled = prefs.getBoolean('aiContentLabelEnabled', true);
    this.showAccountCard = prefs.getBoolean('showAccountCard', false);
    this.capsuleDefaultExpanded = prefs.getBoolean('capsuleDefaultExpanded', false);
    this.capsuleAlwaysVisible = prefs.getBoolean('capsuleAlwaysVisible', true);
    this.convHeaderCapsule = prefs.getBoolean('convHeaderCapsule', true);
    this.convHeaderBackRight = prefs.getBoolean('convHeaderBackRight', false);
    this.notifyEnabled = prefs.getBoolean('notifyEnabled', false);
    this.clawbotBridgeEnabled = prefs.getBoolean('clawbotBridgeEnabled', false);
    this.deepseekImportEnabled = prefs.getBoolean('deepseekImportEnabled', false);
    if (AppStorage.get<string>('clawbotStatusSummary') === undefined) {
      AppStorage.setOrCreate<string>('clawbotStatusSummary', '未读取');
    }
    this.appLanguage = prefs.getString('appLanguage', 'system');
    const storedAppearance: string = prefs.getString('appearanceMode', '');
    if (storedAppearance.length > 0) {
      this.appearanceMode = storedAppearance;
    } else {
      this.appearanceMode = this.themeMode === 'light' ? 'light' : (this.themeMode === 'dark' ? 'dark' : 'auto');
    }
    this.statusAppearance = prefs.getString('statusAppearance', 'original');
    this.procIconStyle = prefs.getString('procIconStyle', 'default');
    this.glassStylePreset = prefs.getString('glassStylePreset', 'glass-default');
    this.nativeStylePreset = prefs.getString('nativeStylePreset', 'default');
    this.cardStylePreset = prefs.getString('cardStylePreset', 'float');
    this.appVersion = this.readAppVersion();
    try {
      this.getUIContext().setKeyboardAvoidMode(KeyboardAvoidMode.NONE);
    } catch (ignored) {
    }
  }

  /**
   * 从二级页返回时刷新所有卡片右侧的值。
   * 二级页保存后父页不会自动重渲染，这里统一按偏好重读一遍（与「工作步骤展示」
   * 独立订阅 AppStorage 的做法等价，但覆盖全部行）。
   */
  private refreshPrefs(): void {
    const prefs: PreferencesStore = PreferencesStore.get();
    this.fontSize = prefs.getString('contentFontSize', this.fontSize);
    this.haptics = this.normalizeHaptics(prefs.getString('hapticsLevel', this.haptics));
    const storedMode: string = WorkStepPresentation.ensureDefaultMode(prefs);
    const storedTiming: string = WorkStepPresentation.normalizeTiming(prefs.getString(WorkStepPresentation.TIMING_KEY, this.workStepTiming));
    AppStorage.setOrCreate<string>('workStepMode', storedMode);
    AppStorage.setOrCreate<string>('workStepTiming', storedTiming);
    this.workStepMode = storedMode;
    this.workStepTiming = storedTiming;
    this.textFont = prefs.getString('fontFamilyText', this.textFont);
    this.codeFont = prefs.getString('fontFamilyCode', this.codeFont);
    this.terminalFont = prefs.getString('fontFamilyTerminal', this.terminalFont);
    this.codeSize = prefs.getString('codeFontSize', this.codeSize);
    this.terminalSize = prefs.getString('terminalFontSize', this.terminalSize);
    this.settingsGlassEnabled = prefs.getBoolean('settingsGlassEnabled', this.settingsGlassEnabled);
    this.sessionGlassEnabled = prefs.getBoolean('sessionGlassEnabled', this.sessionGlassEnabled);
    this.bottomSheetGlassEnabled = prefs.getBoolean('bottomSheetGlassEnabled', this.bottomSheetGlassEnabled);
    this.homeAnimationEnabled = prefs.getBoolean('homeAnimationEnabled', this.homeAnimationEnabled);
    this.voiceInputEnabled = prefs.getBoolean('voiceInputEnabled', this.voiceInputEnabled);
    this.holdingHandEnabled = prefs.getBoolean('holdingHandEnabled', this.holdingHandEnabled);
    this.webRtcTransportEnabled = prefs.getBoolean('webRtcTransportEnabled', this.webRtcTransportEnabled);
    this.aiContentLabelEnabled = prefs.getBoolean('aiContentLabelEnabled', this.aiContentLabelEnabled);
    this.capsuleDefaultExpanded = prefs.getBoolean('capsuleDefaultExpanded', this.capsuleDefaultExpanded);
    this.capsuleAlwaysVisible = prefs.getBoolean('capsuleAlwaysVisible', this.capsuleAlwaysVisible);
    this.convHeaderCapsule = prefs.getBoolean('convHeaderCapsule', this.convHeaderCapsule);
    this.convHeaderBackRight = prefs.getBoolean('convHeaderBackRight', this.convHeaderBackRight);
    this.notifyEnabled = prefs.getBoolean('notifyEnabled', this.notifyEnabled);
    this.clawbotBridgeEnabled = prefs.getBoolean('clawbotBridgeEnabled', this.clawbotBridgeEnabled);
    this.appLanguage = prefs.getString('appLanguage', this.appLanguage);
    const storedAppearance: string = prefs.getString('appearanceMode', '');
    if (storedAppearance.length > 0) {
      this.appearanceMode = storedAppearance;
    }
    this.statusAppearance = prefs.getString('statusAppearance', this.statusAppearance);
    this.procIconStyle = prefs.getString('procIconStyle', this.procIconStyle);
    this.glassStylePreset = prefs.getString('glassStylePreset', this.glassStylePreset);
    this.nativeStylePreset = prefs.getString('nativeStylePreset', this.nativeStylePreset);
    this.cardStylePreset = prefs.getString('cardStylePreset', this.cardStylePreset);
  }

  /** 兼容旧版按中文保存的震动档位，统一成小程序档位 id。 */
  private normalizeHaptics(value: string): string {
    if (value === '关闭' || value === 'off') {
      return 'off';
    }
    if (value === '轻' || value === 'light') {
      return 'light';
    }
    if (value === '强' || value === 'heavy') {
      return 'heavy';
    }
    return 'medium';
  }

  private readAppVersion(): string {
    try {
      const info = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      return info.versionName.length > 0 ? info.versionName : '1.0.2';
    } catch (err) {
      return '1.0.2';
    }
  }

  // ── 分组标题 / 行 / 分隔线：沿用页面既有风格 ──

  /**
   * 同步两张内嵌隧道卡片的状态。
   * 开关来自偏好（详情页启停直接落盘），阶段来自 AppStorage（隧道 store 轮询发布）。
   */
  private syncTunnelTiles(): void {
    const prefs: PreferencesStore = PreferencesStore.get();
    this.tailscaleEnabled = prefs.getBoolean('tailscaleEnabled', false);
    this.easyTierEnabled = prefs.getBoolean('easytierEnabled', false);
    const tsStage: string = AppStorage.get<string>('tailscaleStage') ?? '';
    if (tsStage.length > 0) {
      this.tailscaleStage = tsStage;
    }
    const etStage: string = AppStorage.get<string>('easyTierStage') ?? '';
    if (etStage.length > 0) {
      this.easyTierStage = etStage;
    }
    Logger.info('[SETTINGS] tunnel tiles ts=' + this.tailscaleEnabled.toString() + '/' + this.tailscaleStage
      + ' et=' + this.easyTierEnabled.toString() + '/' + this.easyTierStage);
  }

  /** Tailscale 内嵌隧道概况（对齐会话设置里的同一套口径） */
  private tailscaleSummary(): string {
    if (!this.tailscaleEnabled) {
      return '未启用';
    }
    const stage: string = this.tailscaleStage;
    if (stage === 'ready') {
      return '已连接';
    }
    if (stage === 'needsLogin') {
      return '需要登录';
    }
    if (stage === 'failed') {
      return '连接失败';
    }
    if (stage === 'starting' || stage === 'waitingRoutes') {
      return '连接中';
    }
    return '已启用';
  }

  /** EasyTier 内嵌节点概况 */
  private easyTierSummary(): string {
    if (!this.easyTierEnabled) {
      return '未启用';
    }
    const stage: string = this.easyTierStage;
    if (stage === 'ready') {
      return '已连接';
    }
    if (stage === 'failed') {
      return '启动失败';
    }
    if (stage === 'starting') {
      return '启动中';
    }
    return '已启用';
  }

  private networkBearerLabel(): string {
    const bearer: string = this.networkBearer;
    if (bearer === 'wifi') {
      return 'Wi-Fi';
    }
    if (bearer === 'cellular') {
      return '蜂窝数据';
    }
    if (bearer === 'other') {
      return '其他网络';
    }
    return '—';
  }

  private endpointKindLabel(): string {
    if (this.connection !== 'connected') {
      return '未连接';
    }
    if (this.endpointKind === 'local') {
      return '局域网直连';
    }
    if (this.endpointKind === 'public') {
      return '公网直连';
    }
    return '—';
  }

  private activeEndpointLabel(): string {
    return this.activeEndpoint.length > 0 ? this.activeEndpoint : '—';
  }

  /** 网关地址行：点击复制完整地址（菜单在窄屏上会截断长 wss 地址） */
  private copyActiveEndpoint(): void {
    const url: string = this.activeEndpointLabel();
    if (url.length === 0 || url === '—') {
      this.hint = '当前还没有网关地址';
      return;
    }
    try {
      const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, url);
      pasteboard.getSystemPasteboard().setData(data).then(() => {
        this.hint = '网关地址已复制';
      }).catch(() => {
        this.hint = '复制失败';
      });
    } catch (err) {
      this.hint = '复制失败';
    }
  }

  /** 网络信息块：上标签下面值，等宽两列 */
  @Builder
  netInfoTile(label: string, value: string) {
    Column({ space: 4 }) {
      Text(label)
        .fontSize(11.5)
        .fontColor(this.faintColor())
        .width('100%')
      Text(value)
        .fontSize(15)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.textColor())
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')
    }
    .alignItems(HorizontalAlign.Start)
    .layoutWeight(1)
    .padding({ left: 12, right: 12, top: 10, bottom: 10 })
    .borderRadius(10)
    .backgroundColor(this.innerFill())
  }

  /** 连接方式块：点击在 公网 / Tailscale / EasyTier 之间切换，网关地址随之更新 */
  @Builder
  routeTile() {
    Column({ space: 4 }) {
      Row() {
        Text('连接方式')
          .fontSize(11.5)
          .fontColor(this.faintColor())
        Blank()
        Text('切换').fontSize(10.5).fontColor(this.faintColor())
      }
      .width('100%')
      Row({ space: 4 }) {
        Text(this.routeLabel())
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.textColor())
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
        Text('⇅').fontSize(13).fontColor(this.subColor())
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
    }
    .alignItems(HorizontalAlign.Start)
    .layoutWeight(1)
    .padding({ left: 12, right: 10, top: 10, bottom: 10 })
    .borderRadius(10)
    .backgroundColor(this.innerFill())
    .bindMenu(this.routeMenuItems())
  }

  /**
   * 实际在走的链路：优先读网关发布的 connectionRoute（含 tailnet / EasyTier 判定），
   * 旧版本或刚断开时回落到 transport 标记 / endpointKind。
   */
  private actualRoute(): string {
    if (this.connectionRoute.length > 0) {
      return this.connectionRoute;
    }
    if (this.transportKind === 'relay') {
      return 'public';
    }
    if (this.transportEasyTier) {
      return 'easytier';
    }
    if (this.transportTailnet) {
      return 'tailscale';
    }
    if (this.endpointKind === 'local') {
      return 'lan';
    }
    return this.endpointKind === 'public' ? 'public' : '';
  }

  /** 链路 key → 显示名（连接方式块与状态标签共用同一套文案） */
  private routeDisplayName(kind: string): string {
    if (kind === 'auto') {
      return '自动';
    }
    if (kind === 'lan') {
      return '局域网';
    }
    if (kind === 'tailscale') {
      return 'Tailscale';
    }
    if (kind === 'easytier') {
      return 'EasyTier';
    }
    if (kind === 'cloudflare') {
      return 'Cloudflare';
    }
    if (kind === 'public') {
      if (this.preferredRoute === 'cloudflare') {
        return 'Cloudflare';
      }
      return '公网';
    }
    return '—';
  }

  /** 「连接方式」块：连上时显示实际链路，未连上时显示用户首选（都没有就显示 —） */
  private routeLabel(): string {
    const actual: string = this.actualRoute();
    if (this.connection === 'connected' && actual.length > 0) {
      return this.routeDisplayName(actual);
    }
    if (this.preferredRoute.length > 0) {
      return this.routeDisplayName(this.preferredRoute);
    }
    return this.routeDisplayName(actual);
  }

  private routeMenuItems(): MenuElement[] {
    const items: MenuElement[] = [];
    // 「自动」必须在这里：否则用户一旦指定了某条线路，就没有入口再切回自动选路。
    // 顺序与切换主机弹窗的连接方式列表一致（自动在最前）。
    items.push({
      value: '自动',
      action: () => {
        this.routeHint = '';
        const ok: boolean = GatewayClient.get().autoRouteNow();
        if (!ok) {
          this.routeHint = '自动选路暂时没有可用线路，仍在后台重试';
        }
      }
    } as MenuElement);
    const routes: string[] = ['lan', 'public', 'cloudflare', 'tailscale', 'easytier'];
    const labels: string[] = ['局域网', '公网', 'Cloudflare', 'Tailscale', 'EasyTier'];
    // 与切换主机弹窗同口径：只列这台主机真的有端点的线路；
    // Tailscale / EasyTier 还要手机侧开关打开。
    const avail: string[] = GatewayClient.get().availableRoutes();
    for (let index = 0; index < routes.length; index++) {
      const route: string = routes[index];
      const label: string = labels[index];
      if (avail.indexOf(route) < 0) {
        continue;
      }
      if (route === 'tailscale' && !this.tailscaleEnabled) {
        continue;
      }
      if (route === 'easytier' && !this.easyTierEnabled) {
        continue;
      }
      items.push({
        value: label,
        action: () => {
          this.routeHint = '';
          let switched: boolean = false;
          try {
            switched = GatewayClient.get().forceRoute(route);
          } catch (routeErr) {
            switched = false;
          }
          // 没找到可用端点时不改「首选」，界面继续显示当前真实链路
          if (!switched) {
            this.routeHint = '当前没有可用的' + label + '端点';
          }
        }
      } as MenuElement);
    }
    return items;
  }

  /** 内嵌隧道块：动态标记 + 名称 + 状态文案（已连接绿、未启用灰） */
  @Builder
  embeddedTile(name: string, kind: string, mark: string, status: string, online: boolean, onTap: () => void) {
    Column({ space: 6 }) {
      Row({ space: 7 }) {
        // 标记与首页主机胶囊同款动效：Tailscale 九点闪动 / EasyTier 三角扫描
        if (mark === 'tailscale') {
          TailscaleMarkView({
            connected: online,
            tint: this.textColor(),
            markSize: 17
          })
        } else {
          EasyTierMarkView({
            connected: online,
            engineEnabled: this.easyTierEnabled,
            // 只要没连上就动（含「未启用」）：静态图标看不出这是一个可用的隧道能力
            animateAlways: true,
            tint: this.textColor(),
            markSize: 17
          })
        }
        Text(name)
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.textColor())
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
        Text(kind)
          .fontSize(11)
          .fontColor(this.faintColor())
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      Row({ space: 5 }) {
        Circle({ width: 6, height: 6 })
          .fill(online ? '#34C759' : this.faintColor())
        Text(status)
          .fontSize(12)
          .fontColor(online ? '#2E9E4F' : this.subColor())
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Blank()
        Text('›').fontSize(15).fontColor(this.subColor())
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
    }
    .alignItems(HorizontalAlign.Start)
    .layoutWeight(1)
    .padding({ left: 12, right: 10, top: 10, bottom: 10 })
    .borderRadius(10)
    .backgroundColor(this.innerFill())
    .onClick(onTap)
  }

  /** 网关地址文字色：连上跟随正文色，未连接用次要色 */
  private activeEndpointColor(): string {
    return this.connection === 'connected' ? this.textColor() : this.subColor();
  }

  /** 值行（右侧纯文字，不带 ›） */
  @Builder
  valueRow(label: string, value: string, onTap: () => void) {
    Row() {
      Text(label).fontSize(16).fontColor(this.textColor())
      Blank()
      Row({ space: 6 }) {
        Text(value)
          .fontSize(15)
          .fontColor(this.subColor())
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .constraintSize({ maxWidth: 200 })
        Text('›').fontSize(18).fontColor(this.subColor())
      }
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .constraintSize({ minHeight: 44 })
    .padding({ left: 16, right: 16, top: 13, bottom: 13 })
    .onClick(onTap)
  }

  @Builder
  groupTitle(title: string, hint: string = '') {
    Row({ space: 2 }) {
      Text(title)
        .fontSize(13)
        .fontColor(this.subColor())
      if (hint.length > 0) {
        this.infoHint('group:' + title, hint)
      }
    }
    .width('100%')
    .justifyContent(FlexAlign.Start)
    .alignItems(VerticalAlign.Center)
    .padding({ left: 16, right: 16, top: 18, bottom: 7 })
  }

  /** 说明弹窗：系统菜单（与 Tailscale 页 ⓘ 同款），锚定在 ⓘ 上 */
  @Builder
  hintMenuBuilder() {
    Column({ space: 6 }) {
      Text('说明')
        .fontSize(13)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.textColor())
      Text(this.hintText)
        .fontSize(13)
        .lineHeight(20)
        .fontColor(this.textColor())
    }
    .width(280)
    .padding(14)
  }

  /** 行内提示按钮：ⓘ + 系统菜单（替代行内灰色说明文字） */
  @Builder
  infoHint(key: string, desc: string) {
    Text('ⓘ')
      .fontSize(12)
      .fontColor(this.subColor())
      .padding({ left: 4, right: 2, top: 2, bottom: 2 })
      .bindMenu(this.hintMenuOpen === key, this.hintMenuBuilder(), {
        outlineColor: this.dividerColor(),
        outlineWidth: 1,
        onWillDisappear: () => {
          this.hintMenuOpen = '';
        },
        onDisappear: () => {
          this.hintMenuOpen = '';
        },
        onDidDisappear: () => {
          this.hintMenuOpen = '';
        }
      })
      .onClick(() => {
        this.hintText = desc;
        this.hintMenuOpen = this.hintMenuOpen === key ? '' : key;
      })
  }

  /** 值 / 箭头行（对齐小程序 card-row） */
  @Builder
  row(label: string, value: string, chevron: boolean, onTap: () => void) {
    Row() {
      Text(label).fontSize(16).fontColor(this.textColor())
      Blank()
      Row({ space: 6 }) {
        Text(value)
          .fontSize(15)
          .fontColor(this.subColor())
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .constraintSize({ maxWidth: 200 })
        if (chevron) {
          Text('›').fontSize(18).fontColor(this.subColor())
        }
      }
    }
    .width('100%')
    .constraintSize({ minHeight: 44 })
    .padding({ left: 16, right: 16, top: 15, bottom: 15 })
    .onClick(onTap)
  }

  /** 值行：右侧用 PrefValueText 独立订阅，选择后立即刷新 */
  @Builder
  rowPref(label: string, kind: string, onTap: () => void) {
    Row() {
      Text(label).fontSize(16).fontColor(this.textColor())
      Blank()
      Row({ space: 6 }) {
        PrefValueText({ kind: kind, textColor: this.subColor() })
        Text('›').fontSize(18).fontColor(this.subColor())
      }
    }
    .width('100%')
    .constraintSize({ minHeight: 44 })
    .padding({ left: 16, right: 16, top: 15, bottom: 15 })
    .onClick(onTap)
  }

  /** 标题 + 说明 + 独立订阅值 */
  @Builder
  rowDescPref(label: string, desc: string, kind: string, onTap: () => void) {
    Row() {
      Row({ space: 2 }) {
        Text(label).fontSize(16).fontColor(this.textColor())
        if (desc.length > 0) {
          this.infoHint(label, desc)
        }
      }
      .alignItems(VerticalAlign.Center)
      .layoutWeight(1)

      Row({ space: 6 }) {
        PrefValueText({ kind: kind, textColor: this.subColor() })
        Text('›').fontSize(18).fontColor(this.subColor())
      }
    }
    .width('100%')
    .constraintSize({ minHeight: 44 })
    .padding({ left: 16, right: 16, top: 13, bottom: 13 })
    .onClick(onTap)
  }

  /** 工作步骤档位行：值文案用独立组件渲染，保证选择后立即刷新 */
  @Builder
  rowWorkStep(label: string, desc: string, kind: string, onTap: () => void) {
    Row() {
      Row({ space: 2 }) {
        Text(label).fontSize(16).fontColor(this.textColor())
        if (desc.length > 0) {
          this.infoHint(label, desc)
        }
      }
      .alignItems(VerticalAlign.Center)
      .layoutWeight(1)

      Row({ space: 6 }) {
        WorkStepValueText({ kind: kind, textColor: this.subColor() })
        Text('›').fontSize(18).fontColor(this.subColor())
      }
    }
    .width('100%')
    .constraintSize({ minHeight: 44 })
    .padding({ left: 16, right: 16, top: 13, bottom: 13 })
    .onClick(onTap)
  }

  /** 标题 + 说明 + 值 / 箭头行 */
  @Builder
  rowDesc(label: string, desc: string, value: string, chevron: boolean, onTap: () => void) {
    Row() {
      Row({ space: 2 }) {
        Text(label).fontSize(16).fontColor(this.textColor())
        if (desc.length > 0) {
          this.infoHint(label, desc)
        }
      }
      .alignItems(VerticalAlign.Center)
      .layoutWeight(1)

      Row({ space: 6 }) {
        Text(value)
          .fontSize(15)
          .fontColor(this.subColor())
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .constraintSize({ maxWidth: 200 })
        if (chevron) {
          Text('›').fontSize(18).fontColor(this.subColor())
        }
      }
    }
    .width('100%')
    .constraintSize({ minHeight: 44 })
    .padding({ left: 16, right: 16, top: 13, bottom: 13 })
    .onClick(onTap)
  }

  /** 开关行（系统 Toggle，开启色 #2E6BE6） */
  @Builder
  toggleRow(label: string, desc: string, isOn: boolean, onChanged: (value: boolean) => void) {
    Row() {
      Row({ space: 2 }) {
        Text(label).fontSize(16).fontColor(this.textColor())
        if (desc.length > 0) {
          this.infoHint(label, desc)
        }
      }
      .alignItems(VerticalAlign.Center)
      .layoutWeight(1)

      Toggle({ type: ToggleType.Switch, isOn: isOn })
        .selectedColor('#2E6BE6')
        .onChange((value: boolean) => {
          onChanged(value);
        })
    }
    .width('100%')
    .constraintSize({ minHeight: 44 })
    .padding({ left: 16, right: 16, top: 12, bottom: 12 })
  }

  /**
   * 子设置行：嵌在父开关下面。
   * 样式：左侧 2vp 引导线（缩进 24，从属感）+ 标题比父项小一号（15）+ 描述小一号（12）+ 开关略缩；
   * 与父行之间用同款 divider 分隔，不额外加背景，保持设置页整体干净。
   */
  @Builder
  subToggleRow(label: string, desc: string, isOn: boolean, onChanged: (value: boolean) => void) {
    Row() {
      Column()
        .width(2)
        .height(30)
        .borderRadius(1)
        .backgroundColor(this.isDark ? 'rgba(255,255,255,0.14)' : 'rgba(16,19,24,0.10)')
        .margin({ left: 24, right: 12 })
      Row({ space: 2 }) {
        Text(label).fontSize(15).fontColor(this.textColor())
        if (desc.length > 0) {
          this.infoHint(label, desc)
        }
      }
      .alignItems(VerticalAlign.Center)
      .layoutWeight(1)

      Toggle({ type: ToggleType.Switch, isOn: isOn })
        .selectedColor('#2E6BE6')
        .scale({ x: 0.9, y: 0.9 })
        .onChange((value: boolean) => {
          onChanged(value);
        })
    }
    .width('100%')
    .constraintSize({ minHeight: 44 })
    .padding({ left: 0, right: 16, top: 10, bottom: 12 })
  }

  /** 子操作行：与「胶囊收起」同款缩进 + 左侧 2vp 引导线，用于父开关下的二级入口 */
  @Builder
  subActionRow(label: string, desc: string, descColor: string, onTap: () => void) {
    Row() {
      Column()
        .width(2)
        .height(30)
        .borderRadius(1)
        .backgroundColor(this.isDark ? 'rgba(255,255,255,0.14)' : 'rgba(16,19,24,0.10)')
        .margin({ left: 24, right: 12 })
      Row({ space: 2 }) {
        Text(label).fontSize(15).fontColor(this.textColor())
        if (desc.length > 0) {
          this.infoHint('sub:' + label, desc)
        }
      }
      .alignItems(VerticalAlign.Center)
      .layoutWeight(1)
      Text('›')
        .fontSize(16)
        .fontColor(this.subColor())
        .margin({ left: 8 })
    }
    .width('100%')
    .constraintSize({ minHeight: 44 })
    .padding({ left: 0, right: 16, top: 10, bottom: 12 })
    .onClick(onTap)
  }

  @Builder
  divider() {
    Divider().color(this.dividerColor()).strokeWidth(1).margin({ left: 16, right: 16 })
  }

  @Builder
  chip(label: string, selected: boolean, onTap: () => void) {
    Text(label)
      .fontSize(14)
      .fontWeight(selected ? FontWeight.Medium : FontWeight.Normal)
      .fontColor(selected ? '#2E6BE6' : this.textColor())
      .padding({ left: 16, right: 16, top: 8, bottom: 8 })
      .borderRadius(999)
      .backgroundColor(this.chipBg(selected))
      .border({ width: 1, color: this.chipBorder(selected) })
      .onClick(onTap)
  }

  @Builder
  fontRow(label: string, hint: string, value: string, role: string) {
    Row() {
      Column({ space: 3 }) {
        Text(label).fontSize(16).fontColor(this.textColor())
        Text(hint).fontSize(12).fontColor(this.subColor())
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      TextInput({ text: value, placeholder: '默认' })
        .caretStyle({ width: 1 })
        .width(120)
        .height(34)
        .fontSize(12)
        .fontColor(this.textColor())
        .placeholderColor(this.subColor())
        .backgroundColor(this.isDark ? 'rgba(255,255,255,0.08)' : 'rgba(16,19,24,0.05)')
        .borderRadius(8)
        .onChange((v: string) => {
          if (role === 'text') {
            this.textFont = v;
            PreferencesStore.get().putString('fontFamilyText', v);
          } else if (role === 'code') {
            this.codeFont = v;
            PreferencesStore.get().putString('fontFamilyCode', v);
          } else if (role === 'terminal') {
            this.terminalFont = v;
            PreferencesStore.get().putString('fontFamilyTerminal', v);
          } else if (role === 'codeSize') {
            this.codeSize = v;
            PreferencesStore.get().putString('codeFontSize', v);
          } else {
            this.terminalSize = v;
            PreferencesStore.get().putString('terminalFontSize', v);
          }
        })
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 12, bottom: 12 })
  }

  // ── 选项数据（与小程序同名选项）──

  private optionIdsOf(kind: string): string[] {
    if (kind === 'appearance') {
      return ['auto', 'light', 'dark'];
    }
    if (kind === 'status') {
      return ['dsh', 'classic', 'neon', 'terminal', 'candy', 'glitch', 'original'];
    }
    if (kind === 'procion') {
      return ['default', 'spin-ring', 'terra', 'morph', 'grid', 'orbit', 'ripple', 'wave', 'pulse-ring', 'breathe-bars', 'spin-square', 'typing-dots', 'scan-line'];
    }
    if (kind === 'language') {
      return ['system', 'zh', 'en'];
    }
    if (kind === 'mode') {
      const ids: string[] = [];
      for (const option of WorkStepPresentation.modes()) {
        ids.push(option.id);
      }
      return ids;
    }
    if (kind === 'timing') {
      const ids: string[] = [];
      for (const option of WorkStepPresentation.timings()) {
        ids.push(option.id);
      }
      return ids;
    }
    if (kind === 'haptics') {
      return ['off', 'light', 'medium', 'heavy'];
    }
    if (kind === 'glass') {
      return ['glass-default', 'glass-clear', 'glass-frosted', 'glass-dark'];
    }
    if (kind === 'native') {
      return ['default', 'dim', 'darker', 'bright', 'brightest'];
    }
    if (kind === 'card') {
      return ['float', 'plain', 'compact'];
    }
    if (kind === 'botbg') {
      const ids: string[] = [];
      for (const palette of BOT_PALETTES) {
        ids.push(palette.id);
      }
      return ids;
    }
    return [];
  }

  private optionLabelsOf(kind: string): string[] {
    if (kind === 'appearance') {
      return ['跟随系统', '浅色', '深色'];
    }
    if (kind === 'status') {
      return ['DSH 默认', '经典流光', '霓虹', '终端', '糖果', '故障', '简约'];
    }
    if (kind === 'procion') {
      return ['默认', '旋转圆环', '思考球', '变形方', '点阵', '轨道', '波纹', '声波', '脉冲环', '呼吸条', '旋方', '打字点', '扫描线'];
    }
    if (kind === 'language') {
      return ['跟随系统', '简体中文', 'English'];
    }
    if (kind === 'mode') {
      const labels: string[] = [];
      for (const option of WorkStepPresentation.modes()) {
        labels.push(option.label);
      }
      return labels;
    }
    if (kind === 'timing') {
      const labels: string[] = [];
      for (const option of WorkStepPresentation.timings()) {
        labels.push(option.label);
      }
      return labels;
    }
    if (kind === 'haptics') {
      return ['关闭', '轻', '中', '重'];
    }
    if (kind === 'glass') {
      return ['默认玻璃', '通透玻璃', '磨砂玻璃', '深色玻璃'];
    }
    if (kind === 'native') {
      return ['默认', '偏暗', '更暗', '偏亮', '最亮'];
    }
    if (kind === 'card') {
      return ['悬浮卡片', '平面卡片', '紧凑卡片'];
    }
    if (kind === 'botbg') {
      const labels: string[] = [];
      for (const palette of BOT_PALETTES) {
        labels.push(palette.name);
      }
      return labels;
    }
    return [];
  }

  /** 「Bot 背景配色」行的说明文案：名称 + 一句风格提示 */
  private botBgLabel(): string {
    for (const palette of BOT_PALETTES) {
      if (palette.id === this.botBgTheme) {
        return palette.name + ' · ' + palette.hint;
      }
    }
    return '';
  }

  /** 当前连接主机的类型：'server' | 'desktop'（读活动主机档案的 deviceKind） */
  private currentHostKind(): string {
    try {
      const activeId: string = CredentialStore.get().activeGatewayId();
      for (const saved of CredentialStore.get().list()) {
        if (saved.id === activeId) {
          const kind: string = saved.deviceKind !== undefined ? saved.deviceKind : '';
          return kind === 'server' || kind === 'server.rack' ? 'server' : 'desktop';
        }
      }
    } catch (err) {
      return 'desktop';
    }
    return 'desktop';
  }

  /** 沉浸光感能力判断（旧系统降级） */
  private immersiveSupported(): boolean {
    try {
      return uiMaterial.isImmersiveMaterialSupported();
    } catch (err) {
      return false;
    }
  }

  /** 半模态弹窗材质：浅色=奶白玻璃、深色=通透深玻璃（系统按算力自动降级） */
  private hostSheetMaterial(): uiMaterial.Material | undefined {
    if (!this.immersiveSupported()) {
      return undefined;
    }
    return new uiMaterial.ImmersiveMaterial({
      style: uiMaterial.ImmersiveStyle.THICK,
      materialColor: this.isDark ? 'rgba(255,255,255,0.02)' : 'rgba(255,255,255,0.34)',
      colorInvert: true,
      applyShadow: true
    });
  }

  /** 节点管理底部弹窗内容 */
  @Builder
  nodeManageSheetContent() {
    NodeManageSheet({
      onClose: () => {
        this.nodeSheetOpen = false;
      },
      onAddNode: () => {
        // 先收起弹窗，等动画结束再推「添加节点」二级页
        this.nodeSheetOpen = false;
        setTimeout(() => {
          this.pageStack.pushPathByName('add-node', null);
        }, 280);
      }
    })
  }

  private labelOf(kind: string, id: string): string {
    const ids: string[] = this.optionIdsOf(kind);
    const labels: string[] = this.optionLabelsOf(kind);
    for (let i = 0; i < ids.length; i++) {
      if (ids[i] === id) {
        return labels[i];
      }
    }
    return labels.length > 0 ? labels[0] : '';
  }

  private currentOptionId(): string {
    const kind: string = this.pickerKind;
    if (kind === 'appearance') {
      return this.appearanceMode;
    }
    if (kind === 'status') {
      return this.statusAppearance;
    }
    if (kind === 'procion') {
      return this.procIconStyle;
    }
    if (kind === 'language') {
      return this.appLanguage;
    }
    if (kind === 'mode') {
      return this.workStepMode;
    }
    if (kind === 'timing') {
      return this.workStepTiming;
    }
    if (kind === 'haptics') {
      return this.haptics;
    }
    if (kind === 'glass') {
      return this.glassStylePreset;
    }
    if (kind === 'native') {
      return this.nativeStylePreset;
    }
    if (kind === 'card') {
      return this.cardStylePreset;
    }
    if (kind === 'botbg') {
      return this.botBgTheme;
    }
    return '';
  }

  private optionIds(): string[] {
    return this.optionIdsOf(this.pickerKind);
  }

  private optionLabels(): string[] {
    return this.optionLabelsOf(this.pickerKind);
  }

  private pickerTitleFor(kind: string): string {
    if (kind === 'appearance') {
      return '外观';
    }
    if (kind === 'status') {
      return '对话状态条';
    }
    if (kind === 'procion') {
      return '执行图标';
    }
    if (kind === 'language') {
      return '语言';
    }
    if (kind === 'mode') {
      return '工作步骤展示';
    }
    if (kind === 'timing') {
      return '工作步骤收起时机';
    }
    if (kind === 'haptics') {
      return '震动反馈';
    }
    if (kind === 'botbg') {
      return 'Bot 背景配色';
    }
    if (kind === 'glass') {
      return '玻璃样式设置';
    }
    if (kind === 'native') {
      return '原生样式设置';
    }
    if (kind === 'card') {
      return '卡片样式设置';
    }
    return '';
  }

  private pickerSubtitleFor(kind: string): string {
    if (kind === 'appearance') {
      return '跟随系统';
    }
    if (kind === 'status') {
      return '对话页运行指示（尾迹+流光）的配色循环';
    }
    if (kind === 'procion') {
      return '选择执行图标动效';
    }
    if (kind === 'language') {
      return '选择界面语言';
    }
    if (kind === 'mode') {
      return '选择希望看到多少工具调用细节';
    }
    if (kind === 'timing') {
      return '选择何时自动收起工作步骤';
    }
    if (kind === 'haptics') {
      return '点击与滑动时的震动强度，全局生效。';
    }
    if (kind === 'glass') {
      return '调整设置页玻璃的透明度与模糊';
    }
    if (kind === 'native') {
      return '不使用玻璃时设置页的底色强度';
    }
    if (kind === 'card') {
      return '调整会话卡片的悬浮高度与圆角';
    }
    return '';
  }

  /** 二级页选择回调：应用选择并清空回传值 */
  private onPrefPickerChoice(): void {
    const raw: string = this.prefPickerChoice;
    if (raw.length === 0) {
      return;
    }
    this.prefPickerChoice = '';
    const sep: number = raw.indexOf('\u0001');
    if (sep <= 0) {
      return;
    }
    const kind: string = raw.substring(0, sep);
    const id: string = raw.substring(sep + 1);
    this.pickerKind = kind;
    this.applyOptionChoice(id);
  }

  /** 兜底消费二级页选择（@StorageLink 的 @Watch 在部分生命周期下可能不触发） */
  private consumePickerChoice(): void {
    const raw: string = AppStorage.get<string>('prefPickerChoice') ?? '';
    if (raw.length === 0) {
      return;
    }
    AppStorage.setOrCreate<string>('prefPickerChoice', '');
    const sep: number = raw.indexOf('\u0001');
    if (sep <= 0) {
      return;
    }
    const kind: string = raw.substring(0, sep);
    const id: string = raw.substring(sep + 1);
    this.pickerKind = kind;
    this.applyOptionChoice(id);
  }

  /** 打开设置项二级页（不再用页内弹层） */
  private openPicker(kind: string): void {
    this.closeSheets();
    this.pickerKind = kind;
    AppStorage.setOrCreate<string>('prefPickerKind', kind);
    AppStorage.setOrCreate<string>('prefPickerValue', this.currentOptionId());
    this.pageStack.pushPathByName('pref-picker', null);
  }

  private applyOptionChoice(id: string): void {
    const kind: string = this.pickerKind;
    Logger.info('[SETTINGS] apply kind=' + kind + ' id=' + id);
    if (kind === 'appearance') {
      this.appearanceMode = id;
      PreferencesStore.get().putString('appearanceMode', id);
      this.applyTheme(id === 'light' ? 'light' : (id === 'dark' ? 'dark' : 'system'));
    } else if (kind === 'status') {
      this.statusAppearance = id;
      PreferencesStore.get().putString('statusAppearance', id);
    } else if (kind === 'procion') {
      this.procIconStyle = id;
      PreferencesStore.get().putString('procIconStyle', id);
    } else if (kind === 'language') {
      this.appLanguage = id;
      PreferencesStore.get().putString('appLanguage', id);
    } else if (kind === 'mode') {
      Logger.info('MODE APPLY ' + id);
      this.workStepMode = WorkStepPresentation.normalizeMode(id);
      PreferencesStore.get().putString(WorkStepPresentation.MODE_KEY, this.workStepMode);
      AppStorage.setOrCreate<string>('workStepMode', this.workStepMode);
      this.workStepLabel = WorkStepPresentation.modeLabel(this.workStepMode);
    } else if (kind === 'timing') {
      this.workStepTiming = WorkStepPresentation.normalizeTiming(id);
      PreferencesStore.get().putString(WorkStepPresentation.TIMING_KEY, this.workStepTiming);
      AppStorage.setOrCreate<string>('workStepTiming', this.workStepTiming);
      this.workStepTimingLabel = WorkStepPresentation.timingLabel(this.workStepTiming);
    } else if (kind === 'haptics') {
      this.haptics = id;
      PreferencesStore.get().putString('hapticsLevel', id);
    } else if (kind === 'botbg') {
      this.botBgTheme = id;
      PreferencesStore.get().putString('botBgTheme', id);
      AppStorage.setOrCreate<string>('botBgTheme', id);
    } else if (kind === 'glass') {
      this.glassStylePreset = id;
      PreferencesStore.get().putString('glassStylePreset', id);
    } else if (kind === 'native') {
      this.nativeStylePreset = id;
      PreferencesStore.get().putString('nativeStylePreset', id);
    } else if (kind === 'card') {
      this.cardStylePreset = id;
      PreferencesStore.get().putString('cardStylePreset', id);
    }
    this.pickerOpen = false;
  }

  /** AppStorage 档位变化：持久化 + 重绘行（选择页直接写 AppStorage 时走这里） */
  onPageShow(): void {
    // 每次都重读偏好：二级页面（字号/字体/玻璃/语言/工作步骤…）改完返回立即同步
    this.refreshPrefs();
    this.syncWorkStepLabels();
    // 顺带刷新 ClawBot 接线状态：「微信 ClawBot 私聊接线」行右侧不该一直停在「未读取」
    this.probeClawbotStatus();
  }

  /**
   * 后台探测 ClawBot 接线状态（网关 clawbot-control status）。
   * 设置页打开时就能显示「运行中/已暂停/未绑定微信」，不必先进入 ClawBot 页再返回。
   */
  private probeClawbotStatus(): void {
    if (this.connection !== 'connected') {
      AppStorage.setOrCreate<string>('clawbotStatusSummary', '未连接');
      return;
    }
    GatewayClient.get().clawbotControl('status').then((frame: GatewayFrame) => {
      const value: Object | undefined = frame.value;
      if (value === null || typeof value !== 'object' || Array.isArray(value)) {
        AppStorage.setOrCreate<string>('clawbotStatusSummary', '未读取');
        return;
      }
      const rec = value as Record<string, Object>;
      const supported: boolean = rec['supported'] === true;
      if (!supported) {
        AppStorage.setOrCreate<string>('clawbotStatusSummary', '网关不支持');
        return;
      }
      const enabled: boolean = rec['enabled'] === true;
      const paired: boolean = rec['paired'] === true;
      AppStorage.setOrCreate<string>('clawbotStatusSummary',
        enabled ? '运行中' : (paired ? '已暂停' : '未绑定微信'));
    }).catch((ignored: Error) => {
      AppStorage.setOrCreate<string>('clawbotStatusSummary', '未读取');
    });
  }

  /**
   * 二级页写入后 prefPickerRevision 自增 → 这里立即消费选择并刷新行文案。
   * 不依赖 onShown / @Watch('onPrefPickerChoice')（NavDestination 嵌套时它们不一定触发），
   * 所以从二级页返回前，一级页卡片右侧文字就已经换成新值。
   */
  private onPickerRevision(): void {
    Logger.info('[SETTINGS] revision=' + this.prefPickerRevision.toString()
      + ' choice=' + (AppStorage.get<string>('prefPickerChoice') ?? ''));
    this.consumePickerChoice();
    this.refreshPrefs();
    this.syncWorkStepLabels();
  }

  private syncWorkStepLabels(): void {
    const modeLabel: string = WorkStepPresentation.modeLabel(this.workStepMode);
    const timingLabel: string = WorkStepPresentation.timingLabel(this.workStepTiming);
    Logger.info('[SETTINGS] sync labels mode=' + this.workStepMode + ' label=' + modeLabel + ' state=' + this.workStepLabel);
    if (this.workStepLabel !== modeLabel) {
      this.workStepLabel = modeLabel;
    }
    if (this.workStepTimingLabel !== timingLabel) {
      this.workStepTimingLabel = timingLabel;
    }
  }

  private onWorkStepStorage(): void {
    this.syncWorkStepLabels();
    PreferencesStore.get().putString(WorkStepPresentation.MODE_KEY, this.workStepMode);
    PreferencesStore.get().putString(WorkStepPresentation.TIMING_KEY, this.workStepTiming);
  }

  private closeSheets(): void {
    this.connectionSheetOpen = false;
    this.pickerOpen = false;
    this.fontSheetOpen = false;
    this.infoOpen = false;
  }

  private openInfo(title: string, text: string): void {
    this.closeSheets();
    this.infoTitle = title;
    this.infoText = text;
    this.infoOpen = true;
  }

  /** 打开「字号大小」二级页（原来这里是页内底部弹层） */
  private openFontSizePage(): void {
    this.closeSheets();
    this.pageStack.pushPathByName('font-size', null);
  }

  private openConnectionSheet(kind: string): void {
    this.closeSheets();
    this.connectionSheetKind = kind;
    this.connectionSheetOpen = true;
  }

  // ── 主题 / 字号 / 震动 ──

  private appearanceLabel(): string {
    return this.labelOf('appearance', this.appearanceMode);
  }

  private statusLabel(): string {
    return this.labelOf('status', this.statusAppearance);
  }

  private procIconLabel(): string {
    return this.labelOf('procion', this.procIconStyle);
  }

  private languageLabel(): string {
    return this.labelOf('language', this.appLanguage);
  }

  private hapticsLabel(): string {
    return this.labelOf('haptics', this.haptics);
  }

  /**
   * 切换深浅色：必须走 ThemeManager，它会在写 themeMode 的同时同步刷新
   * AppStorage 的 isDark。以前这里只写 themeMode，isDark 要等系统配色回调
   * 才会变，当前页面因此不会重绘——表现为「切换后颜色不变，退出重进才生效」。
   */
  private applyTheme(mode: string): void {
    this.themeMode = mode;
    ThemeManager.get().setMode(mode as ThemeMode);
  }

  private applyFontSize(value: string): void {
    this.fontSize = value;
    PreferencesStore.get().putString('contentFontSize', value);
    AppStorage.setOrCreate<string>('contentFontSize', value);
  }

  private testVibrate(): void {
    try {
      // 走全局触感：按当前「震动反馈」档位触发，关闭档位时不震
      Haptics.play();
      this.hint = '已触发震动';
    } catch (err) {
      this.hint = '当前设备不支持震动';
    }
  }

  // ── 存储空间 / 通知 ──

  private async sendTestNotification(): Promise<void> {
    Logger.info('notify test start');
    try {
      const context = getContext(this) as common.UIAbilityContext;
      const enabled: boolean = await NotificationService.ensureAuthorized(context);
      Logger.info('notify test authorized=' + enabled);
      if (!enabled) {
        this.notificationHint = '通知未启用：请在系统设置中允许 flukit 通知';
        this.prompt('通知权限未开启，请在系统设置 → 通知中允许 flukit');
        return;
      }
      await NotificationService.ensureHighSlot();
      const sent: boolean = await NotificationService.notifyTaskDone('test-session', '通知测试',
        '如果你看到这条系统通知，说明通知通道已接通；任务完成后会自动发送。');
      Logger.info('notify test sent=' + sent);
      // 5 秒后再发一条：方便用户切到后台验证「横幅」是否只在后台出现
      setTimeout(() => {
        NotificationService.notifyTaskDone('test-session-bg', '后台横幅测试',
          '这条是 5 秒后发送的；如果你已经切到后台，应看到横幅通知。').catch(() => {
        });
      }, 5000);
      this.notificationHint = sent
        ? '测试通知已发送；5 秒后会再发一条后台横幅测试（可先按 Home 切后台）'
        : '测试通知发送失败，请检查系统通知权限';
      this.prompt(sent ? '已发送，5 秒后还有一条后台横幅测试' : '测试通知发送失败（权限或通道异常）');
    } catch (err) {
      Logger.warn('notify test failed: ' + String(err));
      this.notificationHint = '测试通知异常：' + String(err);
      this.prompt('测试通知异常：' + String(err));
    }
  }

  /**
   * 「已连接网关版本」文案：
   * 1) hello/host 帧上报的网关插件版本（gatewayVersion）
   * 2) 插件目录里网关插件（dsh-plugin-weapp-gateway / dsh-plugin-mobile-gateway）的版本
   * 3) 帧里的 gatewayVersion（可能是 DSH 内核版本）
   * 4) 未上报
   */
  private gatewayVersionText(): string {
    if (this.connection !== 'connected') {
      return '未连接';
    }
    if (this.gatewayPluginVersion.length > 0) {
      return this.gatewayPluginVersion;
    }
    const fromCatalog: string = this.gatewayVersionFromCatalog();
    if (fromCatalog.length > 0) {
      return fromCatalog;
    }
    return this.gatewayVersion.length > 0 ? this.gatewayVersion : '未上报';
  }

  private gatewayVersionFromCatalog(): string {
    const baselines: string[] = ['dsh-plugin-weapp-gateway', 'dsh-plugin-mobile-gateway'];
    for (const raw of this.pluginBundles) {
      if (raw === null || typeof raw !== 'object' || Array.isArray(raw)) {
        continue;
      }
      const item = raw as Record<string, Object>;
      const name: string = item['name'] !== undefined ? String(item['name']) : '';
      if (baselines.indexOf(name) < 0) {
        continue;
      }
      const enabled: boolean = item['enabled'] === undefined ? true : item['enabled'] === true;
      if (!enabled) {
        continue;
      }
      const version: string = item['version'] !== undefined ? String(item['version']) : '';
      if (version.length > 0) {
        return version;
      }
    }
    return '';
  }

  /** 联系客服邮箱：点击整行即复制，并给出提示 */
  private copyServiceEmail(): void {
    const email: string = 'wo.nbplus@qq.com';
    try {
      const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, email);
      pasteboard.getSystemPasteboard().setData(data).then(() => {
        this.prompt('已复制邮箱 ' + email);
      }).catch((err: Error) => {
        this.prompt('复制失败：' + err.message);
      });
    } catch (err) {
      this.prompt('复制失败：' + String(err));
    }
  }

  private prompt(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: message, duration: 2500 });
    } catch (ignored) {
    }
  }

  private async authorizeNotifications(): Promise<void> {
    const context = getContext(this) as common.UIAbilityContext;
    const enabled: boolean = await NotificationService.ensureAuthorized(context);
    this.notificationHint = enabled ? '通知已启用' : '通知未启用，请在系统设置中允许';
  }

  // ── 连接卡片数据 ──

  /** 当前业务承载：RTC 直连 / 隧道承载（Tailscale/EasyTier/公网）/ 普通 WebSocket。 */
  /** RTC 协商状态文案（设置里点开可看原因并重试）。 */
  private rtcStateLabel(): string {
    if (this.webRtcState === 'active') {
      return '已启用（WebRTC 直连）';
    }
    if (this.webRtcState === 'negotiating') {
      return '协商中…';
    }
    if (this.webRtcState === 'websocket') {
      return '回退 WebSocket';
    }
    if (this.webRtcState === 'unavailable') {
      return '不可用（网关未启用或缺少凭据）';
    }
    if (this.webRtcState === 'disabled') {
      return '未启用';
    }
    if (this.webRtcState === 'idle') {
      return '自动：当前网络仅 WebSocket';
    }
    return this.webRtcState;
  }

  private rtcStateDesc(): string {
    if (this.webRtcState === 'active') {
      return '路径：' + (this.webRtcPath.length > 0 ? this.webRtcPath : 'p2p') + '（点此重试）';
    }
    if (this.webRtcReason.length > 0) {
      return '原因：' + this.webRtcReason + '（点此重试）';
    }
    return '点此立即重试协商';
  }

  private transportProtocolLabel(): string {
    if (this.webRtcState === 'active') {
      return 'WebRTC 承载';
    }
    const route: string = this.actualRoute();
    if (route === 'tailscale' || route === 'easytier' || route === 'public') {
      return '隧道承载';
    }
    return 'WebSocket';
  }

  private transportProtocolColor(): string {
    if (this.webRtcState === 'active') {
      return '#2E6BE6';
    }
    const route: string = this.actualRoute();
    if (route === 'tailscale' || route === 'easytier' || route === 'public') {
      return '#D59A31';
    }
    return this.subColor();
  }

  private transportProtocolFill(): string {
    if (this.webRtcState === 'active') {
      return 'rgba(46,107,230,0.12)';
    }
    const route: string = this.actualRoute();
    if (route === 'tailscale' || route === 'easytier' || route === 'public') {
      return 'rgba(213,154,49,0.14)';
    }
    return this.innerFill();
  }

  private publicValueLabel(): string {
    if (this.connection !== 'connected') {
      return '未连接';
    }
    return this.transportKind === 'relay' ? '公网（中继）' : '局域网直连';
  }

  private connStatusLabel(): string {
    if (this.connection === 'connected') {
      return '已连接';
    }
    if (this.connection === 'connecting') {
      return '连接中';
    }
    if (this.connection === 'failed') {
      return '连接失败';
    }
    return '未连接';
  }

  private connStatusColor(): string {
    if (this.connection === 'connected') {
      return '#2EB85C';
    }
    if (this.connection === 'connecting') {
      return '#FFAE1F';
    }
    if (this.connection === 'failed') {
      return '#E5484D';
    }
    return this.subColor();
  }

  private connStatusFill(): string {
    if (this.connection === 'connected') {
      return 'rgba(46,184,92,0.12)';
    }
    if (this.connection === 'connecting') {
      return 'rgba(255,174,31,0.12)';
    }
    if (this.connection === 'failed') {
      return 'rgba(229,72,77,0.12)';
    }
    return this.innerFill();
  }

  /**
   * 连接标签：当前实际走哪条链路 —— 局域网 / Tailscale / EasyTier / 公网（中继或无隧道直连公网）。
   * 只在已连接时替换成链路名，连接中/失败/未连接仍显示状态。
   */
  private routeTagLabel(): string {
    if (this.connection !== 'connected') {
      return this.connStatusLabel();
    }
    const actual: string = this.actualRoute();
    return actual.length > 0 ? this.routeDisplayName(actual) : this.connStatusLabel();
  }

  /**
   * 主机名下方那行副标题：链路 + 连接状态。
   * 以前直接拼 transportKind（direct / relay 这类内部值），用户看不懂；
   * 现在与「连接方式」「状态标签」用同一套链路文案。
   */
  private connSubtitle(): string {
    const parts: string[] = [];
    const route: string = this.actualRoute();
    if (route.length > 0) {
      parts.push(this.routeDisplayName(route));
    }
    parts.push(this.connStatusLabel());
    return parts.join(' · ');
  }

  /** 主机台数：与「管理 → 主机管理」同一归组口径（同一台机器的多条档案只算一台） */
  private nodeCount(): number {
    return CredentialStore.get().hostCount();
  }

  @Builder
  connStat(value: string, label: string) {
    Column({ space: 4 }) {
      Text(value)
        .fontSize(18.5)
        .fontWeight(FontWeight.Bold)
        .fontColor(this.textColor())
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      Text(label)
        .fontSize(10.5)
        .fontColor(this.subColor())
        .maxLines(1)
    }
    .layoutWeight(1)
    .alignItems(HorizontalAlign.Center)
  }

  // ── 弹层：选项选择（外观 / 状态条 / 执行图标 / 语言 / 工作步骤 / 震动 / 样式）──

  @Builder
  choiceSheet() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('rgba(0,0,0,0.45)')
        .onClick(() => {
          this.closeSheets();
        })
      Column({ space: 0 }) {
        Row() {
          Column({ space: 4 }) {
            Text(this.pickerTitle)
              .fontSize(17)
              .fontWeight(FontWeight.Bold)
              .fontColor(this.textColor())
            if (this.pickerSubtitle.length > 0) {
              Text(this.pickerSubtitle)
                .fontSize(12)
                .fontColor(this.subColor())
            }
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
          Text('✕')
            .fontSize(16)
            .fontColor(this.subColor())
            .padding(8)
            .onClick(() => {
              this.closeSheets();
            })
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 14, bottom: 6 })

        Scroll() {
          Column({ space: 0 }) {
            ForEach(this.optionLabels(), (label: string, index: number) => {
              Row() {
                Text(label).fontSize(16).fontColor(this.textColor()).layoutWeight(1)
                if (this.optionIds()[index] === this.currentOptionId()) {
                  Text('✓').fontSize(16).fontColor('#2E6BE6')
                }
              }
              .width('100%')
              .height(48)
              .padding({ left: 16, right: 16 })
              .onClick(() => {
                this.applyOptionChoice(this.optionIds()[index]);
              })
              if (index < this.optionLabels().length - 1) {
                this.divider()
              }
            }, (label: string) => label)

            if (this.pickerKind === 'haptics') {
              this.divider()
              this.row('测试震动', '', true, () => {
                this.testVibrate();
              })
              if (this.hint.length > 0) {
                Text(this.hint)
                  .fontSize(12)
                  .fontColor(this.subColor())
                  .width('100%')
                  .padding({ left: 16, top: 8 })
              }
            }
          }
          .width('100%')
        }
        .width('100%')
        .constraintSize({ maxHeight: 380 })
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
      }
      .width('100%')
      .padding({ top: 6, bottom: 24 })
      .borderRadius({ topLeft: 18, topRight: 18 })
      .backgroundColor(this.pageBg())
    }
    .width('100%')
    .height('100%')
  }

  // ── 弹层：字号大小（保留原有字体与字号设置）──

  @Builder
  fontSheet() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('rgba(0,0,0,0.45)')
        .onClick(() => {
          this.closeSheets();
        })
      Column({ space: 0 }) {
        Row() {
          Column({ space: 4 }) {
            Text('字号大小').fontSize(17).fontWeight(FontWeight.Bold).fontColor(this.textColor())
            Text('仅影响会话内容的字号').fontSize(12).fontColor(this.subColor())
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
          Text('✕')
            .fontSize(16)
            .fontColor(this.subColor())
            .padding(8)
            .onClick(() => {
              this.closeSheets();
            })
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 14, bottom: 6 })

        Scroll() {
          Column({ space: 0 }) {
            Row({ space: 8 }) {
              ForEach(['小', '标准', '大', '特大'], (size: string) => {
                this.chip(size, this.fontSize === size, () => {
                  this.applyFontSize(size);
                })
              }, (size: string) => size)
            }
            .width('100%')
            .padding({ left: 16, right: 16, top: 12, bottom: 12 })

            this.divider()
            this.fontRow('正文字体', '用于界面与会话正文', this.textFont, 'text')
            this.divider()
            this.fontRow('代码字体', '用于代码块与工具输出', this.codeFont, 'code')
            this.divider()
            this.fontRow('代码字号', '代码块与工具输出字号', this.codeSize, 'codeSize')
            this.divider()
            this.fontRow('终端字体', '用于侧栏终端', this.terminalFont, 'terminal')
            this.divider()
            this.fontRow('终端字号', '侧栏终端字号', this.terminalSize, 'terminalSize')
            this.divider()

            Column({ space: 6 }) {
              Text('字体预览').fontSize(12).fontColor(this.subColor())
              Text('正文字体预览 Aa 你好')
                .fontSize(this.fontSize === '特大' ? 20 : (this.fontSize === '大' ? 18 : (this.fontSize === '小' ? 14 : 16)))
                .fontColor(this.textColor())
              Text('const answer = 42;  // 代码预览')
                .fontSize(this.codeSize.length > 0 ? Number(this.codeSize) : 13)
                .fontColor(this.subColor())
            }
            .alignItems(HorizontalAlign.Start)
            .width('100%')
            .padding(16)
          }
          .width('100%')
        }
        .width('100%')
        .constraintSize({ maxHeight: 420 })
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
      }
      .width('100%')
      .padding({ top: 6, bottom: 24 })
      .borderRadius({ topLeft: 18, topRight: 18 })
      .backgroundColor(this.pageBg())
    }
    .width('100%')
    .height('100%')
  }


  // ── 弹层：轻量说明 ──

  @Builder
  infoSheet() {
    Stack({ alignContent: Alignment.Center }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('rgba(0,0,0,0.45)')
        .onClick(() => {
          this.closeSheets();
        })
      Column({ space: 14 }) {
        Column({ space: 6 }) {
          Text(this.infoTitle)
            .fontSize(17)
            .fontWeight(FontWeight.Bold)
            .fontColor(this.textColor())
            .width('100%')
          Text(this.infoText)
            .fontSize(13)
            .fontColor(this.subColor())
            .width('100%')
        }
        .alignItems(HorizontalAlign.Start)
        .width('100%')

        Button('知道了')
          .width('100%')
          .height(42)
          .fontSize(15)
          .backgroundColor('#2E6BE6')
          .fontColor('#FFFFFF')
          .onClick(() => {
            this.closeSheets();
          })
      }
      .width('calc(100% - 64vp)')
      .padding(18)
      .borderRadius(16)
      .backgroundColor(this.isDark ? '#1C1C22' : '#FFFFFF')
      .border({ width: 1, color: this.dividerColor() })
    }
    .width('100%')
    .height('100%')
  }

  // ── 弹层：公网访问 / 公网权限 ──

  @Builder
  connectionSheet() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('rgba(0,0,0,0.45)')
        .onClick(() => {
          this.connectionSheetOpen = false;
        })
      Column({ space: 0 }) {
        Row() {
          Text(this.connectionSheetKind === 'public' ? '公网访问' : '公网权限')
            .fontSize(17)
            .fontWeight(FontWeight.Bold)
            .fontColor(this.textColor())
          Blank()
          Text('关闭')
            .fontSize(14)
            .fontColor(this.subColor())
            .onClick(() => {
              this.connectionSheetOpen = false;
            })
        }
        .width('100%')
        .height(48)
        .padding({ left: 16, right: 16 })

        if (this.connectionSheetKind === 'public') {
          Column() {
            this.row('访问状态', this.publicValueLabel(), false, () => {
            })
            this.divider()
            this.row('网关', this.gatewayName.length > 0 ? this.gatewayName : '—', false, () => {
            })
            this.divider()
            this.row('访问有效期', '—', false, () => {
            })
            Button('重新连接')
              .width('calc(100% - 32vp)')
              .height(44)
              .fontSize(15)
              .backgroundColor('#2E6BE6')
              .fontColor('#FFFFFF')
              .margin({ top: 12, bottom: 12 })
              .onClick(() => {
                GatewayClient.get().autoConnect();
                this.connectionHint = '正在重新连接…';
              })
          }
          .width('100%')
          .borderRadius(14)
          .backgroundColor(this.cardBg())
        } else {
          Column() {
            Text('公网权限用于控制当前设备是否可以访问公网节点。')
              .fontSize(13)
              .fontColor(this.subColor())
              .width('100%')
              .padding(16)
            this.row('当前权限', this.publicAccessState.length > 0 ? this.publicAccessState : '未授权', false, () => {
            })
            Button('刷新权限状态')
              .width('calc(100% - 32vp)')
              .height(44)
              .fontSize(15)
              .backgroundColor('rgba(255,255,255,0.10)')
              .fontColor(this.textColor())
              .margin({ top: 12, bottom: 12 })
              .onClick(() => {
                this.connectionHint = '已刷新权限状态';
              })
          }
          .width('100%')
          .borderRadius(14)
          .backgroundColor(this.cardBg())
        }
        if (this.connectionHint.length > 0) {
          Text(this.connectionHint)
            .fontSize(12)
            .fontColor(this.subColor())
            .width('100%')
            .padding({ left: 16, top: 8 })
        }
      }
      .width('100%')
      .padding({ top: 8, bottom: 24 })
      .borderRadius({ topLeft: 18, topRight: 18 })
      .backgroundColor(this.pageBg())
    }
    .width('100%')
    .height('100%')
  }

  build() {
    HdsNavDestination() {
      // 根必须是 Stack：只接受一个子节点，且弹层要盖在页面之上
      Stack({ alignContent: Alignment.TopStart }) {
      Column() {
        Scroll(this.scroller) {
          Column() {
            // ── 连接 ──
            this.groupTitle('连接')
            Column({ space: 0 }) {
              Row({ space: 12 }) {
                Row() {
                  // 当前主机是什么类型就画什么图标（电脑 / 服务器），对齐「切换主机」里的类型
                  if (this.currentHostKind() === 'server') {
                    ServerGlyph({ glyphSize: 23, darkColor: '#F1F4FA', lightColor: '#101318' })
                  } else {
                    HostGlyph({ glyphSize: 23, darkColor: '#F1F4FA', lightColor: '#101318' })
                  }
                }
                .width(42)
                .height(42)
                .borderRadius(12)
                .justifyContent(FlexAlign.Center)
                .backgroundColor(this.innerFill())

                Column({ space: 3 }) {
                  Text(this.gatewayName.length > 0 ? this.gatewayName : '本机')
                    .fontSize(17)
                    .fontWeight(FontWeight.Bold)
                    .fontColor(this.textColor())
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .width('100%')
                  Text(this.connSubtitle())
                    .fontSize(12)
                    .fontColor(this.subColor())
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .width('100%')
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)

                Row({ space: 5 }) {
                  Image(this.isDark ? $r('app.media.sliders_white') : $r('app.media.sliders_ink'))
                    .width(13)
                    .height(13)
                    .objectFit(ImageFit.Contain)
                  Text('管理')
                    .fontSize(12.5)
                    .fontColor(this.textColor())
                }
                .padding({ left: 12, right: 12, top: 7, bottom: 7 })
                .backgroundColor(this.innerFill())
                .borderRadius(999)
                .onClick(() => {
                  // 节点管理改为底部弹窗（系统沉浸光感材质，对齐切换主机弹窗）
                  this.nodeSheetOpen = true;
                })
              }
              .width('100%')
              .padding({ left: 15, right: 15, top: 14 })

              Row({ space: 6 }) {
                Row({ space: 5 }) {
                  Circle({ width: 6, height: 6 })
                    .fill(this.connStatusColor())
                  Text(this.routeTagLabel())
                    .fontSize(11.5)
                    .fontColor(this.connStatusColor())
                }
                .padding({ left: 9, right: 9, top: 4, bottom: 4 })
                .borderRadius(999)
                .backgroundColor(this.connStatusFill())

                Row({ space: 5 }) {
                  Circle({ width: 6, height: 6 })
                    .fill(this.transportProtocolColor())
                  Text(this.transportProtocolLabel())
                    .fontSize(11.5)
                    .fontColor(this.transportProtocolColor())
                }
                .padding({ left: 9, right: 9, top: 4, bottom: 4 })
                .borderRadius(999)
                .backgroundColor(this.transportProtocolFill())

                Text(this.gatewayVersion.length > 0 ? this.gatewayVersion : '版本未知')
                  .fontSize(11.5)
                  .fontColor(this.gatewayVersion.length > 0 ? this.subColor() : this.faintColor())
                  .padding({ left: 9, right: 9, top: 4, bottom: 4 })
                  .borderRadius(999)
                  .backgroundColor(this.innerFill())
              }
              .width('100%')
              .padding({ left: 15, right: 15, top: 11 })

              Row()
                .width('100%')
                .height(1)
                .backgroundColor(this.dividerColor())
                .margin({ top: 12 })

              Row() {
                this.connStat(this.sessions.length.toString(), '会话')
                this.connStat(this.workspaces.length.toString(), '工作区')
                this.connStat(this.scheduleTasks.length.toString(), '定时任务')
                this.connStat(this.pluginBundles.length.toString(), '插件')
                this.connStat(this.nodeCount().toString(), '主机')
              }
              .width('100%')
              .padding({ top: 13, bottom: 12 })

              Row()
                .width('100%')
                .height(1)
                .backgroundColor(this.dividerColor())

              // 第二栏：当前网络（只读）+ 连接方式（可切换 公网 / Tailscale / EasyTier）
              Row({ space: 10 }) {
                this.netInfoTile('当前网络', this.networkBearerLabel())
                this.routeTile()
              }
              .width('100%')
              .padding({ left: 15, right: 15, top: 12 })
              if (this.routeHint.length > 0) {
                Text(this.routeHint)
                  .fontSize(11.5)
                  .fontColor('#D4545B')
                  .width('100%')
                  .padding({ left: 17, right: 17, top: 6 })
              }



              // 网关地址：整行地址卡，点击复制（外面套 padding，卡本身不贴边）
              Row() {
              Column({ space: 4 }) {
                Row() {
                  Text('网关地址')
                    .fontSize(11.5)
                    .fontColor(this.faintColor())
                  Blank()
                  Text('点击复制')
                    .fontSize(11)
                    .fontColor(this.faintColor())
                }
                .width('100%')
                Text(this.activeEndpointLabel())
                  .fontSize(12)
                  .lineHeight(17)
                  .fontFamily('monospace')
                  .fontColor(this.activeEndpointColor())
                  .maxLines(2)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .width('100%')
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)
              .padding({ left: 12, right: 12, top: 10, bottom: 10 })
              .borderRadius(10)
              .backgroundColor(this.innerFill())
              .onClick(() => {
                this.copyActiveEndpoint();
              })
              }
              .width('100%')
              .padding({ left: 15, right: 15, top: 10 })

              // 网络检测：放在网关地址下面（图标 + 文字块）
              Row() {
                Row({ space: 8 }) {
                  Image($r('app.media.dsh_gauge'))
                    .width(15)
                    .height(15)
                    .objectFit(ImageFit.Contain)
                  Text('网络检测')
                    .fontSize(14)
                    .fontColor(this.textColor())
                  Blank()
                  Text('›').fontSize(16).fontColor(this.subColor())
                }
                .layoutWeight(1)
                .padding({ left: 12, right: 10, top: 10, bottom: 10 })
                .borderRadius(10)
                .backgroundColor(this.innerFill())
                .onClick(() => {
                  this.closeSheets();
                  this.pageStack.pushPathByName('network', null);
                })
              }
              .width('100%')
              .padding({ left: 15, right: 15, top: 10 })

              Row()
                .width('100%')
                .height(1)
                .backgroundColor(this.dividerColor())
                .margin({ top: 12 })

              // 内嵌隧道：两列节点块（状态点在色 + 名称 + 状态），点击进入各自设置
              // 返回时的刷新见 onShown 里的 consumeSettingsDirty（整页重建一次）。
              Row({ space: 10 }) {
                this.embeddedTile('Tailscale', '内嵌隧道', 'tailscale', this.tailscaleSummary(),
                  this.tailscaleEnabled && this.tailscaleStage === 'ready', () => {
                    this.closeSheets();
                    this.pageStack.pushPathByName('tailscale', null);
                  })
                this.embeddedTile('EasyTier', '内嵌节点', 'easytier', this.easyTierSummary(),
                  this.easyTierEnabled && this.easyTierStage === 'ready', () => {
                    this.closeSheets();
                    this.pageStack.pushPathByName('easytier', null);
                  })
              }
              .width('100%')
              .padding({ left: 15, right: 15, top: 10, bottom: 14 })

              // 隧道已连上、但当前网关流量没走它（网关没在隧道里提供入口）时说明一句，
              // 否则「EasyTier 已连接」和「连接方式还是局域网」看起来像 bug。
              if ((this.easyTierEnabled && this.easyTierStage === 'ready' && this.actualRoute() !== 'easytier')
                || (this.tailscaleEnabled && this.tailscaleStage === 'ready' && this.actualRoute() !== 'tailscale')) {
                Text('隧道已连接，但当前网关流量仍走' + this.routeDisplayName(this.actualRoute())
                  + '（网关未在隧道内提供入口）')
                  .fontSize(11)
                  .fontColor(this.faintColor())
                  .width('100%')
                  .padding({ left: 15, right: 15, top: 2, bottom: 10 })
              }
            }
            .width('100%')
            .backgroundColor(this.cardBg())
            .border({ width: 1, color: this.dividerColor() })
            .borderRadius(14)
            .clip(true)
            // ── 外观 ──
            this.groupTitle('外观')
            Column({ space: 0 }) {
              this.rowPref('界面', 'appearance', () => {
                this.openPicker('appearance');
              })
              this.divider()
              this.rowPref('对话状态条', 'status', () => {
                this.pageStack.pushPathByName('status-styles', null);
              })
              this.divider()
              this.rowPref('执行图标', 'procion', () => {
                this.openPicker('procion');
              })
              this.divider()
              this.rowDescPref('Bot 背景配色', this.botBgLabel(), 'botbg', () => {
                this.openPicker('botbg');
              })
              this.divider()
              this.toggleRow('首页动画', '动态海洋背景；关闭后保留静态画面并降低发热', this.homeAnimationEnabled, (value: boolean) => {
                this.homeAnimationEnabled = value;
                PreferencesStore.get().putBoolean('homeAnimationEnabled', value);
              })
              this.divider()
              // 玻璃材质：二级页选择（四档，全局生效）
              this.rowDescPref('玻璃材质', glassLevelLabel(this.glassLevel), 'glassmat', () => {
                this.pageStack.pushPathByName('glass-material', null);
              })
            }
            .width('100%')
            .backgroundColor(this.cardBg())
            .border({ width: 1, color: this.dividerColor() })
            .borderRadius(14)
            .clip(true)

            // ── 通用设置 ──
            this.groupTitle('通用设置')
            Column({ space: 0 }) {
              this.rowPref('语言', 'language', () => {
                this.openPicker('language');
              })
              this.divider()
              this.rowPref('震动反馈', 'haptics', () => {
                this.openPicker('haptics');
              })
              this.divider()
              this.rowDescPref('字号大小', '仅影响会话内容的字号', 'fontsize', () => {
                this.openFontSizePage();
              })
              this.divider()
              // 默认关闭：模型菜单用原生系统玻璃菜单（会抢焦点，输入法收起）
              this.toggleRow('模型菜单保持输入法', '开启后模型菜单改用自绘弹层，弹出时不收起键盘（外观不再是系统玻璃菜单）',
                this.menuKeepKeyboard, (value: boolean) => {
                  this.menuKeepKeyboard = value;
                  applyMenuKeepKeyboard(value);
                })
              this.divider()
              // 省电开关：默认开启（保持实时接收）。关闭后后台断开连接、不保活，回前台自动重连。
              this.toggleRow('后台保持连接', '关闭后 App 退到后台会断开连接并停止保活（省电），回到前台自动重连；期间收不到实时消息与推送',
                this.backgroundRealtime, (value: boolean) => {
                  this.backgroundRealtime = value;
                  AppStorage.setOrCreate<boolean>('backgroundRealtime', value);
                  PreferencesStore.get().putBoolean('backgroundRealtime', value);
                })
            }
            .width('100%')
            .backgroundColor(this.cardBg())
            .border({ width: 1, color: this.dividerColor() })
            .borderRadius(14)
            .clip(true)

            // ── 对话 ──
            this.groupTitle('对话', '完全展开时不自动收起；设置保存在本机。')
            Column({ space: 0 }) {
              this.toggleRow('会话节点胶囊', '关闭后会话页不显示侧边胶囊（会话节点入口一并隐藏）', this.capsuleAlwaysVisible, (value: boolean) => {
                this.capsuleAlwaysVisible = value;
                PreferencesStore.get().putBoolean('capsuleAlwaysVisible', value);
              })
              // 子设置：只有胶囊开启时才显示（关闭胶囊后「收起」没有意义）
              if (this.capsuleAlwaysVisible) {
                this.divider()
                // 开关含义统一成「收起」：开启 = 进入会话页时默认收起成贴边把手（存储取反）
                this.subToggleRow('胶囊收起', '开启后进入会话页默认收起为贴边把手，点击再展开', !this.capsuleDefaultExpanded, (value: boolean) => {
                  this.capsuleDefaultExpanded = !value;
                  PreferencesStore.get().putBoolean('capsuleDefaultExpanded', !value);
                })
              }
              this.divider()
              // 顶栏按钮合并：开启 = 右上角三个圆钮合并成一个胶囊（中间短竖线分隔）；关闭 = 独立圆钮
              this.toggleRow('顶栏按钮合并', '开启后对话页右上角按钮合并成一个胶囊（中间短竖线分隔）；关闭恢复为独立圆钮',
                this.convHeaderCapsule, (value: boolean) => {
                  this.convHeaderCapsule = value;
                  PreferencesStore.get().putBoolean('convHeaderCapsule', value);
                })
              this.divider()
              // 返回按钮右置：返回并入右上角按钮组最左（返回在最左边），标题贴最左
              this.toggleRow('返回按钮右置', '开启后对话页返回按钮移到右上角按钮组最左侧显示，标题移到最左边',
                this.convHeaderBackRight, (value: boolean) => {
                  this.convHeaderBackRight = value;
                  PreferencesStore.get().putBoolean('convHeaderBackRight', value);
                })
              this.divider()
              this.toggleRow('语音输入', '按住说话，由已连接的 DSH 语音插件转写', this.voiceInputEnabled, (value: boolean) => {
                this.voiceInputEnabled = value;
                PreferencesStore.get().putBoolean('voiceInputEnabled', value);
              })
              this.divider()
              if (this.voiceInputEnabled) {
                // 子菜单行（样式同「胶囊收起」）：点击进入插件页的语音插件设置
                this.subActionRow('语音插件设置',
                  '语音输入由已连接的 DSH 语音插件转写；点开可在插件页配置语音插件',
                  this.subColor(),
                  () => {
                    AppStorage.setOrCreate<boolean>('pluginsDeepLinkVoice', true);
                    this.pageStack.pushPathByName('plugins', null);
                  })
                this.divider()
              }
              this.toggleRow('智感握姿', '左手握持时输入胶囊、置底按钮自动换到拇指侧，会话节点卡带贴左缘',
                this.holdingHandEnabled, (value: boolean) => {
                  this.holdingHandEnabled = value;
                  PreferencesStore.get().putBoolean('holdingHandEnabled', value);
                })
              this.divider()
              this.toggleRow('AI 生成标识', '在每轮 AI 回复开头显示「AI 生成内容，仅供参考」', this.aiContentLabelEnabled, (value: boolean) => {
                this.aiContentLabelEnabled = value;
                PreferencesStore.get().putBoolean('aiContentLabelEnabled', value);
              })
              this.divider()
              this.rowWorkStep('工作步骤展示', '选择希望看到多少工具调用细节', 'mode', () => {
                this.openPicker('mode');
              })
              this.divider()
              this.rowWorkStep('工作步骤收起时机', '选择何时自动收起工作步骤', 'timing', () => {
                this.openPicker('timing');
              })
            }
            .width('100%')
            .backgroundColor(this.cardBg())
            .border({ width: 1, color: this.dividerColor() })
            .borderRadius(14)
            .clip(true)


            // ── 实验性功能 ──
            this.groupTitle('实验性功能', '实验性功能默认关闭，可能随基础库版本变化不稳定，仅供试用。')
            Column({ space: 0 }) {
              // 直接内联 Toggle（不经 @Builder 回调参数）：确保开关状态一定写入偏好并申请权限
              this.toggleRow('WebRTC 传输（实验）', '蜂窝/跨网时尝试用 DataChannel 承载业务帧以降低延迟；失败自动回退 WebSocket，不影响连接',
                this.webRtcTransportEnabled, (value: boolean) => {
                  this.webRtcTransportEnabled = value;
                  PreferencesStore.get().putBoolean('webRtcTransportEnabled', value);
                  AppStorage.setOrCreate<boolean>('webRtcTransportEnabled', value);
                  if (value) {
                    setTimeout(() => {
                      RtcBridge.get().retryOnEnable();
                    }, 600);
                  } else {
                    RtcBridge.get().reset();
                    GatewayClient.get().dropRtcTransport('disabled-by-user');
                  }
                })
              this.divider()
              if (this.webRtcTransportEnabled) {
                this.subActionRow('RTC 状态：' + this.rtcStateLabel(), this.rtcStateDesc(),
                  this.webRtcState === 'active' ? '#2E6BE6' : this.subColor(), () => {
                    RtcBridge.get().retryOnEnable();
                  })
                this.divider()
                this.toggleRow('Wi-Fi 下也尝试 WebRTC', '默认只在蜂窝/跨网时尝试 P2P；Wi-Fi 局域网直接用 WebSocket 更省电，速度几乎一样',
                  this.webRtcOnWifi, (value: boolean) => {
                    this.webRtcOnWifi = value;
                    PreferencesStore.get().putBoolean('webRtcOnWifi', value);
                    AppStorage.setOrCreate<boolean>('webRtcOnWifi', value);
                    if (value) {
                      RtcBridge.get().retryOnEnable();
                    } else {
                      // 关掉后立刻降级：不能等下一次切网/重启才生效。
                      RtcBridge.get().applyWifiOptOut();
                    }
                  })
                this.divider()
              }
              Row() {
                Row({ space: 2 }) {
                  Text('订阅通知')
                    .fontSize(16)
                    .fontColor(this.textColor())
                  this.infoHint('订阅通知', '任务完成时通过鸿蒙系统通知提醒（需允许通知权限）')
                }
                .alignItems(VerticalAlign.Center)
                .layoutWeight(1)
                Toggle({ type: ToggleType.Switch, isOn: this.notifyEnabled })
                  .selectedColor('#2E6BE6')
                  .onChange((value: boolean) => {
                    this.notifyEnabled = value;
                    PreferencesStore.get().putBoolean('notifyEnabled', value);
                    if (value) {
                      this.authorizeNotifications();
                    }
                  })
              }
              .width('100%')
              .constraintSize({ minHeight: 44 })
              .padding({ left: 16, right: 16, top: 12, bottom: 12 })
              // 订阅通知只能点右侧开关切换：整行不再响应点击（避免误触关闭提醒）

              // 仅在订阅通知开启时显示测试入口
              if (this.notifyEnabled) {
                this.divider()
                this.subActionRow('发送测试通知',
                  this.notificationHint.length > 0 ? this.notificationHint : '立即发一条系统通知，验证权限与通道是否正常',
                  this.notificationHint.length > 0 ? '#2E6BE6' : this.subColor(),
                  () => {
                    this.sendTestNotification();
                  })
              }
              this.divider()
              Row() {
                Row({ space: 2 }) {
                  Text('导入 DeepSeek 会话记录')
                    .fontSize(16)
                    .fontColor(this.textColor())
                  this.infoHint('导入 DeepSeek 会话记录', '开启后左侧栏「连接器」下方出现「导入」入口：把 DeepSeek 官网导出的 ZIP 导入到指定工作区')
                }
                .alignItems(VerticalAlign.Center)
                .layoutWeight(1)
                Toggle({ type: ToggleType.Switch, isOn: this.deepseekImportEnabled })
                  .selectedColor('#2E6BE6')
                  .onChange((value: boolean) => {
                    this.deepseekImportEnabled = value;
                    PreferencesStore.get().putBoolean('deepseekImportEnabled', value);
                  })
              }
              .width('100%')
              .constraintSize({ minHeight: 44 })
              .padding({ left: 16, right: 16, top: 12, bottom: 12 })
              this.divider()
              this.rowDescPref('微信 ClawBot 私聊接线', '将微信私聊接入指定 DSH 会话；微信凭据保存在电脑端', 'clawbot', () => {
                this.pageStack.pushPathByName('clawbot', null);
              })
              this.divider()
              // 「模型供应商」从会话设置的功能模块并到这里
              this.row('模型供应商', (this.modelCountList.length > 0 ? (this.modelCountList.length.toString() + ' 个可用') : ''), true, () => {
                this.closeSheets();
                this.pageStack.pushPathByName('models', null);
              })
            }
            .width('100%')
            .backgroundColor(this.cardBg())
            .border({ width: 1, color: this.dividerColor() })
            .borderRadius(14)
            .clip(true)


            // ── 关于 ──
            this.groupTitle('关于', '适配基线：0.8.71+；旧版移动网关 0.10.0+。')
            Column({ space: 0 }) {
              this.row('存储空间', '', true, () => {
                this.closeSheets();
                this.pageStack.pushPathByName('storage-space', null);
              })
              this.divider()
              this.row('联系客服', 'wo.nbplus@qq.com', true, () => {
                this.copyServiceEmail();
              })
              this.divider()
              this.row('客户端', 'flukit 鸿蒙版', false, () => {
              })
              this.divider()
              this.row('当前版本', this.appVersion, false, () => {
              })
              this.divider()
              this.row('要求网关版本', '≥ 0.8.71', false, () => {
              })
              this.divider()
              this.row('已连接网关版本', this.gatewayVersionText(), false, () => {
              })
              this.divider()
              this.row('DSH 版本', this.connection === 'connected'
                ? (this.gatewayDshVersion.length > 0 ? this.gatewayDshVersion : '未上报')
                : '未连接', false, () => {
              })
              this.divider()
              this.row('用户协议', '', true, () => {
                this.closeSheets();
                this.pageStack.pushPathByName('user-agreement', null);
              })
              this.divider()
              this.row('隐私政策', '', true, () => {
                // 改为二级页面（内容对齐小程序隐私政策）
                this.closeSheets();
                this.pageStack.pushPathByName('privacy-policy', null);
              })
            }
            .width('100%')
            .backgroundColor(this.cardBg())
            .border({ width: 1, color: this.dividerColor() })
            .borderRadius(14)
            .clip(true)


            if (this.notificationHint.length > 0) {
              Text(this.notificationHint)
                .fontSize(12)
                .fontColor(this.subColor())
                .width('100%')
                .padding({ left: 8, top: 8 })
            }
            if (this.hint.length > 0) {
              Text(this.hint)
                .fontSize(12)
                .fontColor(this.subColor())
                .width('100%')
                .padding({ left: 8, top: 12 })
            }
          }
          .width('100%')
          // 宽屏：只给 Scroll 加 maxWidth 时，内容列仍按整屏宽度测量，
          // 「会话/工作区/定时任务/插件/节点」那行会被卡片右边裁掉；这里给内容列也加上同一个约束
          .constraintSize({ maxWidth: SETTINGS_MAX_WIDTH })
          // 原生标题栏是浮动的（不占布局空间），内容首屏需要手动让出标题栏高度；
          // 滚动时内容从标题栏下面穿过，被系统渐变模糊
          .padding({ left: 16, right: 16, top: 4 + 56 + (this.safeTopStorage > 0 ? this.safeTopStorage : 38.9), bottom: 30 })
        }
        .layoutWeight(1)
        .align(Alignment.Top)
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
        // 平板/宽屏：设置内容居中一栏（对齐 iOS iPad 设置页）
        .constraintSize({ maxWidth: SETTINGS_MAX_WIDTH })
      }
      .width('100%')
      .height('100%')
      .backgroundColor(this.pageBg())

      if (this.connectionSheetOpen) {
        this.connectionSheet()
      }
      if (this.pickerOpen) {
        this.choiceSheet()
      }

      if (this.infoOpen) {
        this.infoSheet()
      }

      }
      .width('100%')
      .height('100%')
    }
    // 原生标题栏：内容滚到标题栏下面时系统渐变模糊 + 玻璃材质；标题由系统渲染（大号、左对齐）
    .titleBar({
      avoidLayoutSafeArea: true,
      content: { title: { mainTitle: '设置' } },
      style: {
        scrollEffectOpts: {
          enableScrollEffect: true,
          scrollEffectType: ScrollEffectType.GRADIENT_BLUR
        },
        systemMaterialEffect: {
          materialType: hdsMaterial.MaterialType.IMMERSIVE,
          materialLevel: currentGlassMaterialLevel()
        },
        originalStyle: { contentStyle: TITLE_BAR_CONTENT },
        scrollEffectStyle: { contentStyle: TITLE_BAR_CONTENT }
      }
    })
    .bindToScrollable([this.scroller])
    .backgroundColor(this.pageBg())
    // 节点管理：系统半模态 + 沉浸材质（与「切换主机」一致）
    .bindSheet($$this.nodeSheetOpen, this.nodeManageSheetContent(), {
      height: '82%',
      dragBar: false,
      showClose: false,
      preferType: SheetType.BOTTOM,
      backgroundColor: this.immersiveSupported() ? Color.Transparent : (this.isDark ? '#2E2E2E' : '#F7F8FA'),
      systemMaterial: this.hostSheetMaterial(),
      onDisappear: () => {
        this.nodeSheetOpen = false;
      }
    })
    .onShown(() => {
      // 从二级选择页返回：@Watch 偶发不触发时这里兜底消费一次选择，保证行文案/偏好立即生效
      Logger.info('[SETTINGS] onShown');
      this.consumePickerChoice();
      this.refreshPrefs();
      // 从 Tailscale / EasyTier 页返回：重新读一次隧道状态。
      // 必须放到下一拍：navDestination 的 onShown 回调里改状态不会触发这一帧重建
      // （ArkUI 此时尚未把复用的页面树标脏），setTimeout(0) 之后再改才会真正刷新 UI。
      // 从 Tailscale / EasyTier 二级页返回时，本页实例是复用的：
      // ArkUI 不会把「页面隐藏期间收到的状态变更」标脏，卡片文字会停在旧值。
      // 这里按二级页留下的标记重建一次本页（新实例 aboutToAppear 直接读最新状态）。
      if (consumeSettingsDirty()) {
        this.pageStack.replacePathByName('app-settings', null);
      }
      // NavDestination 不会触发 onPageShow：在这里探测 ClawBot 状态，
      // 设置行右侧才会显示「运行中/已暂停/未绑定微信」而不是一直「未读取」
      this.probeClawbotStatus();
      // 直接从 AppStorage / 偏好里读回档位并强制刷新行文案（不依赖 @Watch 是否触发）
      const storedMode: string = WorkStepPresentation.normalizeMode(
        AppStorage.get<string>('workStepMode') ?? PreferencesStore.get().getString(WorkStepPresentation.MODE_KEY, this.workStepMode));
      const storedTiming: string = WorkStepPresentation.normalizeTiming(
        AppStorage.get<string>('workStepTiming') ?? PreferencesStore.get().getString(WorkStepPresentation.TIMING_KEY, this.workStepTiming));
      Logger.info('[SETTINGS] onShown restore mode=' + storedMode + ' label=' + WorkStepPresentation.modeLabel(storedMode));
      this.workStepMode = storedMode;
      this.workStepTiming = storedTiming;
      this.workStepLabel = WorkStepPresentation.modeLabel(storedMode);
      this.workStepTimingLabel = WorkStepPresentation.timingLabel(storedTiming);
    })
  }
}

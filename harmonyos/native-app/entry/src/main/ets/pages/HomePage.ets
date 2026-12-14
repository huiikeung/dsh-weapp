import { common } from '@kit.AbilityKit';
import { pasteboard } from '@kit.BasicServicesKit';
import { Chip, display, KeyboardAvoidMode, LengthMetrics, uiMaterial } from '@kit.ArkUI';
import { HOME_MAX_WIDTH, isWideWidth } from '../common/Responsive';
import { drawing } from '@kit.ArkGraphics2D';
import { scanBarcode, scanCore } from '@kit.ScanKit';
import { hdsEffect } from '@kit.UIDesignKit';
import { TailscaleMarkView } from '../components/TailscaleMarkView';
import { EasyTierMarkView } from '../components/EasyTierMarkView';
import { RouteIconView } from '../components/RouteIconView';
import { FluKeCoin } from '../components/FluKeCoin';
import { PressLightGlass } from '../components/PressLightGlass';
import { HostGlyph, ServerGlyph } from '../components/GlyphIcons';
import { NativeFluidLayer } from '../components/NativeFluidLayer';
import { Haptics } from '../services/Haptics';
import { StatusBarStyle, STATUS_BAR_HOME_ROUTE } from '../services/StatusBarStyle';
import { openSessionRoute } from '../common/SessionRoute';
import { startModeWave } from '../common/ModeTransition';
import {
  GatewayClient, OceanBackground, PairingResult, PreferencesStore, SessionStore, SessionSummary,
  DirEntry, DirCrumb, WorkspaceRow, parsePairingPayload, SavedGateway
} from 'nativecore';

/** 全部会话视图：每个工作区分区默认显示的条数（对齐小程序 ALL_SESSIONS_SECTION_LIMIT） */
const SESSION_SECTION_LIMIT: number = 5;
/** 最近会话 / 单个工作区视图默认显示的条数（对齐小程序 RECENT_SESSION_LIMIT） */
const SESSION_RECENT_LIMIT: number = 12;
const SESSION_UNGROUPED: string = '__ungrouped__';

/** 全部会话视图中的一个工作区分区（对齐小程序 displayEntries 的 section 项） */
interface SessionSection {
  id: string;
  title: string;
  rows: SessionSummary[];
  shown: SessionSummary[];
  expanded: boolean;
  toggleLabel: string;
  lastSection: boolean;
}

/** 连接方式半模态的行 */
interface RouteSheetRow {
  key: string;
  label: string;
  hint: string;
  active: boolean;
}

/** 连接方式分段项（切换主机弹窗用） */
interface RouteSegment {
  key: string;
  label: string;
  dot: string;
}

@Component
export struct HomePage {
  @StorageLink('isDark') @Watch('onIsDarkChanged') isDark: boolean = false;
  @StorageLink('connectionState') @Watch('onConnectionChanged') connection: string = 'disconnected';
  @StorageLink('tailscaleTunnelEnabled') tailscaleTunnelEnabled: boolean = false;
  @StorageLink('tailscaleStage') tailscaleStage: string = 'disabled';
  /**
   * 当前该显示哪一个隧道标记（tailscale / easytier / ''）。
   * 只按「实际正在使用的承载」显示：蜂窝下实际走 WebRTC/公网时不要挂 Tailscale/EasyTier 图标，
   * 否则会让人误以为是这两条隧道起了作用。
   */
  /**
   * 主机图标左侧该显示哪个品牌图标：tailscale / easytier / cloudflare / ''。
   * 只在「实际正走这条线路」时显示；局域网、公网中继、WebRTC 一律返回空 ——
   * 连接状态由右侧的状态点表达，左边不再重复画点。
   */
  private activeTunnelMark(): string {
    if (this.transportEasyTier) {
      return 'easytier';
    }
    if (this.transportTailnet) {
      return 'tailscale';
    }
    const route: string = this.connectionRoute.length > 0 ? this.connectionRoute : this.lastRoute;
    if (route === 'easytier') {
      return 'easytier';
    }
    if (route === 'tailscale') {
      return 'tailscale';
    }
    // 公网里再区分 Cloudflare 隧道（quick tunnel / named tunnel）
    if (this.activeEndpoint.length > 0 && GatewayClient.get().isCloudflareEndpoint(this.activeEndpoint)) {
      return 'cloudflare';
    }
    return '';
  }
  @StorageLink('easyTierEnabled') easyTierTunnelEnabled: boolean = false;
  @StorageLink('easyTierStage') easyTierTunnelStage: string = 'disabled';
  @StorageLink('transportTailnet') transportTailnet: boolean = false;
  @StorageLink('connectionRoute') connectionRoute: string = '';
  @StorageLink('lastRoute') lastRoute: string = '';
  @StorageLink('activeEndpoint') activeEndpoint: string = '';
  @StorageLink('preferredRoute') preferredRoute: string = '';
  /** 连接方式分段的失败提示 */
  @State routeSegmentNote: string = '';
  /** 连接方式半模态（右上角圆钮打开） */
  @State routeSheetOpen: boolean = false;
@StorageLink('transportEasyTier') transportEasyTier: boolean = false;
  @StorageLink('sessions') @Watch('onSessionsChangedForSelection') sessions: SessionSummary[] = [];
  /** 置顶会话集合（网关 session-pins 帧的完整集合，最近置顶在前） */
  @StorageLink('pinnedSessionIds') pinnedSessionIds: string[] = [];
  @StorageLink('gatewayName') gatewayName: string = '';
  @State creating: boolean = false;
  @State createHint: string = '';
  @State search: string = '';
  @State drawerOpen: boolean = false;

  /** 首页主滚动是否进行中：滚动时暂停流体/鲸鱼动效（对齐 iOS activity.isScrolling） */
  @State homeScrolling: boolean = false;
  /** 模式切换时抽屉要「立即无动画归零」（对齐 iOS selectDrawerItem 的 disablesAnimations） */
  @State drawerInstant: boolean = false;
  // 侧栏右推：抽屉在下层，首页整体右移（对齐小程序 contentX / contentCornerRadius）
  @State drawerWidth: number = 280;
  private drawerShift(): number {
    return this.drawerOpen ? this.drawerWidth : 0;
  }
  /** 侧栏展开时首页内容层上下各让出的高度（vp）：顶部让到状态栏下方，底部同高对称，形成明显的浮起卡片 */
  private drawerInsetVp(): number {
    if (!this.drawerOpen) {
      return 0;
    }
    const statusBar: number = this.safeTopStorage > 0 ? this.safeTopStorage : 38.9;
    // 状态栏高度 + 一点缝隙（16rpx 约 9vp），保证卡片顶边落在状态栏下方
    return Math.round(statusBar + this.rpx(16));
  }

  /** 打开左侧栏的统一入口：附带与设置页「震动反馈」一致档位的触感 */
  private openDrawer(): void {
    if (this.drawerOpen) {
      return;
    }
    this.drawerOpen = true;
    Haptics.play();
  }

  /**
   * 首页横向手势结束：
   * 右滑（dx>0）→ 打开左侧栏；左滑（dx<0）→ 打开会话设置页面。
   * 位移需 ≥64vp 且以横向为主，避免与 Scroll 的竖向滚动互相误触。
   */
  private onHomeSwipeEnd(event: GestureEvent): void {
    const dx: number = event.offsetX;
    const dy: number = event.offsetY;
    if (Math.abs(dx) < 64 || Math.abs(dx) < Math.abs(dy) * 1.2) {
      return;
    }
    if (dx > 0) {
      this.openDrawer();
      return;
    }
    // 左滑：侧栏展开时先收起，否则打开设置（与左侧栏「设置」同一页）
    if (this.drawerOpen) {
      this.drawerOpen = false;
      Haptics.play();
      return;
    }
    Haptics.play();
    this.pageStack.pushPathByName('app-settings', null);
  }

  /** 兼容旧入口：右滑结束 */
  private onDrawerSwipeEnd(event: GestureEvent): void {
    this.onHomeSwipeEnd(event);
  }
  @State manualSheetOpen: boolean = false;
  /** 配对按钮屏幕左边缘（用于把菜单水平居中） */
  @State private pairBtnX: number = 0;
  @State manualText: string = '';
  @State manualHint: string = '';
  @StorageLink('keyboardHeightVp') keyboardHeightVp: number = 0;
  @State hostSheetOpen: boolean = false;
  @State hostEditMode: boolean = false;
  /** 编辑模式下勾选的主机 id（多选删除，对齐小程序 host-select） */
  @State hostSelectedIds: string[] = [];
  /** 当前编辑表单对应的主机 id（空 = 编辑当前连接主机） */
  @State editingGatewayId: string = '';
  @State hostEditOpen: boolean = false;
  @State hostDeleteOpen: boolean = false;
  @State editAlias: string = '';
  @State editKind: string = 'desktop';
  @State pairMenuOpen: boolean = false;
  /** 配对钮按压光效（hdsEffect 点光源 + 按压阴影） */
  @State private pairLight: hdsEffect.PointLightSourceType = hdsEffect.PointLightSourceType.NONE;
  @State private pairShadow: hdsEffect.PressShadowType = hdsEffect.PressShadowType.NONE;
  /** 会话设置钮按压光效 */
  @State private setLight: hdsEffect.PointLightSourceType = hdsEffect.PointLightSourceType.NONE;
  @State private setShadow: hdsEffect.PressShadowType = hdsEffect.PressShadowType.NONE;



  @State kindMenuOpen: boolean = false;
  @State wsFilter: string = 'all';
  @State wsMenuOpen: boolean = false;
  @State wsCardW: number = 0;
  @State wsCardH: number = 0;
  // 全部会话视图里已展开的工作区分区（对齐小程序 expandedSectionIds）
  @State expandedSectionIds: string[] = [];
  // 最近会话 / 单个工作区视图是否展开到全部（对齐小程序 recentExpanded）
  @State recentExpanded: boolean = false;
  // 会话长按菜单 / 重命名 / 归档（对齐小程序 session-menu）
  @State sessionMenuOpen: boolean = false;
  @State sessionMenuId: string = '';
  @State renameSessionOpen: boolean = false;
  @State renameSessionId: string = '';
  @State renameValue: string = '';
  /** 批量归档确认：长按单条或「多选会话」共用；空数组 = 未打开 */
  @State archiveConfirmIds: string[] = [];
  /** 会话多选模式（长按菜单「多选会话」进入，可一次归档多个） */
  @State sessionSelectionMode: boolean = false;
  @State selectedSessionIds: string[] = [];
  /** 全部会话：按最近活动跨工作区排序（false = 按工作区分组） */
  @State sessionsSortByActivity: boolean = false;
  // 最近一次长按时间：抬手后的点按要忽略，避免长按又顺带打开会话
  private sessionLongPressAt: number = 0;
  // 长按检测（自己做计时，不走手势仲裁，避免被 Scroll 抢走）
  private pressTimer: number = -1;
  private pressX: number = 0;
  private pressY: number = 0;
  // 本次长按的落点（vp），菜单据此定位：水平居中、纵向跟手
  private menuPressY: number = 0;
  @State dirSheetOpen: boolean = false;
  @State dirError: string = '';
  @State dirLoading: boolean = false;
  @State dirShowHidden: boolean = false;
  @State dirCreatingWs: boolean = false;
  @State dirCreatingDir: boolean = false;
  @State dirNewFolderOpen: boolean = false;
  @State dirNewFolderName: string = '';
  @State dirNewFolderError: string = '';
  @State dirJumpOpen: boolean = false;
  @State dirJumpValue: string = '';
  @State dirJumpError: string = '';
  @State dirLocationsOpen: boolean = false;
  // 首屏是否还需要跳到网关家目录（对齐小程序 openDirSheet）
  private dirAutoHome: boolean = false;
  @StorageLink('dirEntries') @Watch('onDirEntriesChanged') dirEntries: DirEntry[] = [];
  @StorageLink('dirCurrent') dirCurrent: string = '';
  @StorageLink('dirCrumbs') dirCrumbs: DirCrumb[] = [];
  @StorageLink('dirHome') dirHome: string = '';
  @StorageLink('workspaces') @Watch('onWorkspacesChanged') workspaces: WorkspaceRow[] = [];
  /** 实验性：导入 DeepSeek 会话记录（设置页开关控制抽屉入口） */
  @StorageLink('deepseekImportEnabled') deepseekImportEnabled: boolean = false;
  @StorageLink('hostAlias') hostAlias: string = '';
  // 网关判定保存的设备凭据失效（握手 401）后置位：界面据此提示重新配对，而不是假装没有主机
  @StorageLink('gatewayCredentialRejected') credentialRejected: boolean = false;
  // 已保存主机快照（未连接时也要显示，见 refreshSavedHosts）
  @State savedHosts: SavedGateway[] = [];
  @StorageLink('transportKind') transportKind: string = '';
  /** 当前业务通道：WebRTC（active）或 WebSocket（其余情况） */
  @StorageLink('webRtcState') webRtcState: string = 'websocket';
  @State rowY: number = 0;
  @State rowH: number = 0;
  @State sheetHint: string = '';
  @StorageLink('safeTopVp') safeTopStorage: number = 0;
  @StorageLink('safeBottomVp') safeBottomStorage: number = 0;

  private get safeTop(): number {
    return this.safeTopStorage > 0 ? this.safeTopStorage : 34;
  }

  private get safeBottom(): number {
    return this.safeBottomStorage > 0 ? this.safeBottomStorage : 20;
  }
  @Consume('pageStack') pageStack: NavPathStack;

  private bg(): string {
    return '#141518';
  }

  /** 首页恒为深海深色背景：状态栏内容强制白色（浅色主题下系统会重置成黑，需显式覆盖）。
   *  颜色由 StatusBarStyle 按「首页可见 → 白 / 其它页面跟随主题」统一决定，
   *  切主题、系统配色变化、回前台都会重新写回，避免出现深海背景配黑字。 */
  private applyStatusBarWhite(): void {
    StatusBarStyle.setRoute(STATUS_BAR_HOME_ROUTE);
  }

  /** 切换浅色/深色后系统会重刷状态栏（浅色下变黑字），首页背景始终是深海深色，立刻改回白字 */
  onIsDarkChanged(): void {
    this.applyStatusBarWhite();
  }

  private navPad(): Length {
    return 16;
  }

  private workspacePath(): string {
    for (const item of this.sessions) {
      if (item.cwd.length > 0) {
        return item.cwd;
      }
    }
    return '~/workspace/dsh';
  }

  /** rpx → vp：小程序 750rpx = 屏宽，这里按同一比例换算字号/尺寸 */
  private rpx(value: number): number {
    try {
      const screenW: number = this.getUIContext().px2vp(display.getDefaultDisplaySync().width);
      return value * screenW / 750;
    } catch (err) {
      return value * 0.53;
    }
  }

  /** 菜单行宽：约 52% 屏宽（190~232） */
  /**
   * 选择工作区菜单宽度（对齐小程序 home.js 的弹窗布局）：
   *   width = min(240, max(200, screenW * 0.6), screenW - 16)
   */
  private wsMenuWidth(): number {
    try {
      const screenW: number = this.getUIContext().px2vp(display.getDefaultDisplaySync().width);
      return Math.min(240, Math.max(200, screenW * 0.6), screenW - 16);
    } catch (err) {
      return 232;
    }
  }

  /** 菜单高度估算（行高 84rpx + 内容上下 16rpx） */
  private wsMenuHeight(): number {
    const rows: number = 2 + 1 + this.workspaces.length;
    return rows * this.rpx(84) + this.rpx(32);
  }

  private workspaceTitle(): string {
    if (this.wsFilter === 'all') {
      return '全部会话';
    }
    if (this.wsFilter === 'ungrouped') {
      return '未分组';
    }
    for (const ws of this.workspaces) {
      if (ws.workspaceId === this.wsFilter) {
        return ws.title;
      }
    }
    return this.gatewayName.length > 0 ? this.gatewayName : 'DSH 工作区';
  }

  private workspaceSubtitle(): string {
    if (this.wsFilter === 'all') {
      return this.visibleSessions().length + ' 个会话';
    }
    if (this.wsFilter === 'ungrouped') {
      return '不属于任何工作区';
    }
    for (const ws of this.workspaces) {
      if (ws.workspaceId === this.wsFilter) {
        return ws.path.length > 0 ? ws.path : ws.title;
      }
    }
    return this.workspacePath();
  }

  private timeLabel(updatedAt: number): string {
    if (updatedAt <= 0) {
      return '';
    }
    const delta: number = Date.now() - updatedAt;
    const min: number = Math.floor(delta / 60000);
    if (min < 1) {
      return '刚刚';
    }
    if (min < 60) {
      return min + ' 分钟前';
    }
    const hour: number = Math.floor(min / 60);
    if (hour < 24) {
      return hour + ' 小时前';
    }
    return Math.floor(hour / 24) + ' 天前';
  }

  private statusText(): string {
    if (this.connection === 'connected') {
      return '已连接';
    }
    if (this.connection === 'connecting') {
      return '连接中';
    }
    return '未连接';
  }

  private statusColor(): string {
    if (this.connection === 'connected') {
      return '#34C759';
    }
    if (this.connection === 'connecting') {
      return '#FF9500';
    }
    return 'rgba(255,255,255,0.45)';
  }

  private inWorkspace(item: SessionSummary): boolean {
    if (this.wsFilter === 'all') {
      return true;
    }
    if (this.wsFilter === 'ungrouped') {
      for (const ws of this.workspaces) {
        if (ws.sessionIds.indexOf(item.id) >= 0) {
          return false;
        }
      }
      return true;
    }
    for (const ws of this.workspaces) {
      if (ws.workspaceId === this.wsFilter) {
        return ws.sessionIds.indexOf(item.id) >= 0;
      }
    }
    return true;
  }

  /**
   * 会话列表可见集：先按工作区筛选，再剔掉空会话。
   * 空会话 = 新建之后还没发过消息（host 的 blank 标记），dsh 端列表同样不显示它，
   * 否则每点一次「新建会话」都会在首页多出一条只有 id 的空记录。
   */
  private visibleSessions(): SessionSummary[] {
    const scoped: SessionSummary[] = [];
    for (const item of this.sessions) {
      if (item.blank) {
        continue;
      }
      if (this.inWorkspace(item)) {
        scoped.push(item);
      }
    }
    return scoped;
  }

  private filtered(): SessionSummary[] {
    const scoped: SessionSummary[] = this.visibleSessions();
    const key: string = this.search.trim().toLowerCase();
    if (key.length === 0) {
      return scoped;
    }
    const out: SessionSummary[] = [];
    for (const item of scoped) {
      const title: string = item.title.length > 0 ? item.title : item.id;
      if (title.toLowerCase().indexOf(key) >= 0) {
        out.push(item);
      }
    }
    return out;
  }

  private sessionTitle(item: SessionSummary): string {
    if (item.title.length > 0) {
      return item.title;
    }
    return '新会话';
  }

  private screenWidthVp(): number {
    try {
      return this.getUIContext().px2vp(display.getDefaultDisplaySync().width);
    } catch (err) {
      return 360;
    }
  }

  private screenHeightVp(): number {
    try {
      return this.getUIContext().px2vp(display.getDefaultDisplaySync().height);
    } catch (err) {
      return 780;
    }
  }

  /** 长按会话：记录目标会话，菜单锚点固定在屏幕正中弹出 */
  private openSessionMenu(item: SessionSummary): void {
    this.sessionMenuId = item.id;
    this.sessionMenuOpen = true;
  }

  private cancelPressTimer(): void {
    if (this.pressTimer >= 0) {
      clearTimeout(this.pressTimer);
      this.pressTimer = -1;
    }
  }

  /** 手指按住不动 1s 视为长按：不参与手势仲裁，Scroll 不会抢走 */
  private handleRowTouch(event: TouchEvent, item: SessionSummary): void {
    if (this.sessionSelectionMode) {
      return;
    }
    if (event.type === TouchType.Down) {
      this.cancelPressTimer();
      const touch = event.touches.length > 0 ? event.touches[0] : undefined;
      this.pressX = touch !== undefined ? touch.x : 0;
      this.pressY = touch !== undefined ? touch.y : 0;
      this.menuPressY = touch !== undefined ? touch.windowY : this.menuPressY;
      this.pressTimer = setTimeout(() => {
        this.pressTimer = -1;
        this.sessionLongPressAt = Date.now();
        this.openSessionMenu(item);
      }, 1000);
      return;
    }
    if (event.type === TouchType.Move) {
      const touch = event.touches.length > 0 ? event.touches[0] : undefined;
      const dx: number = touch !== undefined ? Math.abs(touch.x - this.pressX) : 0;
      const dy: number = touch !== undefined ? Math.abs(touch.y - this.pressY) : 0;
      if (dx > 10 || dy > 10) {
        this.cancelPressTimer();
      }
      return;
    }
    // Up / Cancel
    this.cancelPressTimer();
  }

  /**
   * 菜单锚点：只做**水平居中**（纵向跟随长按位置，不上下居中）。
   * 实测系统菜单宽约 173vp（4 项时高度约 150vp）；锚点 x 取"屏幕中心 - 菜单半宽"，
   * 纵向由 bindMenu 从锚点展开，实测菜单顶边 ≈ 锚点 y - 140；贴边时由系统自己翻转/夹取。
   */
  private menuAnchorX(): number {
    return Math.max(0, this.screenWidthVp() / 2 - 78);
  }

  private menuAnchorY(): number {
    const y: number = this.menuPressY + 140;
    return Math.min(y, Math.max(0, this.screenHeightVp() - 120));
  }

  private menuSession(): SessionSummary | undefined {
    for (const one of this.sessions) {
      if (one.id === this.sessionMenuId) {
        return one;
      }
    }
    return undefined;
  }

  private onSessionMenuAction(action: string): void {
    const item: SessionSummary | undefined = this.menuSession();
    this.sessionMenuOpen = false;
    if (item === undefined) {
      return;
    }
    if (action === 'copy-id') {
      this.copySessionId(item.id);
    } else if (action === 'pin') {
      this.togglePin(item);
    } else if (action === 'rename') {
      this.beginRenameSession(item);
    } else if (action === 'select') {
      this.beginSessionSelection(item);
    } else if (action === 'archive') {
      this.beginArchiveSession(item);
    }
  }

  /**
   * 置顶 / 取消置顶（对齐 iOS：写 Host 的 workspace 控制器，经网关 session-pin）。
   * 列表顺序与「已置顶」以网关随后广播的 session-pins 为准，本地不做乐观改写。
   */
  private togglePin(item: SessionSummary): void {
    const pinned: boolean = this.isPinned(item.id);
    try {
      const sent: boolean = GatewayClient.get().pinSession(item.id, !pinned);
      if (!sent) {
        this.showToast('置顶失败：未连接到网关');
        return;
      }
      this.showToast(pinned ? '已取消置顶' : '已置顶');
    } catch (err) {
      this.showToast('置顶失败：' + String(err));
    }
  }

  /**
   * 复制会话 ID（对齐 iOS 首页长按菜单的「复制对话 ID」：把会话 ID 原样写进剪贴板）。
   * 复制的是网关会话 ID（SessionSummary.id = sessions 帧的 sessionId），与桌面端/App 里看到的对话 ID 一致。
   */
  private copySessionId(id: string): void {
    if (id.length === 0) {
      this.showToast('复制失败：会话 ID 为空');
      return;
    }
    try {
      const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, id);
      pasteboard.getSystemPasteboard().setData(data).then(() => {
        this.showToast('已复制对话 ID');
      }).catch((err: Error) => {
        this.showToast('复制失败：' + err.message);
      });
    } catch (err) {
      this.showToast('复制失败：' + String(err));
    }
  }

  private showToast(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: message, duration: 2000 });
    } catch (ignored) {
    }
  }

  private beginRenameSession(item: SessionSummary): void {
    this.renameSessionId = item.id;
    this.renameValue = this.sessionTitle(item);
    this.renameSessionOpen = true;
  }

  private beginArchiveSession(item: SessionSummary): void {
    this.archiveConfirmIds = [item.id];
  }

  /** 长按菜单「多选会话」：进入多选，当前行默认勾选 */
  private beginSessionSelection(item: SessionSummary): void {
    this.sessionMenuOpen = false;
    this.sessionSelectionMode = true;
    this.selectedSessionIds = [item.id];
  }

  private exitSessionSelection(): void {
    this.sessionSelectionMode = false;
    this.selectedSessionIds = [];
    this.archiveConfirmIds = [];
  }

  private isSessionSelected(id: string): boolean {
    return this.sessionSelectionMode && this.selectedSessionIds.indexOf(id) >= 0;
  }

  private toggleSessionSelected(id: string): void {
    const next: string[] = [];
    let found: boolean = false;
    for (const one of this.selectedSessionIds) {
      if (one === id) {
        found = true;
      } else {
        next.push(one);
      }
    }
    if (!found) {
      next.push(id);
    }
    this.selectedSessionIds = next;
  }

  private toggleSessionSort(): void {
    this.sessionsSortByActivity = !this.sessionsSortByActivity;
    this.recentExpanded = false;
    try {
      PreferencesStore.get().putBoolean('workspaceSortsAllSessionsByActivity', this.sessionsSortByActivity);
    } catch (ignored) {
    }
  }

  /** 全部会话 / 跨工作区按最近活动：运行中优先 → 最近更新 → sessionId 升序（置顶不参与排序） */
  private activityRows(): SessionSummary[] {
    const out: SessionSummary[] = this.filtered().slice();
    out.sort((a: SessionSummary, b: SessionSummary) => this.compareRecency(a, b));
    return out;
  }

  private beginArchiveSelection(): void {
    if (this.selectedSessionIds.length === 0) {
      return;
    }
    if (this.connection !== 'connected') {
      this.showToast('未连接到网关，无法归档');
      return;
    }
    this.archiveConfirmIds = this.selectedSessionIds.slice();
  }

  /** 会话列表变化：把已归档/不存在的会话从多选与确认集合里剔除，避免归档幽灵 ID */
  onSessionsChangedForSelection(): void {
    if (!this.sessionSelectionMode && this.archiveConfirmIds.length === 0) {
      return;
    }
    const existing: string[] = [];
    for (const one of this.sessions) {
      existing.push(one.id);
    }
    if (this.sessionSelectionMode) {
      const kept: string[] = [];
      for (const id of this.selectedSessionIds) {
        if (existing.indexOf(id) >= 0) {
          kept.push(id);
        }
      }
      if (kept.length !== this.selectedSessionIds.length) {
        this.selectedSessionIds = kept;
      }
    }
    if (this.archiveConfirmIds.length > 0) {
      const keptConfirm: string[] = [];
      for (const id of this.archiveConfirmIds) {
        if (existing.indexOf(id) >= 0) {
          keptConfirm.push(id);
        }
      }
      if (keptConfirm.length !== this.archiveConfirmIds.length) {
        this.archiveConfirmIds = keptConfirm;
      }
    }
  }

  private submitRenameSession(): void {
    const title: string = this.renameValue.trim();
    const id: string = this.renameSessionId;
    if (title.length === 0 || id.length === 0) {
      return;
    }
    this.renameSessionOpen = false;
    this.renameSessionId = '';
    try {
      GatewayClient.get().renameSession(id, title);
    } catch (ignored) {
    }
    // 兜底刷新：主机回执也会自动请求一次会话列表（对齐小程序 500ms 后 requestSessions）
    setTimeout(() => {
      SessionStore.get().refreshSessionsNow();
    }, 500);
  }

  private submitArchiveSession(): void {
    const ids: string[] = this.archiveConfirmIds.slice().sort();
    this.archiveConfirmIds = [];
    if (ids.length === 0) {
      return;
    }
    let sentCount: number = 0;
    for (const id of ids) {
      try {
        if (GatewayClient.get().archiveSession(id)) {
          sentCount += 1;
        }
      } catch (ignored) {
      }
    }
    if (sentCount > 0) {
      this.sessionSelectionMode = false;
      this.selectedSessionIds = [];
    }
    if (sentCount < ids.length) {
      this.showToast('有 ' + (ids.length - sentCount).toString() + ' 个会话归档失败，请检查连接后重试');
    }
    // 兜底刷新（同上）
    setTimeout(() => {
      SessionStore.get().refreshSessionsNow();
    }, 500);
  }

  private sessionMeta(item: SessionSummary): string {
    // 对齐小程序 .session-sub：sessionId 前 16 位，等宽字体
    return item.id.substring(0, 16);
  }

  /** 排序：运行中优先 → 最近更新 → sessionId 升序（对齐小程序 compareSessionRecency） */
  private compareRecency(a: SessionSummary, b: SessionSummary): number {
    const runDiff: number = (b.running ? 1 : 0) - (a.running ? 1 : 0);
    if (runDiff !== 0) {
      return runDiff;
    }
    const timeDiff: number = b.updatedAt - a.updatedAt;
    if (timeDiff !== 0) {
      return timeDiff;
    }
    return a.id < b.id ? -1 : (a.id > b.id ? 1 : 0);
  }

  /** 置顶会话 → 顺序（最近置顶在前，对齐网关 pinnedSessionIds 与 iOS pin rank） */
  private pinRanks(): Map<string, number> {
    const ranks: Map<string, number> = new Map<string, number>();
    for (let i = 0; i < this.pinnedSessionIds.length; i++) {
      const id: string = this.pinnedSessionIds[i];
      if (!ranks.has(id)) {
        ranks.set(id, i);
      }
    }
    return ranks;
  }

  /** 置顶集合签名：拼进 ForEach key，置顶变化时整表按新顺序重建 */
  private pinsSignature(): string {
    return this.pinnedSessionIds.join(',');
  }

  private isPinned(id: string): boolean {
    return id.length > 0 && this.pinnedSessionIds.indexOf(id) >= 0;
  }

  private pinnedIn(rows: SessionSummary[]): number {
    let n: number = 0;
    for (const one of rows) {
      if (this.isPinned(one.id)) {
        n += 1;
      }
    }
    return n;
  }

  /** 区内排序：置顶（按置顶顺序）→ 运行中优先 → 最近更新 → sessionId 升序 */
  private sortSessions(input: SessionSummary[]): SessionSummary[] {
    const ranks: Map<string, number> = this.pinRanks();
    const out: SessionSummary[] = input.slice();
    out.sort((a: SessionSummary, b: SessionSummary) => {
      const hasA: boolean = ranks.has(a.id);
      const hasB: boolean = ranks.has(b.id);
      if (hasA !== hasB) {
        return hasA ? -1 : 1;
      }
      if (hasA && hasB) {
        const ra: number = ranks.get(a.id) as number;
        const rb: number = ranks.get(b.id) as number;
        if (ra !== rb) {
          return ra - rb;
        }
      }
      return this.compareRecency(a, b);
    });
    return out;
  }

  /** 分区排序用的代表行：按「运行中优先 → 最近更新」取，置顶不改变分区顺序（对齐 iOS） */
  private bestRecencyRow(rows: SessionSummary[]): SessionSummary {
    let best: SessionSummary = rows[0];
    for (const one of rows) {
      if (this.compareRecency(one, best) < 0) {
        best = one;
      }
    }
    return best;
  }

  /** 分区标题：优先工作区标题，其次路径最后一段（对齐小程序 workspaceSectionTitle） */
  private sectionTitle(ws: WorkspaceRow): string {
    const title: string = ws.title.trim();
    if (title.length > 0) {
      return title;
    }
    const parts: string[] = ws.path.split('/').filter((part: string) => part.length > 0);
    return parts.length > 0 ? parts[parts.length - 1] : '工作区';
  }

  private sectionExpanded(id: string): boolean {
    return this.expandedSectionIds.indexOf(id) >= 0;
  }

  private toggleSection(id: string): void {
    const next: string[] = [];
    let hit: boolean = false;
    for (const item of this.expandedSectionIds) {
      if (item === id) {
        hit = true;
      } else {
        next.push(item);
      }
    }
    if (!hit) {
      next.push(id);
    }
    this.expandedSectionIds = next;
  }

  /** 全部会话：按工作区分区（未分组固定最后），每区默认折叠到 5 条（对齐小程序 displayEntries） */
  private sessionSections(): SessionSection[] {
    const sorted: SessionSummary[] = this.sortSessions(this.filtered());
    const owner: Map<string, string> = new Map<string, string>();
    const titles: Map<string, string> = new Map<string, string>();
    for (const ws of this.workspaces) {
      titles.set(ws.workspaceId, this.sectionTitle(ws));
      for (const id of ws.sessionIds) {
        if (!owner.has(id)) {
          owner.set(id, ws.workspaceId);
        }
      }
    }
    const groups: Map<string, SessionSummary[]> = new Map<string, SessionSummary[]>();
    for (const item of sorted) {
      const sid: string = owner.has(item.id) ? (owner.get(item.id) as string) : SESSION_UNGROUPED;
      const bucket: SessionSummary[] | undefined = groups.get(sid);
      if (bucket === undefined) {
        groups.set(sid, [item]);
      } else {
        bucket.push(item);
      }
    }
    const ids: string[] = [];
    groups.forEach((rows: SessionSummary[], sid: string) => {
      ids.push(sid);
    });
    ids.sort((a: string, b: string) => {
      if (a === SESSION_UNGROUPED) {
        return 1;
      }
      if (b === SESSION_UNGROUPED) {
        return -1;
      }
      const left: SessionSummary[] = groups.get(a) as SessionSummary[];
      const right: SessionSummary[] = groups.get(b) as SessionSummary[];
      // 置顶只改区内顺序，分区仍按最近活动排：这里取非置顶代表行的优先级
      return this.compareRecency(this.bestRecencyRow(left), this.bestRecencyRow(right));
    });
    const out: SessionSection[] = [];
    for (let i = 0; i < ids.length; i++) {
      const sid: string = ids[i];
      const rows: SessionSummary[] = groups.get(sid) as SessionSummary[];
      const expanded: boolean = this.sectionExpanded(sid);
      // 置顶行永远露出（对齐 iOS：collapsedLimit = max(limit, pinned.count)）
      const collapsedLimit: number = Math.max(SESSION_SECTION_LIMIT, this.pinnedIn(rows));
      const shown: SessionSummary[] = expanded ? rows : rows.slice(0, collapsedLimit);
      const remaining: number = rows.length - shown.length;
      out.push({
        id: sid,
        title: titles.has(sid) ? (titles.get(sid) as string) : '未分组',
        rows: rows,
        shown: shown,
        expanded: expanded,
        toggleLabel: remaining > 0 ? (expanded ? '收起' : ('展开其余 ' + remaining + ' 个会话')) : '',
        lastSection: i === ids.length - 1
      });
    }
    return out;
  }

  /** 最近会话 / 单个工作区：默认 12 条（对齐小程序 RECENT_SESSION_LIMIT） */
  /** 最近会话的折叠上限：置顶行永远露出（对齐 iOS：max(limit, pinned.count)） */
  private recentLimit(): number {
    return Math.max(SESSION_RECENT_LIMIT, this.pinnedIn(this.filtered()));
  }

  private recentRows(): SessionSummary[] {
    const sorted: SessionSummary[] = this.sortSessions(this.filtered());
    return this.recentExpanded ? sorted : sorted.slice(0, this.recentLimit());
  }



  /** 扫描二维码图标：15×15 等比设计（四角外沿 + 三个定位框 + 右下四个圆点） */
  @Builder
  scanIcon() {
    Stack() {
      // 四角（只留外沿）
      Column().width(4.6).height(4.6)
        .borderWidth({ left: 1.1, top: 1.1 }).borderColor(this.iconColor())
        .borderRadius({ topLeft: 2.1 })
        .position({ x: 0, y: 0 })
      Column().width(4.6).height(4.6)
        .borderWidth({ right: 1.1, top: 1.1 }).borderColor(this.iconColor())
        .borderRadius({ topRight: 2.1 })
        .position({ x: 10.4, y: 0 })
      Column().width(4.6).height(4.6)
        .borderWidth({ left: 1.1, bottom: 1.1 }).borderColor(this.iconColor())
        .borderRadius({ bottomLeft: 2.1 })
        .position({ x: 0, y: 10.4 })
      Column().width(4.6).height(4.6)
        .borderWidth({ right: 1.1, bottom: 1.1 }).borderColor(this.iconColor())
        .borderRadius({ bottomRight: 2.1 })
        .position({ x: 10.4, y: 10.4 })
      // 三个定位方框
      this.scanFind(2.9, 2.9)
      this.scanFind(7.9, 2.9)
      this.scanFind(2.9, 7.9)
      // 右下四个圆点（与定位框同栅格）
      Circle({ width: 1.85, height: 1.85 }).fill(this.iconColor()).position({ x: 7.9, y: 7.9 })
      Circle({ width: 1.85, height: 1.85 }).fill(this.iconColor()).position({ x: 10.25, y: 7.9 })
      Circle({ width: 1.85, height: 1.85 }).fill(this.iconColor()).position({ x: 7.9, y: 10.25 })
      Circle({ width: 1.85, height: 1.85 }).fill(this.iconColor()).position({ x: 10.25, y: 10.25 })
    }
    .width(15)
    .height(15)
  }

  @Builder
  scanFind(x: number, y: number) {
    Stack() {
      Column().width(4.2).height(4.2)
        .border({ width: 0.9, color: this.iconColor() })
        .borderRadius(0.9)
      Circle({ width: 1.25, height: 1.25 }).fill(this.iconColor())
    }
    .width(4.2)
    .height(4.2)
    .position({ x: x, y: y })
  }

  /**
   * 扫描二维码图标：组件绘制（对齐小程序 .ico-scan）。
   *
   * 不用 scan_white.svg：那份 SVG 依赖根节点 fill="none" 继承，ArkUI 会把其中的
   * 取景框 rect 当成实心填充渲染（框内背景不透明），且右下角小点的填充分组被单独
   * 着色，颜色和描边不一致。这里按小程序几何直接画：
   *   4 个角括号（只画外侧两边）+ 3 个取景框（仅描边 + 中心点）+ 右下 2×2 小点
   * 全部用同一个 color，框内天然透明。
   */
  @Builder
  scanGlyph(size: number, color: string) {
    Stack({ alignContent: Alignment.TopStart }) {
      // 四角括号（11/36 边长、3/36 描边、5/36 外圆角）
      Column()
        .width(size * 11 / 36)
        .height(size * 11 / 36)
        .border({
          width: { top: size * 2.5 / 36, left: size * 2.5 / 36 },
          color: color,
          radius: { topLeft: size * 5 / 36 }
        })
        .position({ x: 0, y: 0 })
      Column()
        .width(size * 11 / 36)
        .height(size * 11 / 36)
        .border({
          width: { top: size * 2.5 / 36, right: size * 2.5 / 36 },
          color: color,
          radius: { topRight: size * 5 / 36 }
        })
        .position({ x: size * 25 / 36, y: 0 })
      Column()
        .width(size * 11 / 36)
        .height(size * 11 / 36)
        .border({
          width: { bottom: size * 2.5 / 36, left: size * 2.5 / 36 },
          color: color,
          radius: { bottomLeft: size * 5 / 36 }
        })
        .position({ x: 0, y: size * 25 / 36 })
      Column()
        .width(size * 11 / 36)
        .height(size * 11 / 36)
        .border({
          width: { bottom: size * 2.5 / 36, right: size * 2.5 / 36 },
          color: color,
          radius: { bottomRight: size * 5 / 36 }
        })
        .position({ x: size * 25 / 36, y: size * 25 / 36 })

      // 三个取景框：10/36 边长、2/36 描边、2/36 圆角，内部透明 + 3/36 中心点
      this.scanFinder(size, color, size * 7 / 36, size * 7 / 36)
      this.scanFinder(size, color, size * 19 / 36, size * 7 / 36)
      this.scanFinder(size, color, size * 7 / 36, size * 19 / 36)

      // 右下 2×2 小点（3/36 点、2/36 间距、距右/下各 6/36）
      Column()
        .width(size * 3 / 36)
        .height(size * 3 / 36)
        .borderRadius(size / 36)
        .backgroundColor(color)
        .position({ x: size * 20 / 36, y: size * 20 / 36 })
      Column()
        .width(size * 3 / 36)
        .height(size * 3 / 36)
        .borderRadius(size / 36)
        .backgroundColor(color)
        .position({ x: size * 25 / 36, y: size * 20 / 36 })
      Column()
        .width(size * 3 / 36)
        .height(size * 3 / 36)
        .borderRadius(size / 36)
        .backgroundColor(color)
        .position({ x: size * 20 / 36, y: size * 25 / 36 })
      Column()
        .width(size * 3 / 36)
        .height(size * 3 / 36)
        .borderRadius(size / 36)
        .backgroundColor(color)
        .position({ x: size * 25 / 36, y: size * 25 / 36 })
    }
    .width(size)
    .height(size)
  }

  /** 扫描图标里的单个取景框：仅描边 + 中心点（框内透明） */
  @Builder
  scanFinder(size: number, color: string, px: number, py: number) {
    Stack({ alignContent: Alignment.TopStart }) {
      Column()
        .width(size * 10 / 36)
        .height(size * 10 / 36)
        .border({ width: size * 2 / 36, color: color, radius: size * 2 / 36 })
      Column()
        .width(size * 3 / 36)
        .height(size * 3 / 36)
        .borderRadius(size / 36)
        .backgroundColor(color)
        .position({ x: size * 3.5 / 36, y: size * 3.5 / 36 })
    }
    .width(size * 10 / 36)
    .height(size * 10 / 36)
    .position({ x: px, y: py })
  }

  /** 配对菜单里的「扫描二维码」行：图标用组件绘制，其余排版与 menuRow 一致 */
  @Builder
  scanMenuRow(label: string, rowWidth: number) {
    Row({ space: this.rpx(24) }) {
      this.scanGlyph(this.rpx(36), this.iconColor())
      Text(label)
        .fontSize(this.rpx(32))
        .fontColor(this.labelColor())
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
    }
    .width(rowWidth)
    .height(this.rpx(84))
    .padding({ left: this.rpx(48), right: this.rpx(48) })
  }

  /** 系统菜单里的行：完全按小程序 .ws-pop-row 换算（行高84rpx / 图标36rpx / 间距24rpx / 左右48rpx） */
  @Builder
  menuRow(icon: Resource, label: string, selected: boolean, rowWidth: number) {
    Row({ space: this.rpx(24) }) {
      Image(selected ? $r('app.media.check_fill_white') : icon)
        .width(this.rpx(36))
        .height(this.rpx(36))
        .objectFit(ImageFit.Contain)
        .colorFilter(this.iconTint(this.iconColor()))
      Text(label)
        .fontSize(this.rpx(32))
        .fontColor(this.labelColor())
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
    }
    .width(rowWidth)
    .height(this.rpx(84))
    .padding({ left: this.rpx(48), right: this.rpx(48) })
  }

  /** 主机类型菜单内容（系统 Menu 容器；行内图标/字号对齐小程序） */
  @Builder
  kindMenuBuilder() {
    Menu() {
      MenuItem(this.menuRow($r('app.media.host_desktop_white'), '电脑', this.editKind === 'desktop', this.wsMenuWidth()))
        .id('host-kind-desktop')
        .onClick(() => {
          this.editKind = 'desktop';
        })
      MenuItem(this.menuRow($r('app.media.server_white'), '服务器', this.editKind === 'server', this.wsMenuWidth()))
        .id('host-kind-server')
        .onClick(() => {
          this.editKind = 'server';
        })
    }
  }

  /** 添加工作区（系统半模态 bindSheet + ImmersiveMaterial，与「切换主机」同款） */
  @Builder
  dirSheetContent() {
    Stack({ alignContent: Alignment.TopStart }) {
      Column({ space: 0 }) {
        // 抓手（对齐 .dir-sheet-handle：76rpx × 10rpx）
        Column() {
          Column()
            .width(38)
            .height(5)
            .borderRadius(999)
            .backgroundColor(this.isDark ? 'rgba(255,255,255,0.24)' : 'rgba(0,0,0,0.20)')
        }
        .width('100%')
        .height(17)
        .justifyContent(FlexAlign.Center)

        // 头部：新建文件夹（左） / 选择工作区目录（居中） / 取消（右）
        Stack({ alignContent: Alignment.Center }) {
          Text('选择工作区目录')
            .fontSize(17)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.labelColor())
          Row() {
            Row() {
              Image($r('app.media.plus_white'))
                .width(19)
                .height(19)
                .objectFit(ImageFit.Contain)
                .colorFilter(this.iconTint(this.iconColor()))
            }
            .width(36)
            .height(36)
            .borderRadius(18)
            .justifyContent(FlexAlign.Center)
            .backgroundColor(this.isDark ? 'rgba(255,255,255,0.08)' : 'rgba(255,255,255,0.55)')
            .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.14)' : 'rgba(255,255,255,0.85)' })
            .onClick(() => {
              this.dirNewFolderName = '';
              this.dirNewFolderError = '';
              this.dirNewFolderOpen = true;
            })
            Blank()
            Text('取消')
              .fontSize(14)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.labelColor())
              .height(36)
              .padding({ left: 15, right: 15 })
              .borderRadius(999)
              .backgroundColor(this.isDark ? 'rgba(255,255,255,0.08)' : 'rgba(255,255,255,0.55)')
              .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.14)' : 'rgba(255,255,255,0.85)' })
              .onClick(() => {
                this.closeDirSheet();
              })
          }
          .width('100%')
          .height(66)
          .padding({ left: 16, right: 16 })
          .alignItems(VerticalAlign.Center)
        }
        .width('100%')
        .height(66)

        // 位置 + 面包屑 + 编辑路径（对齐 .dir-loc-row）
        Row({ space: 6 }) {
          Row({ space: 4 }) {
            Image($r('app.media.server_white'))
              .width(14)
              .height(14)
              .objectFit(ImageFit.Contain)
              .colorFilter(this.iconTint(this.iconColor()))
            Text('位置')
              .fontSize(12)
              .fontColor(this.labelColor())
          }
          .height(30)
          .padding({ left: 10, right: 10 })
          .borderRadius(999)
          .backgroundColor(this.isDark ? 'rgba(255,255,255,0.08)' : 'rgba(255,255,255,0.55)')
          .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.14)' : 'rgba(255,255,255,0.85)' })
          .onClick(() => {
            this.dirLocationsOpen = true;
          })
          Scroll() {
            Row() {
              ForEach(this.dirCrumbs, (crumb: DirCrumb, index: number) => {
                Row() {
                  if (index > 0) {
                    Text('›')
                      .fontSize(12)
                      .fontColor(this.secondaryLabel())
                      .padding({ left: 2, right: 2 })
                  }
                  Text(this.dirCrumbLabel(crumb))
                    .fontSize(12)
                    .fontColor(index === this.dirCrumbs.length - 1 ? this.labelColor() : this.secondaryLabel())
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .constraintSize({ maxWidth: 130 })
                    .height(26)
                    .padding({ left: 6, right: 6 })
                    .borderRadius(7)
                    .backgroundColor(index === this.dirCrumbs.length - 1 ? (this.isDark ? 'rgba(255,255,255,0.10)' : 'rgba(0,0,0,0.06)') : 'rgba(0,0,0,0)')
                    .onClick(() => {
                      if (index !== this.dirCrumbs.length - 1) {
                        this.browseDirs(crumb.path);
                      }
                    })
                }
              }, (crumb: DirCrumb) => crumb.path)
            }
            .height(30)
            .padding({ left: 2, right: 2 })
            .alignItems(VerticalAlign.Center)
            // 路径短时也保持左对齐（Scroll 子内容默认会居中）
            .constraintSize({ minWidth: '100%' })
          }
          .layoutWeight(1)
          .height(30)
          .scrollable(ScrollDirection.Horizontal)
          .scrollBar(BarState.Off)
          .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
          Row() {
            Image($r('app.media.pencil_edit_white'))
              .width(14)
              .height(14)
              .objectFit(ImageFit.Contain)
              .fillColor(this.iconColor())
          }
          .width(30)
          .height(30)
          .borderRadius(15)
          .justifyContent(FlexAlign.Center)
          .backgroundColor(this.isDark ? 'rgba(255,255,255,0.08)' : 'rgba(255,255,255,0.55)')
          .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.14)' : 'rgba(255,255,255,0.85)' })
          .onClick(() => {
            this.dirJumpValue = this.dirCurrent;
            this.dirJumpError = '';
            this.dirJumpOpen = true;
          })
        }
        .width('100%')
        .padding({ left: 16, right: 16 })
        .alignItems(VerticalAlign.Center)

        // 显示隐藏文件（对齐 .dir-filter-row）
        Row() {
          Row({ space: 4 }) {
            Text('显示隐藏文件')
              .fontSize(11)
              .fontColor(this.dirShowHidden ? this.labelColor() : this.secondaryLabel())
            if (!this.dirShowHidden && this.dirHiddenCount() > 0) {
              Text(this.dirHiddenCount().toString())
                .fontSize(10)
                .fontColor(this.secondaryLabel())
                .padding({ left: 4, right: 4 })
                .borderRadius(999)
                .backgroundColor(this.isDark ? 'rgba(255,255,255,0.10)' : 'rgba(0,0,0,0.06)')
            }
          }
          .height(24)
          .padding({ left: 8, right: 8 })
          .borderRadius(999)
          .backgroundColor(this.dirShowHidden ? (this.isDark ? 'rgba(255,255,255,0.12)' : 'rgba(0,0,0,0.08)') : (this.isDark ? 'rgba(255,255,255,0.04)' : 'rgba(255,255,255,0.40)'))
          .onClick(() => {
            this.dirShowHidden = !this.dirShowHidden;
          })
        }
        .width('100%')
        .justifyContent(FlexAlign.End)
        .padding({ left: 16, right: 16 })
        .margin({ top: 6 })

        // 目录列表（对齐 .dir-body / .dir-list-card）
        Scroll() {
          Column() {
            Column() {
            if (this.dirLoading) {
              Row({ space: 10 }) {
                LoadingProgress()
                  .width(20)
                  .height(20)
                  .color(this.iconColor())
                Text('正在读取远程目录…')
                  .fontSize(15)
                  .fontColor(this.secondaryLabel())
              }
              .width('100%')
              .justifyContent(FlexAlign.Center)
              .padding({ top: 40, bottom: 40 })
            } else if (this.dirError.length > 0) {
              Text(this.dirError)
                .fontSize(13)
                .fontColor('#FF8A8A')
                .width('100%')
                .padding({ top: 30, bottom: 30 })
                .textAlign(TextAlign.Center)
            } else {
              if (this.dirParentPath().length > 0) {
                this.dirEntryRow('..', '返回上一级', false, this.dirParentPath())
                if (this.dirVisible().length > 0) {
                  this.dirDividerRow()
                }
              }
              ForEach(this.dirVisible(), (entry: DirEntry, index: number) => {
                this.dirEntryRow(entry.name, entry.hidden ? '隐藏目录' : '', entry.hidden, entry.path)
                if (index < this.dirVisible().length - 1) {
                  this.dirDividerRow()
                }
              }, (entry: DirEntry) => entry.path)
              if (this.dirVisible().length === 0) {
                Text(this.dirEntries.length > 0 ? '没有可显示的目录，打开“显示隐藏文件”查看' : '此目录为空')
                  .fontSize(13)
                  .fontColor(this.secondaryLabel())
                  .lineHeight(20)
                  .width('100%')
                  .textAlign(TextAlign.Center)
                  .padding({ top: 32, bottom: 32 })
              }
            }
          }
          .width('100%')
          .padding({ left: 8, right: 8, top: 5, bottom: 5 })
          .backgroundColor(this.isDark ? 'rgba(255,255,255,0.06)' : 'rgba(255,255,255,0.45)')
          .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.10)' : 'rgba(255,255,255,0.80)' })
            .borderRadius(16)
            .margin({ top: 10, bottom: 4 })
            }
            .width('100%')
            // 内容不足一屏时也靠上，不垂直居中
            .constraintSize({ minHeight: '100%' })
            .justifyContent(FlexAlign.Start)
            .padding({ left: 12, right: 12 })
        }
        .layoutWeight(1)
        .width('100%')
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })

        // 底部：当前路径 + 在当前目录创建工作区（对齐 .dir-create-bar）
        Column() {
          Text(this.dirCurrent.length > 0 ? this.dirCurrent : '选择要添加为工作区的目录')
            .fontSize(12)
            .fontColor(this.secondaryLabel())
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
            .textAlign(TextAlign.Center)
            .margin({ bottom: 8 })
          Row({ space: 6 }) {
            if (this.dirCreatingWs) {
              LoadingProgress()
                .width(15)
                .height(15)
                .color(this.iconColor())
            } else {
              Image($r('app.media.plus_white'))
                .width(15)
                .height(15)
                .objectFit(ImageFit.Contain)
                .colorFilter(this.iconTint(this.iconColor()))
            }
            Text(this.dirCreatingWs ? '正在创建…' : '在当前目录创建工作区')
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.labelColor())
          }
          .width('100%')
          .height(42)
          .justifyContent(FlexAlign.Center)
          .borderRadius(14)
          .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.30)' : 'rgba(0,0,0,0.18)' })
          .backgroundColor('rgba(0,0,0,0)')
          .enabled(this.dirCurrent.length > 0 && !this.dirCreatingWs && !this.dirLoading)
          .opacity(this.dirCurrent.length > 0 && !this.dirCreatingWs && !this.dirLoading ? 1 : 0.45)
          .onClick(() => {
            this.createWorkspaceHere();
          })
          if (this.dirCreatingDir) {
            Row({ space: 7 }) {
              LoadingProgress()
                .width(12)
                .height(12)
                .color(this.iconColor())
              Text('正在创建文件夹…')
                .fontSize(12)
                .fontColor(this.secondaryLabel())
            }
            .width('100%')
            .justifyContent(FlexAlign.Center)
            .margin({ top: 8 })
          }
        }
        .width('100%')
        .padding({ left: 20, right: 20, top: 9 })
        .alignItems(HorizontalAlign.Center)
      }
      .width('100%')
      .height('100%')
      .padding({ bottom: 8 })
      // 角标弹窗放在弹层内部，避免被半模态层级遮挡
      if (this.dirNewFolderOpen) {
        this.dirNewFolderPrompt()
      }
      if (this.dirJumpOpen) {
        this.dirJumpPrompt()
      }
      if (this.dirLocationsOpen) {
        this.dirLocationsPrompt()
      }
    }
    .width('100%')
    .height('100%')
  }

  /** 目录行（对齐小程序 .dir-row） */
  @Builder
  dirEntryRow(name: string, sub: string, hidden: boolean, path: string) {
    Row() {
      Row() {
        Image($r('app.media.workspace_folder_white'))
          .width(21)
          .height(21)
          .objectFit(ImageFit.Contain)
          .colorFilter(this.iconTint(this.iconColor()))
          .opacity(hidden ? 0.86 : 1)
      }
      .width(29)
      .justifyContent(FlexAlign.Center)
      Column() {
        Text(name)
          .fontSize(16)
          .fontColor(this.labelColor())
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
        if (sub.length > 0) {
          Text(sub)
            .fontSize(12)
            .fontColor(this.secondaryLabel())
            .maxLines(1)
            .margin({ top: 1 })
            .width('100%')
        }
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      .margin({ left: 6 })
      Image($r('app.media.ic_dir_chevron_mist'))
        .width(16)
        .height(16)
        .colorFilter(this.iconTint(this.iconColorSecondary()))
        .opacity(0.92)
    }
    .width('100%')
    .padding({ top: 11, bottom: 11, left: 8, right: 8 })
    .borderRadius(10)
    .onClick(() => {
      if (this.dirLoading || path.length === 0) {
        return;
      }
      this.browseDirs(path);
    })
  }

  /** 目录分隔线（对齐小程序 .dir-divider） */
  @Builder
  dirDividerRow() {
    Row() {
      Row()
        .width('100%')
        .height(0.5)
        .backgroundColor(this.isDark ? 'rgba(255,255,255,0.08)' : 'rgba(0,0,0,0.06)')
    }
    .width('100%')
    .padding({ left: 54 })
  }

  /** 新建文件夹弹窗（对齐小程序 .dir-prompt-sheet） */
  @Builder
  dirNewFolderPrompt() {
    Stack({ alignContent: Alignment.Center }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('rgba(0,0,0,0.45)')
        .onClick(() => {
          this.dirNewFolderOpen = false;
        })
      Column() {
        Text('新建文件夹')
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.labelColor())
          .width('100%')
        Text('将在当前目录中创建一个新的子文件夹。')
          .fontSize(12)
          .fontColor(this.secondaryLabel())
          .lineHeight(18)
          .width('100%')
          .margin({ top: 5 })
        TextInput({ text: this.dirNewFolderName, placeholder: '文件夹名称' })
          .caretStyle({ width: 1 })
          .height(42)
          .margin({ top: 13 })
          .padding({ left: 12, right: 12 })
          .borderRadius(9)
          .backgroundColor(this.isDark ? 'rgba(255,255,255,0.10)' : 'rgba(0,0,0,0.06)')
          .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.18)' : 'rgba(255,255,255,0.85)' })
          .fontSize(14)
          .fontColor(this.labelColor())
          .placeholderColor(this.secondaryLabel())
          .onChange((value: string) => {
            this.dirNewFolderName = value;
            this.dirNewFolderError = '';
          })
        if (this.dirNewFolderError.length > 0) {
          Text(this.dirNewFolderError)
            .fontSize(12)
            .fontColor('#FF8A8A')
            .width('100%')
            .margin({ top: 6 })
        }
        Row({ space: 10 }) {
          Button('取消')
            .layoutWeight(1)
            .height(42)
            .fontSize(14)
            .fontColor(this.labelColor())
            .backgroundColor(this.isDark ? 'rgba(255,255,255,0.08)' : 'rgba(255,255,255,0.55)')
            .borderRadius(9)
            .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.16)' : 'rgba(255,255,255,0.85)' })
            .onClick(() => {
              this.dirNewFolderOpen = false;
            })
          Button(this.dirCreatingDir ? '正在创建…' : '创建')
            .layoutWeight(1)
            .height(42)
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.labelColor())
            .backgroundColor('rgba(0,0,0,0)')
            .borderRadius(9)
            .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.30)' : 'rgba(0,0,0,0.18)' })
            .enabled(!this.dirCreatingDir)
            .opacity(this.dirCreatingDir ? 0.7 : 1)
            .onClick(() => {
              this.confirmNewFolder();
            })
        }
        .width('100%')
        .margin({ top: 14 })
      }
      .width(310)
      .padding({ left: 18, right: 18, top: 20, bottom: 14 })
      .borderRadius(16)
      // 玻璃材质对齐会话设置弹窗：半透明底 + 亮边 + 背景模糊
      .backgroundColor(this.isDark ? 'rgba(30,33,40,0.72)' : 'rgba(255,255,255,0.90)')
      .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.22)' : 'rgba(255,255,255,0.85)' })
      .backdropBlur(16)
      .shadow({ radius: 24, color: 'rgba(3,14,30,0.26)', offsetY: 6 })
    }
    .width('100%')
    .height('100%')
  }

  /** 编辑路径弹窗（对齐小程序 .dir-prompt-sheet） */
  @Builder
  dirJumpPrompt() {
    Stack({ alignContent: Alignment.Center }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('rgba(0,0,0,0.45)')
        .onClick(() => {
          this.dirJumpOpen = false;
        })
      Column() {
        Text('编辑路径')
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.labelColor())
          .width('100%')
        Text('输入绝对路径，例如 /Users/… 或 D:/…')
          .fontSize(12)
          .fontColor(this.secondaryLabel())
          .lineHeight(18)
          .width('100%')
          .margin({ top: 5 })
        TextInput({ text: this.dirJumpValue, placeholder: '输入绝对路径' })
          .caretStyle({ width: 1 })
          .height(42)
          .margin({ top: 13 })
          .padding({ left: 12, right: 12 })
          .borderRadius(9)
          .backgroundColor(this.isDark ? 'rgba(255,255,255,0.10)' : 'rgba(0,0,0,0.06)')
          .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.18)' : 'rgba(255,255,255,0.85)' })
          .fontSize(14)
          .fontColor(this.labelColor())
          .placeholderColor(this.secondaryLabel())
          .onChange((value: string) => {
            this.dirJumpValue = value;
            this.dirJumpError = '';
          })
        if (this.dirJumpError.length > 0) {
          Text(this.dirJumpError)
            .fontSize(12)
            .fontColor('#FF8A8A')
            .width('100%')
            .margin({ top: 6 })
        }
        Row({ space: 10 }) {
          Button('取消')
            .layoutWeight(1)
            .height(42)
            .fontSize(14)
            .fontColor(this.labelColor())
            .backgroundColor(this.isDark ? 'rgba(255,255,255,0.08)' : 'rgba(255,255,255,0.55)')
            .borderRadius(9)
            .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.16)' : 'rgba(255,255,255,0.85)' })
            .onClick(() => {
              this.dirJumpOpen = false;
            })
          Button('前往')
            .layoutWeight(1)
            .height(42)
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.labelColor())
            .backgroundColor('rgba(0,0,0,0)')
            .borderRadius(9)
            .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.30)' : 'rgba(0,0,0,0.18)' })
            .onClick(() => {
              this.submitDirJump();
            })
        }
        .width('100%')
        .margin({ top: 14 })
      }
      .width(310)
      .padding({ left: 18, right: 18, top: 20, bottom: 14 })
      .borderRadius(16)
      // 玻璃材质对齐会话设置弹窗：半透明底 + 亮边 + 背景模糊
      .backgroundColor(this.isDark ? 'rgba(30,33,40,0.72)' : 'rgba(255,255,255,0.90)')
      .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.22)' : 'rgba(255,255,255,0.85)' })
      .backdropBlur(16)
      .shadow({ radius: 24, color: 'rgba(3,14,30,0.26)', offsetY: 6 })
    }
    .width('100%')
    .height('100%')
  }

  /** 位置面板：电脑 / 主目录（对齐小程序 .dir-prompt-sheet 位置） */
  @Builder
  dirLocationsPrompt() {
    Stack({ alignContent: Alignment.Center }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('rgba(0,0,0,0.45)')
        .onClick(() => {
          this.dirLocationsOpen = false;
        })
      Column() {
        Text('位置')
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.labelColor())
          .width('100%')
        Scroll() {
          Column() {
            if (this.dirRootPath().length > 0) {
              Row({ space: 10 }) {
                Image($r('app.media.server_white'))
                  .width(18)
                  .height(18)
                  .objectFit(ImageFit.Contain)
                Column() {
                  Text('电脑')
                    .fontSize(14)
                    .fontColor('#F1F4FA')
                    .width('100%')
                  Text(this.dirRootPath())
                    .fontSize(11)
                    .fontColor('rgba(241,244,250,0.40)')
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .width('100%')
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)
              }
              .width('100%')
              .padding({ top: 10, bottom: 10, left: 6, right: 6 })
              .borderRadius(10)
              .onClick(() => {
                this.dirLocationsOpen = false;
                this.browseDirs(this.dirRootPath());
              })
            }
            if (this.dirHome.length > 0) {
              Row({ space: 10 }) {
                Image($r('app.media.workspace_folder_white'))
                  .width(18)
                  .height(18)
                  .objectFit(ImageFit.Contain)
                Column() {
                  Text('主目录')
                    .fontSize(14)
                    .fontColor('#F1F4FA')
                    .width('100%')
                  Text(this.dirHome)
                    .fontSize(11)
                    .fontColor('rgba(241,244,250,0.40)')
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .width('100%')
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)
              }
              .width('100%')
              .padding({ top: 10, bottom: 10, left: 6, right: 6 })
              .borderRadius(10)
              .onClick(() => {
                this.dirLocationsOpen = false;
                this.browseDirs(this.dirHome);
              })
            }
          }
          .width('100%')
          .margin({ top: 8 })
        }
        .constraintSize({ maxHeight: 320 })
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
        Row({ space: 10 }) {
          Button('取消')
            .layoutWeight(1)
            .height(42)
            .fontSize(14)
            .fontColor(this.labelColor())
            .backgroundColor(this.isDark ? 'rgba(255,255,255,0.08)' : 'rgba(255,255,255,0.55)')
            .borderRadius(9)
            .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.16)' : 'rgba(255,255,255,0.85)' })
            .onClick(() => {
              this.dirLocationsOpen = false;
            })
        }
        .width('100%')
        .margin({ top: 14 })
      }
      .width(310)
      .padding({ left: 18, right: 18, top: 20, bottom: 14 })
      .borderRadius(16)
      // 玻璃材质对齐会话设置弹窗：半透明底 + 亮边 + 背景模糊
      .backgroundColor(this.isDark ? 'rgba(30,33,40,0.72)' : 'rgba(255,255,255,0.90)')
      .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.22)' : 'rgba(255,255,255,0.85)' })
      .backdropBlur(16)
      .shadow({ radius: 24, color: 'rgba(3,14,30,0.26)', offsetY: 6 })
    }
    .width('100%')
    .height('100%')
  }

  // ── 添加工作区：数据与交互（对齐小程序 openDirSheet / browseDirs / 弹窗动作）──

  private closeDirSheet(): void {
    this.dirSheetOpen = false;
    this.dirNewFolderOpen = false;
    this.dirJumpOpen = false;
    this.dirLocationsOpen = false;
  }

  private openDirSheet(): void {
    this.wsMenuOpen = false;
    this.dirShowHidden = false;
    this.dirLoading = true;
    this.dirError = '';
    this.dirNewFolderOpen = false;
    this.dirJumpOpen = false;
    this.dirLocationsOpen = false;
    this.dirSheetOpen = true;
    // 对齐小程序：默认落在网关家目录（未知时先请求空路径，拿到 home 后再补一次）
    this.dirAutoHome = true;
    this.browseDirs(this.dirHome.length > 0 ? this.dirHome : '');
  }

  private browseDirs(path: string): void {
    this.dirLoading = true;
    this.dirError = '';
    if (!GatewayClient.get().requestDirectories(path)) {
      this.dirLoading = false;
      this.dirError = '请先连接 flukit Harness';
    }
  }

  private dirVisible(): DirEntry[] {
    const out: DirEntry[] = [];
    for (const entry of this.dirEntries) {
      if (!this.dirShowHidden && entry.hidden) {
        continue;
      }
      out.push(entry);
    }
    out.sort((a: DirEntry, b: DirEntry) => {
      const left: string = a.name.toLowerCase();
      const right: string = b.name.toLowerCase();
      return left < right ? -1 : (left > right ? 1 : 0);
    });
    return out;
  }

  private dirHiddenCount(): number {
    let hidden: number = 0;
    for (const entry of this.dirEntries) {
      if (entry.hidden) {
        hidden += 1;
      }
    }
    return hidden;
  }

  private dirParentPath(): string {
    if (this.dirCrumbs.length < 2) {
      return '';
    }
    return this.dirCrumbs[this.dirCrumbs.length - 2].path;
  }

  private dirRootPath(): string {
    return this.dirCrumbs.length > 0 ? this.dirCrumbs[0].path : '';
  }

  private dirCrumbLabel(crumb: DirCrumb): string {
    if (crumb.path === '/') {
      return '电脑';
    }
    if (this.dirHome.length > 0 && crumb.path === this.dirHome) {
      return '主目录';
    }
    return crumb.name.length > 0 ? crumb.name : crumb.path;
  }

  private confirmNewFolder(): void {
    const name: string = this.dirNewFolderName.trim();
    if (name.length === 0) {
      this.dirNewFolderError = '请输入文件夹名称';
      return;
    }
    this.dirNewFolderError = '';
    this.dirNewFolderName = '';
    this.dirNewFolderOpen = false;
    this.dirCreatingDir = true;
    if (!GatewayClient.get().createDirectory(this.dirCurrent, name)) {
      this.dirCreatingDir = false;
      this.dirError = '请先连接 flukit Harness';
    }
  }

  private submitDirJump(): void {
    let value: string = this.dirJumpValue.trim();
    if (value.length === 0) {
      this.dirJumpError = '请输入绝对路径';
      return;
    }
    if (value === '~') {
      value = this.dirHome;
    } else if (value.indexOf('~/') === 0 || value.indexOf('~\\') === 0) {
      value = this.dirHome + value.slice(1);
    }
    const posix: boolean = value.charAt(0) === '/';
    const windows: boolean = /^[A-Za-z]:[\\/]/.test(value);
    if (!posix && !windows) {
      this.dirJumpError = '请输入以 / 或盘符开头的绝对路径';
      return;
    }
    this.dirJumpError = '';
    this.dirJumpOpen = false;
    this.browseDirs(value);
  }

  private createWorkspaceHere(): void {
    if (this.dirCurrent.length === 0 || this.dirCreatingWs) {
      return;
    }
    this.dirCreatingWs = true;
    if (!GatewayClient.get().createWorkspace(this.dirCurrent)) {
      this.dirCreatingWs = false;
      this.dirError = '请先连接 flukit Harness';
      return;
    }
    // 兜底：网关没回工作区列表时也不要一直停在「正在创建…」
    setTimeout(() => {
      if (this.dirCreatingWs) {
        this.dirCreatingWs = false;
        this.closeDirSheet();
      }
    }, 4000);
  }

  onDirEntriesChanged(): void {
    this.dirLoading = false;
    this.dirCreatingDir = false;
    if (this.dirAutoHome) {
      this.dirAutoHome = false;
      // 网关把空路径解析成根目录时，回到家目录（对齐小程序首屏）
      if (this.dirHome.length > 0 && this.dirCurrent !== this.dirHome && this.dirCrumbs.length <= 1) {
        this.browseDirs(this.dirHome);
      }
    }
  }

  onWorkspacesChanged(): void {
    if (this.dirCreatingWs) {
      this.dirCreatingWs = false;
      this.closeDirSheet();
    }
    this.validateSavedWorkspace();
  }

  /** 上次选的工作区被删掉/改名后不能再停在它上面：列表到手后校验一次，失效就回「全部会话」 */
  private validateSavedWorkspace(): void {
    const current: string = this.wsFilter;
    if (current === 'all' || current === 'ungrouped' || this.workspaces.length === 0) {
      return;
    }
    for (const ws of this.workspaces) {
      if (ws.workspaceId === current) {
        return;
      }
    }
    this.wsFilter = 'all';
    PreferencesStore.get().putString('wsFilter', 'all');
  }

  /** 左侧栏（对齐小程序 drawer：品牌 + 插件 / 自动化任务 + 设置） */
  /** 侧栏底层：抽屉固定在左侧，首页内容右推后露出它（对齐小程序 drawer + home-content-wrap） */
  @Builder
  drawerOverlay() {
    Column() {
        // 品牌
        Row({ space: 6 }) {
          // 品牌硬币：与顶部品牌行同一枚 3D 硬币（可拖动翻转）
          FluKeCoin({ diameter: 32 })
            .translate({ y: -1 })
          // 文字标：与顶部品牌行等高（52×15），侧栏标题高度与主页一致
          Image(this.isDark ? $r('app.media.wordmark_white') : $r('app.media.wordmark_ink'))
            .width(52)
            .height(15)
            .objectFit(ImageFit.Contain)
          // HARNESS 徽章：白底抽屉上用深底白字，与主页顶栏同一规格
          Text('HARNESS')
            .fontSize(9.5)
            .fontWeight(FontWeight.Bold)
            .fontColor(this.isDark ? '#10151F' : '#FFFFFF')
            .backgroundColor(this.isDark ? '#FFFFFF' : '#10151F')
            .borderRadius(4)
            .height(15)
            .padding({ left: 6, right: 6 })
            .textAlign(TextAlign.Center)
            .letterSpacing(0.5)
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
        .padding({ left: this.rpx(24), bottom: this.rpx(32) })

        // Bot 模式（对齐 dsh-mobile：抽屉首项进入 DS-Bot）
        this.drawerItem($r('app.media.bot_drawer_mark'), $r('app.media.bot_drawer_mark_white'), '切换到 Bot 模式', 'bot-home', true)
        // 插件
        this.drawerItem($r('app.media.pinwheel_ink'), $r('app.media.pinwheel_white'), '插件', 'plugins')
        // 自动化任务
        this.drawerItem($r('app.media.automation_ink'), $r('app.media.automation_white'), '自动化任务', 'schedule')
        // 连接器（对齐 iOS：在自动化任务下面）
        this.drawerItem($r('app.media.connector_ink'), $r('app.media.connector_white'), '连接器', 'connectors')
        // 导入 DeepSeek 会话记录（实验性开关开启后才出现）
        if (this.deepseekImportEnabled) {
          this.drawerItem($r('app.media.import_ink'), $r('app.media.import_white'), '导入网页会话', 'deepseek-import')
        }

        Blank()

      }
      .width(this.drawerWidth)
      .height('100%')
      .padding({
        left: this.rpx(36),
        right: this.rpx(36),
        // 小程序：calc(20rpx + safe-area-inset-top) / calc(24rpx + safe-area-inset-bottom)
        top: Math.max(this.safeTopStorage, 38) + this.rpx(20),
        // 底部安全区补足到接近 iOS 手势条高度，避免设置按钮贴底
        bottom: Math.max(this.safeBottomStorage, 30) + this.rpx(24)
      })
      .backgroundColor(this.isDark ? '#181A1F' : '#FFFFFF')
      .alignItems(HorizontalAlign.Start)
      .position({ x: 0, y: 0 })
      // 抽屉自身从左向右展开；关闭时缩回屏外（对齐小程序 translateX(-100%) → 0）
      .translate({ x: this.drawerOpen ? 0 : -this.drawerWidth })
      .animation({ duration: this.drawerInstant ? 0 : 320, curve: Curve.FastOutSlowIn })
  }

  @Builder
  drawerItem(icon: Resource, iconDark: Resource, label: string, route: string, showSwap: boolean = false) {
    Row({ space: this.rpx(20) }) {
      // 深色模式用白色图标资源（SVG 描边色写死）；PNG 再用颜色矩阵染白
      Image(this.isDark ? iconDark : icon)
        .width(this.rpx(44))
        .height(this.rpx(44))
        .objectFit(ImageFit.Contain)
        .colorFilter(this.iconTint(this.isDark ? '#FFFFFF' : '#101318'))
      Text(label)
        .fontSize(this.rpx(34))
        .fontColor(this.isDark ? '#FFFFFF' : '#101318')
        .layoutWeight(1)
      // 模式切换项尾随双箭头（与 Bot 模式抽屉「切换到工作模式」对称）
      if (showSwap) {
        Image(this.isDark ? $r('app.media.mode_swap_dark') : $r('app.media.mode_swap'))
          .width(this.rpx(32))
          .height(this.rpx(39))
          .objectFit(ImageFit.Contain)
          .margin({ left: this.rpx(8) })
      }
    }
    .width('100%')
    .height(this.rpx(104))
    .padding({ left: this.rpx(28), right: this.rpx(28) })
    .borderRadius(this.rpx(24))
    // 按下/悬停高亮：与系统菜单（协作、⋯）同一套 press 反馈
    .hoverEffect(HoverEffect.Highlight)
    .onClick((event: ClickEvent) => {
      // 侧栏每一项都按「设置 → 震动反馈」的档位给一次触感
      Haptics.play();
      this.drawerOpen = false;
      if (route === 'bot-home') {
        // 对齐 iOS：抽屉立即无动画归零 → 以点击点为圆心播放模式波纹 → 无滑动转场切到 Bot 首页
        this.drawerInstant = true;
        startModeWave(event.windowX, event.windowY, this.isDark ? '#17161F' : '#F4F1FA');
        setTimeout(() => {
          // 切模式 = 换根内容（Index 按 botMode 渲染 Bot 首页），不再 push 一层页面
          AppStorage.setOrCreate<string>('botMode', '1');
          try {
            PreferencesStore.get().putString('botMode', '1');
          } catch (ignored) {
          }
          this.drawerInstant = false;
        }, 430);
        return;
      }
      this.pageStack.pushPathByName(route, null);
    })
  }

  /** 选择工作区菜单（系统 Menu 容器 + 分组分割线；行内图标/字号对齐小程序） */
  @Builder
  workspaceMenuBuilder() {
    Menu()
      .menuItemDivider({
        strokeWidth: LengthMetrics.vp(1),
        color: this.separatorColor(),
        startMargin: LengthMetrics.vp(this.rpx(44)),
        endMargin: LengthMetrics.vp(this.rpx(44))
      }) {
      MenuItemGroup() {
        MenuItem(this.menuRow($r('app.media.all_sessions_white'), '全部会话', this.wsFilter === 'all', this.wsMenuWidth()))
          .id('ws-all')
          .onClick(() => {
            this.pickWorkspace('all');
          })
        MenuItem(this.menuRow($r('app.media.tray_white'), '未分组', this.wsFilter === 'ungrouped', this.wsMenuWidth()))
          .id('ws-ungrouped')
          .onClick(() => {
            this.pickWorkspace('ungrouped');
          })
      }
      MenuItemGroup() {
        ForEach(this.workspaces, (ws: WorkspaceRow) => {
          MenuItem(this.menuRow($r('app.media.workspace_folder_white'), ws.title, this.wsFilter === ws.workspaceId, this.wsMenuWidth()))
            .id('ws-' + ws.workspaceId)
            .onClick(() => {
              this.pickWorkspace(ws.workspaceId);
            })
        }, (ws: WorkspaceRow) => ws.workspaceId)
      }
      MenuItemGroup() {
        MenuItem(this.menuRow($r('app.media.plus_white'), '添加工作区', false, this.wsMenuWidth()))
          .id('ws-add')
          .onClick(() => {
            this.openDirSheet();
          })
      }
    }
  }

  /** 选择工作区：切换筛选并重置折叠状态（对齐小程序 expandedSectionIds / recentExpanded），并记住选择 */
  private pickWorkspace(id: string): void {
    this.exitSessionSelection();
    this.wsFilter = id;
    this.wsMenuOpen = false;
    this.expandedSectionIds = [];
    this.recentExpanded = false;
    // 退出 App 再进来仍停在上次选的工作区（之前只在内存里，重启回落「全部会话」）
    PreferencesStore.get().putString('wsFilter', id);
  }


  /**
   * 分区本身的 ForEach key：必须随区内会话的运行状态一起变。
   * ArkUI 只按 key 复用节点——key 不变时，连它内部的 ForEach 都不会重跑，
   * 于是「运行中」这种行内变化永远上不了屏。
   */
  private sectionKey(sec: SessionSection): string {
    let runCount: number = 0;
    let stamp: number = 0;
    for (const row of sec.rows) {
      if (row.running) {
        runCount += 1;
      }
      if (row.updatedAt > stamp) {
        stamp = row.updatedAt;
      }
    }
    return sec.id + '|' + sec.rows.length.toString() + '|' + runCount.toString() + '|'
      + stamp.toString() + '|' + sec.toggleLabel + '|' + this.pinsSignature()
      + '|' + (this.sessionSelectionMode ? 'sel' : '') + this.selectedSessionIds.length.toString();
  }

  /**
   * 会话行的 ForEach key：必须带上会变的状态。
   * ArkUI 的 ForEach 只按 key 复用节点，key 不变就不会重跑 item builder，
   * 于是「运行中 / 时间」这类内容变了界面也不动——这正是手机端状态更新不及时的直接原因。
   */
  private sessionKey(item: SessionSummary): string {
    return item.id + '|' + (item.running ? '1' : '0') + '|' + item.updatedAt.toString() + '|' + item.title
      + '|' + (this.isPinned(item.id) ? 'p' : '') + '|' + this.pinsSignature()
      + '|' + (this.sessionSelectionMode ? 'sel' : '') + (this.isSessionSelected(item.id) ? '1' : '0');
  }

  /** 会话行（对齐小程序 .session-row）：圆点 / 标题 + 等宽 id / 右侧时间 */
  @Builder
  sessionRow(item: SessionSummary, last: boolean) {
    Column() {
      Row({ space: 11 }) {
        if (this.sessionSelectionMode) {
          Stack({ alignContent: Alignment.Center }) {
            if (this.isSessionSelected(item.id)) {
              Circle({ width: 18, height: 18 })
                .fill('#0A84FF')
              Image($r('app.media.check_white'))
                .width(11)
                .height(11)
                .objectFit(ImageFit.Contain)
            } else {
              Circle({ width: 18, height: 18 })
                .fill('rgba(0,0,0,0)')
                .stroke('rgba(255,255,255,0.58)')
                .strokeWidth(1.2)
            }
          }
          .width(18)
          .height(18)
        } else {
          Row() {
            if (item.running) {
              LoadingProgress()
                .width(14)
                .height(14)
                .color('#FFFFFF')
            } else {
              Circle({ width: 7, height: 7 })
                .fill('rgba(255,255,255,0.4)')
            }
          }
          .width(14)
          .height(14)
          .justifyContent(FlexAlign.Center)
        }
        Column({ space: 1 }) {
          Row({ space: 5 }) {
            // 已置顶：标题前一个小图钉（对齐 iOS pin.fill），只随标题行居中，副标题不动
            if (this.isPinned(item.id)) {
              Image($r('app.media.session_pin'))
                .width(11)
                .height(11)
                .objectFit(ImageFit.Contain)
                .draggable(false)
            }
            Text(this.sessionTitle(item))
              .fontSize(14)
              .fontWeight(FontWeight.Medium)
              .fontColor('#FFFFFF')
              .layoutWeight(1)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)
          Text(this.sessionMeta(item))
            .fontSize(10)
            .fontFamily('monospace')
            .fontColor('rgba(255,255,255,0.42)')
            .width('100%')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
        Text(item.running ? '运行中' : this.timeLabel(item.updatedAt))
          .fontSize(11)
          .fontColor(item.running ? '#0A84FF' : 'rgba(255,255,255,0.48)')
          .margin({ left: 9 })
      }
      .width('100%')
      .padding({ top: 10, bottom: 10, left: 4, right: 4 })
      .borderRadius(8)
      // 多选模式只把行首的点换成勾选圈，不给整行加高亮背景（保持列表原有的透明底）
      // 长按菜单打开时这一行先隐去（对齐小程序 .session-row-hidden）；
      // 用透明度而不是 visibility，锚点节点保持布局，弹窗不会被系统提前关掉
      .opacity(this.sessionMenuOpen && this.sessionMenuId === item.id && !this.sessionSelectionMode ? 0 : 1)
      .onTouch((event: TouchEvent) => {
        this.handleRowTouch(event, item);
      })
      .onClick(() => {
        if (this.sessionSelectionMode) {
          this.toggleSessionSelected(item.id);
          return;
        }
        // 长按/菜单打开时抬手那一下不算点按
        if (this.sessionMenuOpen || Date.now() - this.sessionLongPressAt < 900) {
          return;
        }
        SessionStore.get().open(item.id);
        openSessionRoute(this.pageStack);
      })
      if (!last) {
        Row() {
          Row()
            .width('100%')
            .height(0.5)
            .backgroundColor('rgba(255,255,255,0.10)')
        }
        .width('100%')
        .padding({ left: 18 })
      }
    }
    .width('100%')
  }

  /**
   * 会话长按菜单：系统 Menu 弹窗（与对话页右上角「⋯」同款）。
   * 顺序对齐 iOS 长按菜单（dsh-mobile WorkspaceView.sessionRow）：复制对话 ID → 置顶/取消置顶 → 重命名 → 删除（归档）。
   * 字号比系统默认（16fp）小一档；图标资源用带内边距的 SVG，字形视觉约 15vp。
   */
  @Builder
  sessionActionMenu() {
    Menu() {
      MenuItem({
        // 复制对话 ID：对话气泡 copy_gray 的同款形状，按菜单图标规格随主题换色、留白缩小
        content: '复制对话 ID',
        startIcon: this.isDark ? $r('app.media.session_menu_copy_white') : $r('app.media.session_menu_copy_dark')
      })
        .contentFont({ size: 14 })
        .id('session-menu-copy-id').onClick(() => {
          this.onSessionMenuAction('copy-id');
        })
      MenuItem({
        content: this.isPinned(this.sessionMenuId) ? '取消置顶' : '置顶',
        startIcon: this.pinMenuIcon()
      })
        .contentFont({ size: 14 })
        .id('session-menu-pin').onClick(() => {
          this.onSessionMenuAction('pin');
        })
      MenuItem({
        content: '重命名',
        startIcon: this.isDark ? $r('app.media.session_menu_rename_white') : $r('app.media.session_menu_rename_dark')
      })
        .contentFont({ size: 14 })
        .id('session-menu-rename').onClick(() => {
          this.onSessionMenuAction('rename');
        })
      MenuItem({
        content: '多选会话',
        startIcon: this.isDark ? $r('app.media.session_menu_select_white') : $r('app.media.session_menu_select_dark')
      })
        .contentFont({ size: 14 })
        .id('session-menu-select').onClick(() => {
          this.onSessionMenuAction('select');
        })
      MenuItem({
        content: '归档会话',
        startIcon: this.isDark ? $r('app.media.session_menu_archive_red_dark') : $r('app.media.session_menu_archive_red')
      })
        .contentFont({ size: 14 })
        .contentFontColor(this.destructiveColor())
        .id('session-menu-archive').onClick(() => {
          this.onSessionMenuAction('archive');
        })
    }
  }

  /** 长按菜单的置顶图标：已置顶时显示带斜杠的「取消置顶」样式 */
  private pinMenuIcon(): Resource {
    if (this.isPinned(this.sessionMenuId)) {
      return this.isDark ? $r('app.media.session_menu_pin_off_white') : $r('app.media.session_menu_pin_off_dark');
    }
    return this.isDark ? $r('app.media.session_menu_pin_white') : $r('app.media.session_menu_pin_dark');
  }

  /** 重命名会话（居中玻璃弹窗：材质对齐长按菜单/系统原生菜单，点外部关闭） */
  @Builder
  renameSessionAlert() {
    Stack({ alignContent: Alignment.Center }) {
      // 透明点击层：菜单样式无遮罩，点弹窗外关闭
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('#00000000')
        .onClick(() => {
          this.renameSessionOpen = false;
        })
      Column() {
        Column() {
          Text('重命名会话')
            .fontSize(16)
            .fontWeight(FontWeight.Bold)
            .fontColor(this.dialogText())
            .textAlign(TextAlign.Center)
            .width('100%')
          TextInput({ text: this.renameValue, placeholder: '输入新的会话名称' })
            .caretStyle({ width: 1 })
            .fontSize(15)
            .fontColor(this.dialogText())
            .placeholderColor(this.dialogSubText())
            .backgroundColor(this.dialogInputBackground())
            .height(40)
            .borderRadius(10)
            .padding({ left: 12, right: 12 })
            .margin({ top: 12 })
            .maxLength(80)
            .defaultFocus(true)
            .onChange((value: string) => {
              this.renameValue = value;
            })
            .onSubmit(() => {
              this.submitRenameSession();
            })
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 16, bottom: 14 })

        Row()
          .width('100%')
          .height(0.5)
          .backgroundColor(this.separatorColor())

        Row() {
          Row() {
            Text('取消')
              .fontSize(16)
              .fontColor(this.accentColor())
          }
          .layoutWeight(1)
          .height(44)
          .justifyContent(FlexAlign.Center)
          .onClick(() => {
            this.renameSessionOpen = false;
          })
          Column()
            .width(0.5)
            .height(44)
            .backgroundColor(this.separatorColor())
          Row() {
            Text('保存')
              .fontSize(16)
              .fontWeight(FontWeight.Bold)
              .fontColor(this.renameValue.trim().length > 0 ? this.accentColor() : this.secondaryLabel())
          }
          .layoutWeight(1)
          .height(44)
          .justifyContent(FlexAlign.Center)
          .onClick(() => {
            this.submitRenameSession();
          })
        }
        .width('100%')
        .height(44)
      }
      .width(300)
      .borderRadius(16)
      .clip(true)
      // 首页同款边框玻璃：半透明底 + 亮边 + 背景模糊 + 悬浮投影
      .backgroundColor(this.isDark ? 'rgba(30,33,40,0.72)' : 'rgba(255,255,255,0.90)')
      .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.22)' : 'rgba(255,255,255,0.85)' })
      .backdropBlur(16)
      .shadow({ radius: 24, color: 'rgba(3,14,30,0.26)', offsetY: 6 })
    }
    .width('100%')
    .height('100%')
  }

  /** 归档会话确认（居中玻璃弹窗，与长按菜单同款材质；点外部关闭） */
  @Builder
  archiveSessionAlert() {
    Stack({ alignContent: Alignment.Center }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('#00000000')
        .onClick(() => {
          this.archiveConfirmIds = [];
        })
      Column() {
        Column() {
          Text(this.archiveConfirmIds.length > 1
            ? ('归档这 ' + this.archiveConfirmIds.length.toString() + ' 个会话？')
            : '归档会话')
            .fontSize(16)
            .fontWeight(FontWeight.Bold)
            .fontColor(this.dialogText())
            .textAlign(TextAlign.Center)
            .width('100%')
          Text('归档后会话将从列表隐藏，可在 WebUI 中恢复。')
            .fontSize(13)
            .fontColor(this.dialogSubText())
            .textAlign(TextAlign.Center)
            .width('100%')
            .margin({ top: 6 })
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 16, bottom: 14 })

        Row()
          .width('100%')
          .height(0.5)
          .backgroundColor(this.separatorColor())

        Row() {
          Row() {
            Text('取消')
              .fontSize(16)
              .fontColor(this.accentColor())
          }
          .layoutWeight(1)
          .height(44)
          .justifyContent(FlexAlign.Center)
          .onClick(() => {
            this.archiveConfirmIds = [];
          })
          Column()
            .width(0.5)
            .height(44)
            .backgroundColor(this.separatorColor())
          Row() {
            Text('归档')
              .fontSize(16)
              .fontWeight(FontWeight.Bold)
              .fontColor(this.destructiveColor())
          }
          .layoutWeight(1)
          .height(44)
          .justifyContent(FlexAlign.Center)
          .onClick(() => {
            this.submitArchiveSession();
          })
        }
        .width('100%')
        .height(44)
      }
      .width(300)
      .borderRadius(16)
      .clip(true)
      // 首页同款边框玻璃：半透明底 + 亮边 + 背景模糊 + 悬浮投影
      .backgroundColor(this.isDark ? 'rgba(30,33,40,0.72)' : 'rgba(255,255,255,0.90)')
      .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.22)' : 'rgba(255,255,255,0.85)' })
      .backdropBlur(16)
      .shadow({ radius: 24, color: 'rgba(3,14,30,0.26)', offsetY: 6 })
    }
    .width('100%')
    .height('100%')
  }

  /** 折叠开关（对齐小程序 .session-section-toggle）；sectionId 为空代表最近会话视图 */
  @Builder
  sessionToggle(label: string, expanded: boolean, sectionId: string) {
    Row({ space: 3 }) {
      Text(label)
        .fontSize(13)
        .fontColor('rgba(255,255,255,0.62)')
      Image($r('app.media.ic_dir_chevron_mist'))
        .width(11)
        .height(11)
        .opacity(0.62)
        .rotate({ angle: expanded ? 180 : 0 })
    }
    .width('100%')
    .constraintSize({ minHeight: 44 })
    .padding({ left: 18 })
    .alignItems(VerticalAlign.Center)
    .onClick(() => {
      if (sectionId.length > 0) {
        this.toggleSection(sectionId);
      } else {
        this.recentExpanded = !this.recentExpanded;
      }
    })
  }

  /** 配对菜单宽度：与工作区菜单同一套公式，避免贴右溢出 */
  private pairMenuWidth(): number {
    try {
      const screenW: number = this.getUIContext().px2vp(display.getDefaultDisplaySync().width);
      return Math.min(240, Math.max(200, screenW * 0.6), screenW - 16);
    } catch (err) {
      return 232;
    }
  }

  /** 菜单水平居中所需的锚点偏移（相对按钮左边缘） */
  private pairMenuAnchorX(): number {
    try {
      const screenW: number = this.getUIContext().px2vp(display.getDefaultDisplaySync().width);
      const width: number = this.pairMenuWidth();
      // 按钮实测位置不可靠时，按「右侧内边距 20 + 按钮宽 49」估算
      const fallbackX: number = screenW - 20 - 49;
      const buttonX: number = (isFinite(this.pairBtnX) && this.pairBtnX > 0) ? this.pairBtnX : fallbackX;
      // 系统 Menu 容器比内容宽约 18vp（实测：805px 容器 / 720px 内容），居中要一起算
      const containerW: number = width + 18;
      const offset: number = (screenW - containerW) / 2 - buttonX;
      return isFinite(offset) ? offset : 0;
    } catch (err) {
      return 0;
    }
  }

  /** 配对菜单（系统 Menu 容器；行内图标/字号对齐小程序） */
  @Builder
  pairMenuBuilder() {
    Menu() {
      MenuItem(this.scanMenuRow('扫描二维码', this.pairMenuWidth()))
        .id('pair-scan')
        .onClick(() => {
          this.pairMenuOpen = false;
          this.scanPairingNow();
        })
      MenuItem(this.menuRow($r('app.media.voice_keyboard'), '手动输入配对信息', false, this.pairMenuWidth()))
        .id('pair-keyboard')
        .onClick(() => {
          this.pairMenuOpen = false;
          this.manualSheetOpen = true;
          this.manualHint = '';
        })
      MenuItem(this.menuRow($r('app.media.setup_guide_white'), '配置引导', false, this.pairMenuWidth()))
        .id('pair-guide')
        .onClick(() => {
          this.pairMenuOpen = false;
          this.pageStack.pushPathByName('add-node', null);
        })
    }
  }

  /** 切换主机（系统半模态 bindSheet + ImmersiveMaterial 沉浸光感） */
  @Builder
  hostSheetContent() {
    Column({ space: 0 }) {
      // 顶部拖动条（只在这一层画：连接方式视图复用同一张半模态，不再重复一条）
      Column() {
        Column()
          .width(36)
          .height(4)
          .borderRadius(2)
          .backgroundColor(this.isDark ? 'rgba(255,255,255,0.35)' : 'rgba(0,0,0,0.22)')
      }
      .width('100%')
      .height(16)
      .justifyContent(FlexAlign.Center)

        if (this.hostEditOpen) {
          // ── 编辑主机（iOS Form 风格）──
          Stack({ alignContent: Alignment.Center }) {
            Text('编辑主机')
              .fontSize(17)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.labelColor())
            Row() {
              Text('取消')
                .fontSize(16)
                .fontColor(this.labelColor())
                .height(44)
                .onClick(() => {
                  this.hostEditOpen = false;
                })
              Blank()
              Text('保存')
                .fontSize(16)
                .fontWeight(FontWeight.Bold)
                .fontColor(this.labelColor())
                .height(44)
                .onClick(() => {
                  this.saveHostAlias();
                })
            }
            .width('100%')
            .height(48)
            .padding({ left: 16, right: 16 })
          }
          .width('100%')
          .height(48)

          Scroll() {
            Column() {
              Text('留空使用网关提供的名称：' + (this.gatewayName.length > 0 ? this.gatewayName : '未命名'))
                .fontSize(12)
                .fontColor(this.secondaryLabel())
                .width('100%')
                .padding({ left: 16, top: 16, bottom: 6 })
              Column() {
                TextInput({ text: this.editAlias, placeholder: this.gatewayName })
                  .caretStyle({ width: 1 })
                  .fontSize(16)
                  .fontColor(this.labelColor())
                  .placeholderColor(this.secondaryLabel())
                  .backgroundColor(Color.Transparent)
                  .height(44)
                  .padding({ left: 16, right: 16 })
                  .onChange((value: string) => {
                    this.editAlias = value;
                  })
                Row() {
                  Row()
                    .width('100%')
                    .height(0.5)
                    .backgroundColor(this.separatorColor())
                }
                .width('100%')
                .padding({ left: 16 })
                Row() {
                  Text('主机类型')
                    .fontSize(16)
                    .fontColor(this.labelColor())
                  Blank()
                  Row({ space: 6 }) {
                    if (this.editKind === 'server') {
                      ServerGlyph({ glyphSize: 16, darkColor: '#FFFFFF', lightColor: '#000000' })
                    } else {
                      HostGlyph({ glyphSize: 16, darkColor: '#FFFFFF', lightColor: '#000000' })
                    }
                    Text(this.editKind === 'server' ? '服务器' : '电脑')
                      .fontSize(16)
                      .fontColor(this.labelColor())
                    Image($r('app.media.chev_down_white'))
                      .width(12)
                      .height(12)
                      .objectFit(ImageFit.Contain)
                      .colorFilter(this.iconTint(this.iconColor()))
                  }
                  .onClick(() => {
                    this.kindMenuOpen = !this.kindMenuOpen;
                  })
                  // 系统菜单：与对话页右上角「⋯」同款
                  .bindMenu(this.kindMenuOpen, this.kindMenuBuilder(), {
                    outlineColor: this.separatorColor(),
                    outlineWidth: 1,
                    onWillDisappear: () => {
                      this.kindMenuOpen = false;
                    },
                    onDisappear: () => {
                      this.kindMenuOpen = false;
                    },
                    onDidDisappear: () => {
                      this.kindMenuOpen = false;
                    }
                  })
                }
                .width('100%')
                .height(44)
                .padding({ left: 16, right: 16 })
              }
              .width('100%')
              .backgroundColor(this.isDark ? 'rgba(255,255,255,0.10)' : 'rgba(255,255,255,0.38)')
              .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.12)' : 'rgba(255,255,255,0.60)' })
              .borderRadius(16)
              .margin({ bottom: 16 })
            }
            .width('100%')
            .padding({ left: 14, right: 14 })
          }
          .layoutWeight(1)
          .width('100%')
          .scrollBar(BarState.Off)
          .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
          .align(Alignment.Top)
        } else if (this.routeSheetOpen) {
          // 连接方式：在同一张半模态内切换视图（ArkUI 同一节点不能挂第二个 bindSheet）
          this.routeSheetContent()
        } else {
          // ── 主机列表（iOS inset grouped List）──
          Stack({ alignContent: Alignment.Center }) {
            Text('切换主机')
              .fontSize(17)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.labelColor())
            Row() {
              Text(this.hostEditMode ? '完成' : '编辑')
                .fontSize(16)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.labelColor())
                .height(32)
                .padding({ left: 14, right: 14 })
                .borderRadius(999)
                .backgroundColor(this.isDark ? 'rgba(255,255,255,0.12)' : 'rgba(255,255,255,0.60)')
                .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.18)' : 'rgba(0,0,0,0.10)' })
                .onClick(() => {
                  this.hostEditMode = !this.hostEditMode;
                  if (!this.hostEditMode) {
                    this.hostSelectedIds = [];
                  }
                })
              Blank()
              if (this.hostEditMode && this.hostSelectedIds.length > 0) {
                Text('删除')
                  .fontSize(16)
                  .fontColor(this.destructiveColor())
                  .height(44)
                  .onClick(() => {
                    this.confirmDeleteHost();
                  })
              }
              if (!this.hostEditMode) {
                // 连接方式入口：收在「切换主机」右上角，点开与设置里同款的半模态。
                // 只画图标时用户不知道是什么，这里补上「连接方式」文字标签。
                Row({ space: 5 }) {
                  this.routeGlyph(15, this.labelColor())
                  Text('连接方式')
                    .fontSize(13)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(this.labelColor())
                }
                .height(32)
                .padding({ left: 10, right: 11 })
                .borderRadius(999)
                .backgroundColor(this.isDark ? 'rgba(255,255,255,0.12)' : 'rgba(255,255,255,0.60)')
                .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.18)' : 'rgba(0,0,0,0.10)' })
                .margin({ left: 8 })
                .onClick(() => {
                  this.routeSheetOpen = true;
                })
              }
            }
            .width('100%')
            .height(48)
            .padding({ left: 16, right: 16 })
          }
          .width('100%')
          .height(48)

          Scroll() {
            Column() {
              Text('我的主机')
                .fontSize(14)
                .fontColor(this.secondaryLabel())
                .width('100%')
                .padding({ left: 19, top: 16, bottom: 6 })


              if (!this.hasSavedHost()) {
                Column() {
                  Row({ space: 12 }) {
                    HostGlyph({ glyphSize: 22, darkColor: '#A0A0A8', lightColor: '#8A8A8E' })
                    Text('暂无已连接的主机')
                      .fontSize(16)
                      .fontColor(this.secondaryLabel())
                      .layoutWeight(1)
                  }
                  .width('100%')
                  .padding({ left: 16, right: 16, top: 10, bottom: 10 })
                }
                .width('100%')
                  .backgroundColor(this.isDark ? 'rgba(255,255,255,0.08)' : 'rgba(255,255,255,0.50)')
                  .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.12)' : 'rgba(255,255,255,0.80)' })
                .borderRadius(16)
              } else {
                ForEach(this.distinctHosts(), (gateway: SavedGateway) => {
                  Column() {
                    Row({ space: 12 }) {
                      if (this.hostEditMode) {
                        // 多选圆：外圈 + 选中时内圈实心点（对齐小程序多选删除）
                        Stack({ alignContent: Alignment.Center }) {
                          Circle()
                            .width(20)
                            .height(20)
                            .fill('rgba(0,0,0,0)')
                            .stroke(this.hostSelectedIds.indexOf(gateway.id) >= 0
                              ? this.iconColor() : this.iconColorSecondary())
                            .strokeWidth(1.5)
                          if (this.hostSelectedIds.indexOf(gateway.id) >= 0) {
                            Circle()
                              .width(11)
                              .height(11)
                              .fill(this.iconColor())
                          }
                        }
                        .width(20)
                        .height(20)
                        .margin({ right: 2 })
                        .onClick(() => {
                          this.toggleHostSelected(gateway.id);
                        })
                      }
                      if (this.savedHostKind(gateway) === 'server') {
                        ServerGlyph({ glyphSize: 22, darkColor: '#FFFFFF', lightColor: '#000000' })
                      } else {
                        HostGlyph({ glyphSize: 22, darkColor: '#FFFFFF', lightColor: '#000000' })
                      }
                        Column({ space: 4 }) {
                          Text(this.savedHostName(gateway))
                            .fontSize(16)
                            .fontWeight(this.isActiveGateway(gateway) ? FontWeight.Medium : FontWeight.Normal)
                            .fontColor(this.labelColor())
                            .maxLines(1)
                            .textOverflow({ overflow: TextOverflow.Ellipsis })
                            .width('100%')
                          Row({ space: 6 }) {
                            if (this.isActiveGateway(gateway) && this.hostLinkLabel().length > 0) {
                              Text(this.hostLinkLabel())
                                .fontSize(10.5)
                                .fontWeight(FontWeight.Medium)
                                .fontColor(this.hostLinkColor())
                                .backgroundColor(this.hostLinkBg())
                                .border({ width: 1, color: this.hostLinkBorder() })
                                .borderRadius(999)
                                .height(16)
                                .padding({ left: 6, right: 6 })
                                .textAlign(TextAlign.Center)
                            }
                            if (this.isActiveGateway(gateway) && this.hostTransportLabel().length > 0) {
                              Text(this.hostTransportLabel())
                                .fontSize(10.5)
                                .fontWeight(FontWeight.Medium)
                                .fontColor(this.transportBadgeColor())
                                .backgroundColor(this.transportBadgeBg())
                                .border({ width: 1, color: this.transportBadgeBorder() })
                                .borderRadius(999)
                                .height(16)
                                .padding({ left: 6, right: 6 })
                                .textAlign(TextAlign.Center)
                            }
                            Text(this.hostRowStatusLabel(gateway))
                              .fontSize(12.5)
                              .fontColor(this.hostRowSubColor(this.isActiveGateway(gateway) && this.connection === 'connected'))
                              .maxLines(1)
                              .textOverflow({ overflow: TextOverflow.Ellipsis })
                              .layoutWeight(1)
                          }
                          .width('100%')
                        }
                      .alignItems(HorizontalAlign.Start)
                      .layoutWeight(1)
                      Circle({ width: 8, height: 8 })
                        .fill(this.isActiveGateway(gateway) ? this.hostPillDotColor() : this.iconColorSecondary())
                      if (this.hostEditMode) {
                        Row() {
                          Image($r('app.media.pencil_edit_white'))
                            .width(18)
                            .height(18)
                            .objectFit(ImageFit.Contain)
                            .fillColor(this.iconColor())
                        }
                        .width(44)
                        .height(44)
                        .justifyContent(FlexAlign.Center)
                        .onClick(() => {
                          // 编辑哪台就加载哪台的备注与类型
                          this.editAlias = gateway.alias !== undefined ? gateway.alias : '';
                          this.editKind = this.savedHostKind(gateway);
                          this.editingGatewayId = gateway.id;
                          this.hostEditOpen = true;
                        })
                      }
                    }
                    .width('100%')
                    .padding({ left: 16, right: 16, top: 10, bottom: 10 })
                    .onClick(() => {
                      if (this.hostEditMode) {
                        this.toggleHostSelected(gateway.id);
                      } else {
                        this.hostSheetOpen = false;
                        if (this.isActiveGateway(gateway)) {
                          // 当前主机：关闭面板并立即尝试连接（按当前网络选择局域网/隧道）
                          if (this.connection !== 'connected') {
                            if (this.credentialRejected) {
                              // 网关已拒绝保存的凭据：重连只会再吃一次 401，直接进扫码配对
                              this.scanPairingNow();
                            } else {
                              GatewayClient.get().revalidateOnForeground();
                              GatewayClient.get().reconnectCurrent();
                            }
                          }
                        } else {
                          // 切换到另一台已保存的主机（按其档案里的候选地址连接）
                          GatewayClient.get().switchGateway(gateway.id);
                        }
                      }
                    })
                  }
                  .width('100%')
                  .backgroundColor(this.isDark ? 'rgba(255,255,255,0.08)' : 'rgba(255,255,255,0.50)')
                  .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.12)' : 'rgba(255,255,255,0.80)' })
                  .borderRadius(16)
                  .margin({ top: 5, bottom: 5 })
                }, (gateway: SavedGateway) => gateway.id)
              }
            }
            .width('100%')
            .padding({ left: 14, right: 14, bottom: 16 })
          }
          .layoutWeight(1)
          .width('100%')
          .scrollBar(BarState.Off)
          .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
          .align(Alignment.Top)
        }
      }
      .width('100%')
      .height('100%')
      .padding({ bottom: 8 })
  }

  /** 删除主机确认（对齐 iOS alert） */
  @Builder
  hostDeleteAlert() {
    Stack({ alignContent: Alignment.Center }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('rgba(0,0,0,0.35)')
        .onClick(() => {
          this.hostDeleteOpen = false;
        })
      Column() {
        Column() {
          Text('删除主机？')
            .fontSize(20)
            .fontWeight(FontWeight.Bold)
            .fontColor(this.labelColor())
            .textAlign(TextAlign.Center)
            .width('100%')
          Text('从 App 移除选中的 1 台主机及连接凭证；网关上的会话和工作区不会被删除。再次连接需重新配对。')
            .fontSize(16)
            .fontColor(this.labelColor())
            .textAlign(TextAlign.Center)
            .lineHeight(18)
            .width('100%')
            .margin({ top: 4 })
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 20, bottom: 18 })

        Row()
          .width('100%')
          .height(0.5)
          .backgroundColor(this.separatorColor())

        Row() {
          Row() {
            Text('取消')
              .fontSize(16)
              .fontColor(this.accentColor())
          }
          .layoutWeight(1)
          .height(44)
          .justifyContent(FlexAlign.Center)
          .onClick(() => {
            this.hostDeleteOpen = false;
          })
          Column()
            .width(0.5)
            .height(44)
            .backgroundColor(this.separatorColor())
          Row() {
            Text('删除')
              .fontSize(16)
              .fontWeight(FontWeight.Bold)
              .fontColor(this.destructiveColor())
          }
          .layoutWeight(1)
          .height(44)
          .justifyContent(FlexAlign.Center)
          .onClick(() => {
            this.hostDeleteOpen = false;
            this.deleteSelectedHosts();
          })
        }
        .width('100%')
        .height(44)
      }
      .width(320)
      // 鸿蒙对话框：32vp 圆角 + 系统底色
      .backgroundColor(this.isDark ? '#2E2E2E' : this.labelColor())
      .borderRadius(32)
    }
    .width('100%')
    .height('100%')
  }

  /** 系统扫码：扫到配对二维码后直接连接（对齐小程序 pairByScan） */
  private async scanPairingNow(): Promise<void> {
    try {
      const context = getContext(this) as common.UIAbilityContext;
      const options: scanBarcode.ScanOptions = {
        scanTypes: [scanCore.ScanType.ALL],
        enableMultiMode: false,
        enableAlbum: true
      };
      const result: scanBarcode.ScanResult = await scanBarcode.startScanForResult(context, options);
      const parsed: PairingResult = parsePairingPayload(result.originalValue);
      if (!parsed.ok) {
        this.manualHint = parsed.error;
        this.manualSheetOpen = true;
        return;
      }
      GatewayClient.get().connectPairing(parsed);
    } catch (err) {
      // 用户取消或扫码失败：不打断
    }
  }

  /** 手动输入配对信息：对齐小程序 manual-sheet 的「设备认证」 */
  @Builder
  manualSheetOverlay() {
    Column({ space: 0 }) {
        // 顶部拖动条（与「切换主机」半模态同款）
        Column() {
          Column()
            .width(36)
            .height(4)
            .borderRadius(2)
            .backgroundColor(this.isDark ? 'rgba(255,255,255,0.35)' : 'rgba(0,0,0,0.22)')
        }
        .width('100%')
        .height(16)
        .justifyContent(FlexAlign.Center)

        // 头部：标题居中 + 右侧取消（对齐切换主机头部）
        Stack({ alignContent: Alignment.Center }) {
          Text('设备认证')
            .fontSize(17)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.labelColor())
          Row() {
            Blank()
            Text('取消')
              .fontSize(16)
              .fontColor(this.labelColor())
              .height(44)
              .onClick(() => {
                this.manualSheetOpen = false;
              })
          }
          .width('100%')
          .height(48)
          .padding({ left: 16, right: 16 })
        }
        .width('100%')
        .height(48)

        if (this.keyboardHeightVp <= 0) {
          Text('粘贴 Harness WebUI 提供的配对信息即可连接；长期设备 token 只会安全保存在本机。')
            .fontSize(12)
            .fontColor(this.secondaryLabel())
            .width('100%')
            .padding({ left: 16, right: 16, top: 8, bottom: 10 })
        }

        Column() {
          Row() {
            Text('配对信息')
              .fontSize(12)
              .fontColor(this.secondaryLabel())
            Blank()
            Row({ space: 14 }) {
              Text('粘贴')
                .fontSize(12)
                .fontColor(this.accentColor())
                .onClick(() => {
                  this.pastePairingText();
                })
              if (this.manualText.length > 0) {
                Text('清空')
                  .fontSize(12)
                  .fontColor(this.accentColor())
                  .onClick(() => {
                    this.manualText = '';
                  })
              }
            }
          }
          .width('100%')
          .padding({ left: 12, right: 12, top: 10 })

          TextArea({ text: this.manualText, placeholder: '粘贴 Base64URL 配对字符串或完整配对信息' })
            .caretStyle({ width: 1 })
            .height(this.keyboardHeightVp > 0 ? 64 : 120)
            .fontSize(13)
            .fontColor(this.labelColor())
            .placeholderColor(this.secondaryLabel())
            .backgroundColor(Color.Transparent)
            .padding({ left: 12, right: 12, top: 6, bottom: 10 })
            .onChange((value: string) => {
              this.manualText = value;
            })
        }
        .width('100%')
        .borderRadius(16)
        .backgroundColor(this.isDark ? 'rgba(255,255,255,0.10)' : 'rgba(255,255,255,0.38)')
        .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.12)' : 'rgba(255,255,255,0.60)' })

        if (this.manualHint.length > 0) {
          Text(this.manualHint)
            .fontSize(12)
            .fontColor('#FF6B60')
            .width('100%')
            .margin({ top: 8 })
        }

        Button('连接')
          .width('100%')
          .height(46)
          .fontSize(15)
          .fontColor(this.labelColor())
          .backgroundColor('#2E6BE6')
          .margin({ top: 12 })
          .enabled(this.manualText.trim().length > 0)
          .opacity(this.manualText.trim().length > 0 ? 1 : 0.5)
          .onClick(() => {
            this.connectManual();
          })
      }
      .width('100%')
      .padding({ left: 14, right: 14, bottom: this.safeBottom })
  }

  /** 从系统剪贴板粘贴配对信息（对齐小程序 pastePairingText） */
  private pastePairingText(): void {
    try {
      pasteboard.getSystemPasteboard().getData().then((data: pasteboard.PasteData) => {
        const text: string = data.getPrimaryText();
        if (text.length > 0) {
          this.manualText = text.trim();
          this.manualHint = '';
        }
      }).catch(() => {
        this.manualHint = '剪贴板为空';
      });
    } catch (err) {
      this.manualHint = '读取剪贴板失败';
    }
  }

  private connectManual(): void {
    const raw: string = this.manualText.trim();
    if (raw.length === 0) {
      this.manualHint = '请先粘贴配对信息';
      return;
    }
    const parsed: PairingResult = parsePairingPayload(raw);
    if (!parsed.ok) {
      this.manualHint = parsed.error;
      return;
    }
    this.manualSheetOpen = false;
    GatewayClient.get().connectPairing(parsed);
  }

  /** 连接方式徽标：直连局域网 / 公网中继（对齐 .host-link-badge） */
  /** 判断地址是否属于局域网（私有网段 / localhost / mDNS） */
  private isLanEndpoint(url: string): boolean {
    let host: string = url;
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
    if (host === 'localhost' || host.endsWith('.local')) {
      return true;
    }
    const parts: string[] = host.split('.');
    if (parts.length === 4) {
      const a: number = Number(parts[0]);
      const b: number = Number(parts[1]);
      if (a === 127) return true;
      if (a === 10) return true;
      if (a === 192 && b === 168) return true;
      if (a === 172 && b >= 16 && b <= 31) return true;
      if (a === 169 && b === 254) return true;
    }
    return false;
  }

  /** 线路族：lan / public（对齐小程序 hostLinkKind） */
  private hostLinkKind(): string {
    // 与 HostSwitcherBar 同一口径：先用 connect() 写入的权威值 connectionRoute，
    // 再用 lastRoute（断线时不清空）兜底，最后才按链路标记。
    // 以前这里只看布尔标记，且把 Tailscale/EasyTier 一律归成 public，所以永远显示「公网」。
    if (this.connectionRoute.length > 0) {
      return this.connectionRoute;
    }
    if (this.lastRoute.length > 0) {
      return this.lastRoute;
    }
    if (this.connection === 'connected') {
      if (this.transportEasyTier) {
        return 'easytier';
      }
      if (this.transportTailnet) {
        return 'tailscale';
      }
      if (this.transportKind === 'relay') {
        return 'public';
      }
      return 'lan';
    }
    // 未连接：按已保存端点推断，局域网优先
    const saved = GatewayClient.get().savedGateways();
    let lan: boolean = false;
    let pub: boolean = false;
    for (const one of saved) {
      const list: string[] = one.endpoints !== undefined && one.endpoints.length > 0 ? one.endpoints : [one.wsUrl];
      for (const endpoint of list) {
        if (this.isLanEndpoint(endpoint)) {
          lan = true;
        } else {
          pub = true;
        }
      }
    }
    if (lan) return 'lan';
    if (pub) return 'public';
    return '';
  }

  private hostLinkLabel(): string {
    const kind: string = this.hostLinkKind();
    if (kind === 'lan') {
      return '局域网';
    }
    if (kind === 'cloudflare') {
      return 'Cloudflare';
    }
    if (kind === 'public') {
      if (AppStorage.get<string>('preferredRoute') === 'cloudflare') {
        return 'Cloudflare';
      }
      return '公网';
    }
    if (kind === 'tailscale') {
      return 'Tailscale';
    }
    if (kind === 'easytier') {
      return 'EasyTier';
    }
    return '';
  }

  /** 切换主机按钮的状态点：公网中继 / 内嵌隧道（Tailscale、EasyTier）=蓝色、局域网直连=绿色，其余按连接状态 */
  private hostPillDotColor(): string {
    if (this.connection === 'connected') {
      // 与链路徽标同一口径：connectionRoute 是权威值（lan/public/tailscale/easytier），
      // 只有局域网直连是绿，公网/隧道都是蓝。不能只看 transportKind==='relay'：
      // Cloudflare 公网是 direct 连上的，transportKind 可能不是 relay，旧逻辑会错误留绿。
      return this.hostLinkKind() === 'lan' ? '#34C759' : '#4C8CF5';
    }
    return this.statusColor();
  }

  /** Tailscale 隧道是否已就绪（节点 Running 且开关打开） */
  private tailscaleTunnelActive(): boolean {
    return this.tailscaleTunnelEnabled && this.tailscaleStage === 'ready';
  }

  /**
   * 当前承载方式（连接中才显示）：
   *   rtc    —— WebRTC 已接管业务流量（蓝）
   *   tunnel —— 走 Tailscale / EasyTier / 公网隧道（橙）
   *   ws     —— 普通 WebSocket（灰）
   */
  private transportBadgeTone(): string {
    if (this.connection !== 'connected') {
      return '';
    }
    if (this.webRtcState === 'active') {
      return 'rtc';
    }
    const kind: string = this.hostLinkKind();
    if (kind === 'tailscale' || kind === 'easytier' || kind === 'public') {
      return 'tunnel';
    }
    return 'ws';
  }

  private hostTransportLabel(): string {
    const tone: string = this.transportBadgeTone();
    if (tone === 'rtc') {
      return 'WebRTC';
    }
    if (tone === 'tunnel') {
      return '隧道承载';
    }
    return tone === 'ws' ? 'WebSocket' : '';
  }

  private transportBadgeColor(): string {
    const tone: string = this.transportBadgeTone();
    if (tone === 'rtc') {
      return '#4C8CF5';
    }
    if (tone === 'tunnel') {
      return '#FF9F0A';
    }
    return this.isDark ? 'rgba(255,255,255,0.74)' : 'rgba(0,0,0,0.55)';
  }

  private transportBadgeBg(): string {
    const tone: string = this.transportBadgeTone();
    if (tone === 'rtc') {
      return 'rgba(76,140,245,0.12)';
    }
    if (tone === 'tunnel') {
      return 'rgba(255,159,10,0.12)';
    }
    return this.isDark ? 'rgba(255,255,255,0.08)' : 'rgba(0,0,0,0.055)';
  }

  private transportBadgeBorder(): string {
    const tone: string = this.transportBadgeTone();
    if (tone === 'rtc') {
      return 'rgba(76,140,245,0.34)';
    }
    if (tone === 'tunnel') {
      return 'rgba(255,159,10,0.34)';
    }
    return this.isDark ? 'rgba(255,255,255,0.14)' : 'rgba(0,0,0,0.10)';
  }

  /** 徽标颜色与状态点保持一致：只有局域网直连是绿，其余（公网/Tailscale/EasyTier）都是蓝 */
  private hostLinkColor(): string {
    return this.hostLinkKind() === 'lan' ? '#34C759' : '#4C8CF5';
  }

  private hostLinkBg(): string {
    return this.hostLinkKind() === 'lan' ? 'rgba(52,199,89,0.12)' : 'rgba(76,140,245,0.12)';
  }

  private hostLinkBorder(): string {
    return this.hostLinkKind() === 'lan' ? 'rgba(52,199,89,0.34)' : 'rgba(76,140,245,0.34)';
  }

  /** 沉浸光感能力判断（旧系统降级） */
  private immersiveSupported(): boolean {
    try {
      return uiMaterial.isImmersiveMaterialSupported();
    } catch (err) {
      return false;
    }
  }

  /**
   * 「连接方式」图标：上下双箭头，与「设置 → 连接 → 连接方式」里的 ⇅ 同一形状，
   * 但用矢量画出来（Unicode 字符在 21vp 玻璃圆钮里太细，看不清）。
   * fillColor 由调用方决定深浅色。
   */
  @Builder
  routeGlyph(size: number, color: string) {
    Image($r('app.media.route_switch_ink'))
      .width(size)
      .height(size)
      .objectFit(ImageFit.Contain)
      .fillColor(color)
  }

  /** 连接方式半模态（与切换主机同款材质） */
  @Builder
  routeSheetContent() {
    Column({ space: 0 }) {
      Stack({ alignContent: Alignment.Center }) {
        Text('连接方式')
          .fontSize(17)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.labelColor())
        Row() {
          Text('返回')
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.labelColor())
            .height(32)
            .padding({ left: 14, right: 14 })
            .borderRadius(999)
            .backgroundColor(this.isDark ? 'rgba(255,255,255,0.12)' : 'rgba(255,255,255,0.60)')
            .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.18)' : 'rgba(0,0,0,0.10)' })
            .onClick(() => {
              this.routeSheetOpen = false;
            })
          Blank()
        }
        .width('100%')
        .padding({ left: 16, right: 16 })
      }
      .width('100%')
      .height(48)

      Scroll() {
        Column() {
          Text('当前：' + this.hostLinkLabel() + (this.connection === 'connected' ? ' · 已连接' : ' · 未连接'))
            .fontSize(12)
            .fontColor(this.secondaryLabel())
            .width('100%')
            .padding({ left: 19, top: 4, bottom: 8 })

          Column() {
            ForEach(this.routeSheetRows(), (row: RouteSheetRow, index: number) => {
              Column() {
                Row({ space: 12 }) {
                  Row() {
                    RouteIconView({
                      route: row.key,
                      isDark: this.isDark,
                      connected: row.key === 'tailscale'
                        ? this.tailscaleStage === 'ready' && this.connection === 'connected'
                        : this.easyTierTunnelStage === 'ready' && this.connection === 'connected',
                      engineEnabled: row.key === 'easytier' && this.easyTierTunnelEnabled,
                      iconSize: 22
                    })
                  }
                  .width(24)
                  .height(24)
                  .justifyContent(FlexAlign.Center)
                  Column({ space: 2 }) {
                    Text(row.label)
                      .fontSize(16)
                      .fontColor(this.labelColor())
                    Text(row.hint)
                      .fontSize(12)
                      .fontColor(this.secondaryLabel())
                  }
                  .alignItems(HorizontalAlign.Start)
                  .layoutWeight(1)
                  if (row.active) {
                    Text('✓')
                      .fontSize(17)
                      .fontWeight(FontWeight.Medium)
                      .fontColor(this.accentColor())
                  }
                }
                .width('100%')
                .padding({ left: 16, right: 16, top: 12, bottom: 12 })
                if (index < this.routeSheetRows().length - 1) {
                  Row()
                    .width('100%')
                    .height(0.5)
                    .backgroundColor(this.separatorColor())
                    .margin({ left: 48 })
                }
              }
              .onClick(() => {
                this.applyRouteSegment(row.key);
                if (this.routeSegmentNote.length === 0) {
                  this.routeSheetOpen = false;
                }
              })
            }, (row: RouteSheetRow) => row.key)
          }
          .width('100%')
          .backgroundColor(this.isDark ? 'rgba(255,255,255,0.08)' : 'rgba(255,255,255,0.60)')
          .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.12)' : 'rgba(255,255,255,0.80)' })
          .borderRadius(16)
          .clip(true)

          if (this.routeSegmentNote.length > 0) {
            Text(this.routeSegmentNote)
              .fontSize(12)
              .fontColor(this.destructiveColor())
              .width('100%')
              .padding({ left: 19, top: 10 })
          }

          Text('「自动」交给选路：EasyTier → Tailscale → 公网，线路失败会自动换下一条；指定线路后只在它不通时才回落。')
            .fontSize(11)
            .fontColor(this.secondaryLabel())
            .width('100%')
            .padding({ left: 19, right: 19, top: 12 })
        }
        .width('100%')
        .padding({ left: 14, right: 14, bottom: 24 })
      }
      .layoutWeight(1)
      .width('100%')
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
      .align(Alignment.Top)
    }
    .width('100%')
    .height('100%')
  }
  /** 连接方式半模态的行数据 */
  private routeSheetRows(): RouteSheetRow[] {
    const rows: RouteSheetRow[] = [];
    // 只显示「这台主机真的有对应端点」的线路：网关没配公网/Cloudflare、或网关下发了但不可达，
    // 就不该出现在列表里（以前公网这一行无条件显示，点了只会得到「没有可用端点」）。
    // Tailscale / EasyTier 还要手机侧开关打开才显示，与原来一致。
    const avail: string[] = GatewayClient.get().availableRoutes();
    // 勾选项与主机胶囊/设置页同口径：连上时按「实际链路」勾，未连上才按用户偏好勾。
    // 以前只看 preferredRoute：偏好是「自动」但实际走 Tailscale 时，胶囊显示 Tailscale 图标，
    // 列表里却勾着「自动」，两边对不上。
    const active: string = this.connection === 'connected' && this.connectionRoute.length > 0
      ? this.connectionRoute : this.preferredRoute;
    // 实际链路不在列表里（如 WebRTC）时视为「自动」选出来的结果：只勾「自动」。
    const known: string[] = ['tailscale', 'easytier', 'public', 'cloudflare', 'lan'];
    const isAuto: boolean = this.preferredRoute.length === 0 || known.indexOf(active) < 0;
    const shown: string = isAuto ? '' : active;
    rows.push({ key: 'auto', label: '自动',
      hint: '按网络自动选择最优线路（推荐）', active: isAuto });
    if (this.tailscaleTunnelEnabled && avail.indexOf('tailscale') >= 0) {
      rows.push({ key: 'tailscale', label: 'Tailscale',
        hint: '走内嵌 tsnet 隧道，出门在外最稳', active: shown === 'tailscale' });
    }
    if (this.easyTierTunnelEnabled && avail.indexOf('easytier') >= 0) {
      rows.push({ key: 'easytier', label: 'EasyTier',
        hint: '走内嵌 EasyTier 私有网，同网络内最快', active: shown === 'easytier' });
    }
    if (avail.indexOf('public') >= 0) rows.push({ key: 'public', label: '公网',
      hint: '任意公网入口：自建域名 / 反向代理等', active: shown === 'public' });
    if (avail.indexOf('cloudflare') >= 0) {
      rows.push({ key: 'cloudflare', label: 'Cloudflare',
        hint: '只走 Cloudflare 隧道，quick / named tunnel 均可', active: shown === 'cloudflare' });
    }
    if (avail.indexOf('lan') >= 0) {
      rows.push({ key: 'lan', label: '局域网',
        hint: '只在同一 Wi-Fi 下可用，延迟最低', active: shown === 'lan' });
    }
    return rows;
  }
  private hostSheetMaterial(): uiMaterial.Material | undefined {
    if (!this.immersiveSupported()) {
      return undefined;
    }
    return new uiMaterial.ImmersiveMaterial({
      style: uiMaterial.ImmersiveStyle.THICK,
      // 浅色模式叠白做「奶白」，深色模式几乎不叠白保持通透
      materialColor: this.isDark ? 'rgba(255,255,255,0.02)' : 'rgba(255,255,255,0.34)',
      colorInvert: true,
      applyShadow: true
    });
  }

  /** 删除主机确认：系统 AlertDialog（自动使用沉浸材质） */
  private confirmDeleteHost(): void {
    AlertDialog.show({
      title: '删除主机？',
      message: '从 App 移除选中的 ' + this.hostSelectedIds.length + ' 台主机及连接凭证；网关上的会话和工作区不会被删除。再次连接需重新配对。',
      autoCancel: true,
      systemMaterial: this.hostSheetMaterial(),
      primaryButton: {
        value: '取消',
        action: () => {
        }
      },
      secondaryButton: {
        value: '删除',
        fontColor: this.destructiveColor(),
        action: () => {
          this.deleteSelectedHosts();
        }
      }
    });
  }

  // ── iOS 风格（系统 sheet / 分组列表）配色与图标着色 ──
  /** 连接方式分段项（与 HostSwitcherBar 同一套视觉与语义） */
  private routeSegments(): RouteSegment[] {
    const list: RouteSegment[] = [];
    list.push({ key: 'auto', label: '自动', dot: '◎' });
    if (this.tailscaleTunnelEnabled) {
      list.push({ key: 'tailscale', label: 'Tailscale', dot: '◈' });
    }
    if (this.easyTierTunnelEnabled) {
      list.push({ key: 'easytier', label: 'EasyTier', dot: '◭' });
    }
    list.push({ key: 'public', label: '公网', dot: '☁' });
    if (this.routeHasCloudflareEndpoint()) {
      list.push({ key: 'cloudflare', label: 'Cloudflare', dot: '⛅' });
    }
    if (this.routeHasLanEndpoint()) {
      list.push({ key: 'lan', label: '局域网', dot: '⌂' });
    }
    return list;
  }

  private routeSegmentHint(): string {
    if (this.connection !== 'connected') {
      return this.preferredRoute.length === 0 ? '自动选路' : '已指定优先线路';
    }
    return '正在使用 ' + this.hostLinkLabel();
  }

  /** 点分段：auto 清掉首选回到自动选路；其余按对应线路强制切换 */
  private applyRouteSegment(key: string): void {
    this.routeSegmentNote = '';
    if (key === 'auto') {
      try {
        PreferencesStore.get().putString('preferredRoute', '');
      } catch (err) {
      }
      AppStorage.setOrCreate<string>('preferredRoute', '');
      const ok: boolean = GatewayClient.get().autoRouteNow();
      if (!ok) {
        this.routeSegmentNote = '自动选路暂时没有可用线路，仍在后台重试';
      } else {
        this.hostSheetOpen = false;
      }
      return;
    }
    let switched: boolean = false;
    try {
      switched = GatewayClient.get().forceRoute(key);
    } catch (err) {
      switched = false;
    }
    if (!switched) {
      this.routeSegmentNote = '当前没有可用的' + this.routeSegmentName(key) + '端点';
      return;
    }
    this.hostSheetOpen = false;
  }

  private routeSegmentName(key: string): string {
    if (key === 'cloudflare') {
      return 'Cloudflare';
    }
    if (key === 'easytier') {
      return 'EasyTier';
    }
    if (key === 'tailscale') {
      return 'Tailscale';
    }
    if (key === 'lan') {
      return '局域网';
    }
    return '公网';
  }

  /** 是否保存过 Cloudflare 隧道端点（决定要不要显示「Cloudflare」分段） */
  private routeHasCloudflareEndpoint(): boolean {
    const client: GatewayClient = GatewayClient.get();
    const saved: SavedGateway[] = client.savedGateways();
    for (const one of saved) {
      const list: string[] = one.endpoints !== undefined && one.endpoints.length > 0 ? one.endpoints : [one.wsUrl];
      for (const endpoint of list) {
        if (client.isCloudflareEndpoint(endpoint)) {
          return true;
        }
      }
    }
    return false;
  }

  private routeHasLanEndpoint(): boolean {
    const saved: SavedGateway[] = GatewayClient.get().savedGateways();
    for (const one of saved) {
      const list: string[] = one.endpoints !== undefined && one.endpoints.length > 0 ? one.endpoints : [one.wsUrl];
      for (const endpoint of list) {
        if (this.isLanEndpoint(endpoint)) {
          return true;
        }
      }
    }
    return false;
  }
  private labelColor(): string {
    // 鸿蒙主文字：黑/白 90%
    return this.isDark ? 'rgba(255,255,255,0.92)' : 'rgba(0,0,0,0.90)';
  }

  private secondaryLabel(): string {
    // 鸿蒙次要文字：黑/白 60%
    return this.isDark ? 'rgba(255,255,255,0.60)' : 'rgba(0,0,0,0.55)';
  }

  /** 主机行副标题：深色=白 60%/45%，浅色=黑 60%/45%（对齐小程序 host-row-sub 的 on/off） */
  private hostRowSubColor(isActive: boolean): string {
    if (isActive) {
      return this.isDark ? 'rgba(255,255,255,0.60)' : 'rgba(16,19,24,0.55)';
    }
    return this.isDark ? 'rgba(255,255,255,0.45)' : 'rgba(16,19,24,0.40)';
  }

  private separatorColor(): string {
    // 鸿蒙分割线：黑 10% / 白 20%
    return this.isDark ? 'rgba(255,255,255,0.16)' : 'rgba(0,0,0,0.10)';
  }

  private accentColor(): string {
    // 鸿蒙品牌蓝
    return this.isDark ? '#6FA8FF' : '#0A59F7';
  }

  private destructiveColor(): string {
    // 鸿蒙警示红
    return this.isDark ? '#FF6B60' : '#E84026';
  }

  private dialogBackground(): string {
    // 系统弹窗底色（深色 #2E2E2E / 浅色 #FFFFFF）
    return this.isDark ? '#2E2E2E' : '#FFFFFF';
  }

  private dialogText(): string {
    return this.isDark ? 'rgba(255,255,255,0.92)' : 'rgba(0,0,0,0.90)';
  }

  private dialogSubText(): string {
    return this.isDark ? 'rgba(255,255,255,0.60)' : 'rgba(0,0,0,0.55)';
  }

  private dialogInputBackground(): string {
    return this.isDark ? 'rgba(255,255,255,0.10)' : 'rgba(0,0,0,0.06)';
  }

  private sheetBackground(): string {
    return this.isDark ? '#000000' : '#F2F2F7';
  }

  private cellBackground(): string {
    // 鸿蒙列表卡片：玻璃上叠淡白（深色模式叠淡白 8%）
    return this.isDark ? 'rgba(255,255,255,0.08)' : 'rgba(255,255,255,0.45)';
  }

  /** 鸿蒙沉浸光感材质；不支持或低算力设备返回 undefined，回退到系统模糊 + 半透明底 */
  private immersiveMaterial(style: uiMaterial.ImmersiveStyle, materialColor: ResourceColor, interactive: boolean): uiMaterial.Material | undefined {
    if (!uiMaterial.isImmersiveMaterialSupported()) {
      return undefined;
    }
    // 低算力设备上材质会退化成纯色层（没有模糊），回退到半透明底更稳
    if (uiMaterial.getGlobalMaterialLevel() === uiMaterial.MaterialLevel.SMOOTH) {
      return undefined;
    }
    return new uiMaterial.ImmersiveMaterial({
      style: style,
      materialColor: materialColor,
      colorInvert: true,
      applyShadow: true,
      interactive: interactive,
      lightEffect: interactive ? { color: '#FFFFFF' } : undefined
    });
  }

  /** 图标主色 / 次色：随浅深色切换 */
  private iconColor(): string {
    return this.isDark ? '#FFFFFF' : '#000000';
  }

  private iconColorSecondary(): string {
    return this.isDark ? '#A0A0A8' : '#8A8A8E';
  }

  /** 单色图标着色（颜色矩阵）：支持 #RRGGBB / #AARRGGBB / rgb() / rgba()，只换 RGB 保留透明度 */
  private iconTint(color: string): number[] {
    const text: string = color.trim();
    let alpha: number = 1;
    let red: number = 255;
    let green: number = 255;
    let blue: number = 255;
    if (text.startsWith('#')) {
      const hex: string = text.substring(1);
      const value: number = parseInt(hex, 16);
      if (hex.length === 8) {
        alpha = ((value >>> 24) & 255) / 255;
        red = (value >> 16) & 255;
        green = (value >> 8) & 255;
        blue = value & 255;
      } else {
        red = (value >> 16) & 255;
        green = (value >> 8) & 255;
        blue = value & 255;
      }
    } else if (text.startsWith('rgb')) {
      const inner: string = text.substring(text.indexOf('(') + 1, text.lastIndexOf(')'));
      const parts: string[] = inner.split(',');
      if (parts.length >= 3) {
        red = Math.round(parseFloat(parts[0].trim()));
        green = Math.round(parseFloat(parts[1].trim()));
        blue = Math.round(parseFloat(parts[2].trim()));
        if (parts.length >= 4) {
          alpha = parseFloat(parts[3].trim());
        }
      }
    }
    // 注意：颜色矩阵的偏移列是 0~1 归一化值（不是 0~255），否则会被截断成白色
    return [
      0, 0, 0, 0, red / 255,
      0, 0, 0, 0, green / 255,
      0, 0, 0, 0, blue / 255,
      0, 0, 0, alpha, 0
    ];
  }

  /** 重新读取已保存主机：连不上时这些记录仍在本地，界面必须能显示出来。 */
  private refreshSavedHosts(): void {
    try {
      this.savedHosts = GatewayClient.get().savedGateways();
    } catch (err) {
      this.savedHosts = [];
    }
  }

  private hasSavedHost(): boolean {
    return this.savedHosts.length > 0 || this.gatewayName.length > 0 || this.hostAlias.length > 0;
  }

  /**
   * 最近使用的那台已保存主机：活动档案优先，否则取 lastConnectedAt 最大的一条。
   * 注意不能用 savedHosts[0] —— 那是「最早保存」的一条，不是「最近使用」的。
   */
  private recentSavedHost(): SavedGateway | null {
    if (this.savedHosts.length === 0) {
      return null;
    }
    const activeId: string = GatewayClient.get().activeGatewayId();
    for (const gateway of this.savedHosts) {
      if (gateway.id === activeId) {
        return gateway;
      }
    }
    let newest: SavedGateway = this.savedHosts[0];
    for (const gateway of this.savedHosts) {
      if (gateway.lastConnectedAt > newest.lastConnectedAt) {
        newest = gateway;
      }
    }
    return newest;
  }

  /** 未连接时的主机名兜底：最近使用的主机名 → wsUrl 主机段 */
  private savedHostFallbackName(): string {
    const one: SavedGateway | null = this.recentSavedHost();
    if (one === null) {
      return '';
    }
    if (one.name.length > 0) {
      return one.name;
    }
    const url: string = one.wsUrl;
    const start: number = url.indexOf('://') >= 0 ? url.indexOf('://') + 3 : 0;
    const rest: string = url.substring(start);
    const end: number = rest.indexOf('/') >= 0 ? rest.indexOf('/') : rest.length;
    return rest.substring(0, end);
  }

  private hostDisplayName(): string {
    // 活动主机档案里的备注名优先（每台主机各自的 alias），再退回网关上报名与最近使用的主机
    const activeId: string = GatewayClient.get().activeGatewayId();
    for (const gateway of this.savedHosts) {
      if (gateway.id === activeId && gateway.alias !== undefined && gateway.alias.length > 0) {
        return gateway.alias;
      }
    }
    if (this.gatewayName.length > 0) {
      return this.gatewayName;
    }
    const saved: string = this.savedHostFallbackName();
    if (saved.length > 0) {
      return saved;
    }
    return this.hostAlias.length > 0 ? this.hostAlias : '暂无已保存的主机';
  }

  /**
   * 顶部胶囊的主机名：连接中显示网关上报名，未连接/重连中显示「最近使用」的那台。
   * 顺序：网关上报名 → 最近使用主机的备注名/名称 → 旧的全局别名 → 本机。
   * 以前把全局 hostAlias 排在已保存主机前面：只要你给某台主机改过备注，
   * 之后切到别的主机、或冷启动时，胶囊还会顶着上一台的备注名。
   */
  private hostPillLabel(): string {
    if (this.gatewayName.length > 0) {
      return this.gatewayName;
    }
    const recent: SavedGateway | null = this.recentSavedHost();
    if (recent !== null) {
      const name: string = this.savedHostName(recent);
      if (name.length > 0) {
        return name;
      }
    }
    if (this.hostAlias.length > 0) {
      return this.hostAlias;
    }
    return '本机';
  }

  /** 保存编辑表单：备注名与主机类型写入对应主机档案（编辑哪台存哪台）。 */
  private saveHostAlias(): void {
    const alias: string = this.editAlias.trim();
    const activeId: string = GatewayClient.get().activeGatewayId();
    const target: string = this.editingGatewayId.length > 0 ? this.editingGatewayId : activeId;
    GatewayClient.get().renameGateway(target, alias, this.editKind);
    // 活动主机的备注同步到旧 hostAlias 偏好：首页顶部胶囊仍从那里读
    if (target === activeId) {
      this.hostAlias = alias;
      PreferencesStore.get().putString('hostAlias', this.hostAlias);
      AppStorage.setOrCreate<string>('hostAlias', this.hostAlias);
    }
    this.refreshSavedHosts();
    this.hostEditOpen = false;
    this.editingGatewayId = '';
  }

  /** 当前查看的主机是否是活动连接的那台 */
  private isActiveGateway(gateway: SavedGateway): boolean {
    return GatewayClient.get().activeGatewayId() === gateway.id;
  }

  /** 同一物理主机的归组键：网关名一致视为同一台（历史重复配对会攒出多条档案）。 */
  private hostGroupKey(gateway: SavedGateway): string {
    const name: string = gateway.name.trim().toLowerCase();
    if (name.length > 0) {
      return 'name:' + name;
    }
    const url: string = gateway.wsUrl;
    const start: number = url.indexOf('://') >= 0 ? url.indexOf('://') + 3 : 0;
    const rest: string = url.substring(start);
    const end: number = rest.indexOf('/') >= 0 ? rest.indexOf('/') : rest.length;
    let hostEnd: number = end;
    const colon: number = rest.indexOf(':');
    if (colon >= 0 && colon < end) {
      hostEnd = colon;
    }
    return 'url:' + rest.substring(0, hostEnd).toLowerCase();
  }

  /** 去重后的主机列表：同一台只留一条——组里有活动档案优先保留它，否则留最近连接的；按最近连接排序。 */
  private distinctHosts(): SavedGateway[] {
    const activeId: string = GatewayClient.get().activeGatewayId();
    const keys: string[] = [];
    const lists: SavedGateway[][] = [];
    for (const gateway of this.savedHosts) {
      const key: string = this.hostGroupKey(gateway);
      const idx: number = keys.indexOf(key);
      if (idx < 0) {
        keys.push(key);
        lists.push([gateway]);
      } else {
        lists[idx].push(gateway);
      }
    }
    const result: SavedGateway[] = [];
    for (const list of lists) {
      let kept: SavedGateway = list[0];
      for (const item of list) {
        if (item.id === activeId) {
          kept = item;
          break;
        }
      }
      if (kept.id !== activeId) {
        for (const item of list) {
          if (item.lastConnectedAt > kept.lastConnectedAt) {
            kept = item;
          }
        }
      }
      result.push(kept);
    }
    result.sort((a: SavedGateway, b: SavedGateway) => b.lastConnectedAt - a.lastConnectedAt);
    return result;
  }

  /** 勾选一台时，同组的重复档案 id 一并返回（删除时一起清掉）。 */
  private duplicateIdsFor(id: string): string[] {
    const target: SavedGateway | undefined = this.savedHosts.find((item: SavedGateway) => item.id === id);
    if (target === undefined) {
      return [id];
    }
    const key: string = this.hostGroupKey(target);
    const ids: string[] = [];
    for (const item of this.savedHosts) {
      if (this.hostGroupKey(item) === key) {
        ids.push(item.id);
      }
    }
    return ids;
  }

  /** 行显示名：备注名 → 网关上报名 → wsUrl 主机段 */
  private savedHostName(gateway: SavedGateway): string {
    if (gateway.alias !== undefined && gateway.alias.length > 0) {
      return gateway.alias;
    }
    if (gateway.name.length > 0) {
      return gateway.name;
    }
    const url: string = gateway.wsUrl;
    const start: number = url.indexOf('://') >= 0 ? url.indexOf('://') + 3 : 0;
    const rest: string = url.substring(start);
    const end: number = rest.indexOf('/') >= 0 ? rest.indexOf('/') : rest.length;
    return rest.substring(0, end);
  }

  /** 行图标类型：档案里有 deviceKind 用它，否则按电脑 */
  private savedHostKind(gateway: SavedGateway): string {
    return gateway.deviceKind !== undefined && gateway.deviceKind.length > 0
      ? gateway.deviceKind : 'desktop';
  }

  /** 行副标题：活动主机看连接状态，其它主机固定「点击连接」 */
  /** 主机行第二行的状态文案：徽标后面只留短状态，避免长文案把徽标挤成两行。 */
  private hostRowStatusLabel(gateway: SavedGateway): string {
    if (!this.isActiveGateway(gateway)) {
      return '点击连接';
    }
    if (this.connection === 'connected') {
      return '已连接';
    }
    if (this.connection === 'connecting') {
      return '连接中…';
    }
    return this.credentialRejected ? '凭据失效 · 点击重新配对' : '点击连接';
  }

  private savedHostSubLabel(gateway: SavedGateway): string {
    if (!this.isActiveGateway(gateway)) {
      return '点击连接';
    }
    if (this.connection === 'connected') {
      return '当前主机 · 已连接';
    }
    return this.credentialRejected ? '设备凭据已失效 · 点击重新配对' : '点击连接';
  }

  /** 编辑模式勾选/取消一台主机（多选删除，对齐小程序 host-select） */
  private toggleHostSelected(id: string): void {
    const index: number = this.hostSelectedIds.indexOf(id);
    if (index >= 0) {
      const next: string[] = this.hostSelectedIds.slice();
      next.splice(index, 1);
      this.hostSelectedIds = next;
    } else {
      this.hostSelectedIds = this.hostSelectedIds.concat(id);
    }
  }

  /** 删除勾选的主机（对齐小程序 confirmDeleteHosts）：同名重复档案一并移除。 */
  private deleteSelectedHosts(): void {
    const ids: string[] = [];
    for (const id of this.hostSelectedIds) {
      for (const dup of this.duplicateIdsFor(id)) {
        if (ids.indexOf(dup) < 0) {
          ids.push(dup);
        }
      }
    }
    for (const id of ids) {
      GatewayClient.get().removeGateway(id);
    }
    this.hostSelectedIds = [];
    this.refreshSavedHosts();
    // 删到一台不剩且当前没有连接：收起面板（对齐小程序删除后刷新列表）
    if (this.distinctHosts().length === 0 && this.connection !== 'connected') {
      this.hostSheetOpen = false;
    }
  }

  /**
   * 连上/重连后立刻校准一次会话列表：
   * 断线期间桌面端可能开跑或跑完，重连后不能干等下一拍轮询。
   */
  onConnectionChanged(): void {
    this.refreshSavedHosts();
    if (this.connection === 'connected') {
      SessionStore.get().refreshSessionsNow();
    }
  }

  aboutToAppear(): void {
    AppStorage.setOrCreate<boolean>('deepseekImportEnabled',
      PreferencesStore.get().getBoolean('deepseekImportEnabled', false));
    this.sessionsSortByActivity = PreferencesStore.get().getBoolean('workspaceSortsAllSessionsByActivity', false);
    // 上次选的工作区：先按本地记忆恢复，等 workspace 列表到手后再校验一次（validateSavedWorkspace）
    const savedWs: string = PreferencesStore.get().getString('wsFilter', 'all');
    this.wsFilter = savedWs.length > 0 ? savedWs : 'all';
    this.refreshSavedHosts();
    this.applyStatusBarWhite();
    // 键盘出现时不移动整页，只让底部弹层自己上浮
    try {
      this.getUIContext().setKeyboardAvoidMode(KeyboardAvoidMode.NONE);
    } catch (ignored) {
    }
    // 抽屉宽度：min(屏宽 × 0.76, 360)（对齐小程序 drawerW）
    try {
      const screenW: number = this.getUIContext().px2vp(display.getDefaultDisplaySync().width);
      this.drawerWidth = Math.min(Math.round(screenW * 0.76), 360);
    } catch (ignored) {
    }
  }

  /** 平板两栏左栏：Hero + 工作区卡片 + 新建会话（对齐 iOS iPad 首页左栏） */
  @Builder
  homeHeroActions() {
    Column() {
          // ── Hero ──
          Column({ space: 6 }) {
            Text('探索未至之境')
              .fontSize(25)
              .fontWeight(FontWeight.Bold)
              .fontColor('#FFFFFF')
            // 未连接：介绍文案；连上网关：显示产品/版本标识（对齐 iOS 首页 Hero 副标题）
            Text(this.connection === 'connected' ? 'DeepSeek Harness 预览版' : '从想法到落地，一个对话即可。')
              .fontSize(13)
              .fontColor('rgba(255,255,255,0.65)')
          }
          .alignItems(HorizontalAlign.Start)
          .width('100%')
          .margin({ top: 60, bottom: 18 })
          // ── 工作区卡片 ──
          // Bot 首页卡片同款玻璃 + 手动光感（按压 Q 弹 + 手指流光），圆角 21
          PressLightGlass({ radiusVp: 21, pressScale: 0.98, dimmed: this.wsMenuOpen }) {
            Row({ space: 10 }) {
              Image($r('app.media.workspace_folder_blue'))
                .height(26)
                .objectFit(ImageFit.Contain)
              Column({ space: 2 }) {
                Text(this.workspaceTitle())
                  .fontSize(15) // 30rpx（对齐小程序 .ws-title）
                  .fontWeight(FontWeight.Medium)
                  .fontColor('#FFFFFF')
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                Text(this.workspaceSubtitle())
                  .fontSize(12) // 24rpx（对齐小程序 .ws-path）
                  .fontColor('rgba(255,255,255,0.55)')
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)
              Row({ space: 8 }) {
                Circle({ width: 7, height: 7 }).fill(this.statusColor())
                Image($r('app.media.ic_dir_chevron_mist'))
                  .height(14)
                  .fillColor('rgba(255,255,255,0.5)')
              }
            }
            .width('100%')
            .padding({ top: 14, bottom: 14, left: 16, right: 16 })
            .onAreaChange((oldValue: Area, newValue: Area) => {
              this.wsCardW = Number(newValue.width);
              this.wsCardH = Number(newValue.height);
            })
            .onClick(() => {
              this.wsMenuOpen = !this.wsMenuOpen;
            })
            // 系统菜单：打开时卡片隐藏（保留布局做锚点），关闭后恢复
            .bindMenu(this.wsMenuOpen, this.workspaceMenuBuilder(), {
              // 描边用中性色，深色模式下不再出现系统蓝边
              outlineColor: this.separatorColor(),
              outlineWidth: 1,
              // 菜单中心对齐工作区卡片（比默认贴在卡片下方更高）
              anchorPosition: {
                // 菜单比卡片窄：补偿容器差值后水平居中
                x: (this.wsCardW - (this.wsMenuWidth() + 15)) / 2,
                // 垂直方向不再居中上浮：菜单顶贴着卡片顶向下展开，整体位置更低
                y: 0
              },
              onWillDisappear: () => {
                this.wsMenuOpen = false;
              },
              onDisappear: () => {
                this.wsMenuOpen = false;
              },
              onDidDisappear: () => {
                this.wsMenuOpen = false;
              }
            })
            .opacity(this.wsMenuOpen ? 0 : 1)
            .hitTestBehavior(this.wsMenuOpen ? HitTestMode.None : HitTestMode.Default)
          }

          // ── 新建会话 ──
          // 同一套玻璃 + 光感（对齐「与 X 聊聊」卡：radius 19 + minHeight 46）
          // 自定义组件不能链属性：margin/width 挂外层包裹
          Column() {
            PressLightGlass({ radiusVp: 19, pressScale: 0.98 }) {
              Row() {
                // plus-circle：24vp 玻璃圆（48rpx）——玻璃卡上的一层淡白圆底即可
                Row() {
                  Text('＋')
                    .fontSize(15) // 30rpx 图标（对齐小程序 .plus-img）
                    .fontColor('#FFFFFF')
                }
                .width(28)
                .height(28)
                .borderRadius(14)
                .justifyContent(FlexAlign.Center)
                .backgroundColor('rgba(255,255,255,0.07)')
                .margin({ right: 11 })
                Text(this.creating ? '正在新建…' : '新建会话')
                  .fontSize(15) // 30rpx（对齐小程序 .new-session-text）
                  .fontWeight(FontWeight.Bold)
                  .fontColor('#FFFFFF')
              }
              .width('100%')
              .justifyContent(FlexAlign.Center)
              .constraintSize({ minHeight: 46 })
              .padding({ top: 10.5, bottom: 10.5 })
              .enabled(!this.creating)
              .opacity(this.creating ? 0.6 : 1)
              .onClick(() => {
                this.createSession();
              })
            }
          }
          .width('100%')
          .margin({ top: 21, bottom: 21 })

          if (this.createHint.length > 0) {
            Text(this.createHint)
              .fontSize(12)
              .fontColor('#FF6B60')
              .width('100%')
              .margin({ bottom: 10 })
          }

    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  /** 平板两栏右栏：最近会话（标题 + 搜索 + 列表，对齐 iOS iPad 首页右栏） */
  @Builder
  homeRecentBlock() {
    Column() {
          // ── 最近会话 / 全部会话 / 多选 ──
          Row() {
            Text(this.sessionSelectionMode
              ? ('已选 ' + this.selectedSessionIds.length.toString() + ' 个会话')
              : (this.wsFilter === 'all' ? '全部会话' : '最近会话'))
              .fontSize(14)
              .fontWeight(FontWeight.Medium)
              .fontColor('#FFFFFF')
            Blank()
            if (this.sessionSelectionMode) {
              Text('取消')
                .fontSize(14)
                .fontColor('rgba(255,255,255,0.88)')
                .padding({ left: 10, right: 2, top: 4, bottom: 4 })
                .onClick(() => {
                  this.exitSessionSelection();
                })
            } else {
              Text(this.statusText())
                .fontSize(12)
                .fontColor(this.statusColor())
            }
          }
          .width('100%')
          .margin({ bottom: 12 })

          // ── 搜索条 + 右侧操作（排序切换 / 批量归档）──
          Row({ space: 8 }) {
            Row({ space: 8 }) {
              Image($r('app.media.search_white_thin'))
                .width(20)
                .height(20)
                .objectFit(ImageFit.Contain)
                .opacity(0.68)
              TextInput({ text: this.search, placeholder: '搜索会话内容' })
                .caretStyle({ width: 1 })
                .fontSize(16)
                .fontColor('rgba(255,255,255,0.92)')
                .placeholderColor('rgba(255,255,255,0.58)')
                .backgroundColor(Color.Transparent)
                .padding(0)
                .height('100%')
                .layoutWeight(1)
                .onChange((value: string) => {
                  this.search = value;
                })
            }
            .layoutWeight(1)
            .height(42)
            .padding({ left: 12, right: 12 })
            .borderRadius(13)
            .border({ width: 1, color: 'rgba(255,255,255,0.15)' })
            .backgroundEffect({ radius: 1.5, saturation: 1, brightness: 1 })
            .linearGradient({
              angle: 165,
              colors: [['rgba(255,255,255,0.05)', 0], ['rgba(255,255,255,0.012)', 1]]
            })

            if (this.sessionSelectionMode) {
              Stack({ alignContent: Alignment.Center }) {
                Image($r('app.media.trash_red'))
                  .width(19)
                  .height(19)
                  .objectFit(ImageFit.Contain)
                  .opacity(this.connection === 'connected' && this.selectedSessionIds.length > 0 ? 1 : 0.35)
              }
              .width(42)
              .height(42)
              .borderRadius(13)
              .border({ width: 1, color: 'rgba(255,255,255,0.15)' })
              .backgroundColor(this.connection === 'connected' && this.selectedSessionIds.length > 0
                ? 'rgba(255,90,95,0.12)' : 'rgba(255,255,255,0.04)')
              .id('session-archive-selection')
              .onClick(() => {
                this.beginArchiveSelection();
              })
            } else if (this.wsFilter === 'all') {
              Stack({ alignContent: Alignment.Center }) {
                Image(this.sessionsSortByActivity ? $r('app.media.session_sort_group') : $r('app.media.session_sort_activity'))
                  .width(20)
                  .height(20)
                  .objectFit(ImageFit.Contain)
                  .opacity(0.92)
              }
              .width(42)
              .height(42)
              .borderRadius(13)
              .border({ width: 1, color: 'rgba(255,255,255,0.15)' })
              .backgroundColor('rgba(255,255,255,0.06)')
              .id('session-sort-toggle')
              .onClick(() => {
                this.toggleSessionSort();
              })
            }
          }
          .width('100%')
          .margin({ bottom: 14 })

          // ── 会话列表（对齐小程序 .session-list / .session-row / .session-section）──
          if (this.filtered().length === 0) {
            // 空会话不算会话（已过滤），所以这里也按「可见集」判断是否真的没有会话
            Text(this.visibleSessions().length === 0 ? '暂无会话' : '没有匹配的会话')
              .fontSize(15)
              .fontColor('rgba(255,255,255,0.5)')
              .width('100%')
              .textAlign(TextAlign.Start)
              .padding(18)
              .borderRadius(15)
              .backgroundColor('rgba(255,255,255,0.04)')
              .margin({ bottom: 8 })
          } else if (this.wsFilter === 'all' && this.sessionsSortByActivity) {
            // 全部会话 · 跨工作区按最近活动：运行中优先，其余 updatedAt 倒序；置顶不参与排序
            ForEach(this.activityRows(), (item: SessionSummary, index: number) => {
              this.sessionRow(item, index === this.activityRows().length - 1)
            }, (item: SessionSummary) => this.sessionKey(item))
          } else if (this.wsFilter === 'all') {
            // 全部会话：按工作区分区，未分组排最后，每区默认只显示 5 条
            ForEach(this.sessionSections(), (sec: SessionSection, si: number) => {
              Column() {
                Row({ space: 10 }) {
                  Text(sec.title)
                    .fontSize(12)
                    .fontColor('rgba(255,255,255,0.55)')
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .constraintSize({ maxWidth: '55%' })
                  // 与会话行分割线一致：0.5vp / rgba(255,255,255,0.10)
                  Row()
                    .layoutWeight(1)
                    .height(0.5)
                    .backgroundColor('rgba(255,255,255,0.10)')
                  Text(sec.rows.length + ' 个会话')
                    .fontSize(11)
                    .fontColor('rgba(255,255,255,0.55)')
                    .margin({ left: 10 })
                }
                .width('100%')
                .alignItems(VerticalAlign.Center)
                .padding({ bottom: 8 })
                .margin({ top: si === 0 ? 8 : 24 })
                ForEach(sec.shown, (item: SessionSummary, index: number) => {
                  this.sessionRow(item, sec.lastSection && sec.toggleLabel.length === 0 && index === sec.shown.length - 1)
                }, (item: SessionSummary) => this.sessionKey(item))
                if (sec.toggleLabel.length > 0) {
                  this.sessionToggle(sec.toggleLabel, sec.expanded, sec.id)
                }
              }
              .width('100%')
            }, (sec: SessionSection) => this.sectionKey(sec))
          } else {
            // 最近会话 / 单个工作区：默认只显示 12 条
            ForEach(this.recentRows(), (item: SessionSummary, index: number) => {
              this.sessionRow(item, this.filtered().length <= this.recentLimit() && index === this.recentRows().length - 1)
            }, (item: SessionSummary) => this.sessionKey(item))
            if (this.filtered().length > this.recentLimit()) {
              this.sessionToggle(this.recentExpanded ? '收起' : ('展开其余 ' + (this.filtered().length - this.recentLimit()) + ' 个会话'), this.recentExpanded, '')
            }
          }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  /** 是否平板/宽屏（>=840vp）：对齐 iOS iPad 的两栏首页 */
  private isWideLayout(): boolean {
    try {
      return isWideWidth(this.getUIContext().px2vp(display.getDefaultDisplaySync().width));
    } catch (err) {
      return false;
    }
  }

  build() {
    NavDestination() {
      // 左上对齐：抽屉必须从屏幕左缘 (x=0) 展开，默认居中会把它推到中间
      Stack({ alignContent: Alignment.TopStart }) {
        // ── 侧栏底层：常驻挂载，打开时自身向右展开（对齐小程序 drawer translateX(-100%) → 0）──
        this.drawerOverlay()

        // ── 首页内容层：深海背景 + 内容同层，整体右移并被左侧圆角裁切；侧栏展开时上下同时内缩（对齐小程序 home-content-wrap）──
        Stack({ alignContent: Alignment.TopStart }) {
          // 深海鲸鱼背景：首页恒用深海背景，不随明暗主题变化（对齐小程序 .deep-bg）
          Stack() {
            // 底层：原生实时流体光带（XComponent + GLES3，时钟对齐 iOS，同一时刻相位/颜色一致）
            NativeFluidLayer({ active: !this.drawerOpen && !this.homeScrolling })
            // 其余图层（网格/鲸鱼点阵/底部压暗）由 OceanBackground 绘制，透出底层流体
            OceanBackground({
              active: !this.drawerOpen && !this.homeScrolling,
              includeFluid: false
            })
          }
          .width('100%')
          .height('100%')

          Scroll() {
          Column() {
          // ── 顶栏：品牌 + 两个圆形玻璃按钮 ──
          Row() {
            // 品牌硬币：App 图标六边形（fluKe）做成 3D 硬币，拖动可上下左右翻转
            FluKeCoin({
              diameter: 36,
              onTap: () => {
                this.openDrawer();
              }
            })
              .margin({ right: 6 })
              .translate({ y: -1 })
            // 文字标：与徽章同高，垂直居中（对齐小程序 brand-row）
            Image($r('app.media.wordmark_white'))
              .width(52)
              .height(15)
              .objectFit(ImageFit.Contain)
              .margin({ right: 9 })
            // HARNESS 徽章：19rpx 字 / 30rpx 高 / 8rpx 圆角
            Text('HARNESS')
              .fontSize(9.5)
              .fontWeight(FontWeight.Bold)
              .fontColor('#10151F')
              .backgroundColor('#FFFFFF')
              .borderRadius(4)
              .height(15)
              .padding({ left: 6, right: 6 })
              .textAlign(TextAlign.Center)
              .letterSpacing(0.5)
            Blank()
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)
          .margin({ bottom: 22 })
          .onClick(() => {
            this.openDrawer();
          })

          // ── 主机行：主机胶囊（左） + 配对/设置圆形玻璃钮（右） ──
          Row() {
            // 主机胶囊：点击打开主机切换面板（外层固定 49 = 圆钮高度，保证垂直居中对齐）。
            // 卡片同款玻璃 + 光感；圆角 999 = 按高度截半的胶囊
            Column() {
              PressLightGlass({ radiusVp: 999, pressScale: 0.96 }) {
                Row({ space: 8 }) {
                  // 两个隧道标记同一时刻只显示一个：当前链路实际走哪条就显示哪条，
                  // 都未就绪时优先显示已启用的那条（避免胶囊里并排两个图标）。
                  if (this.activeTunnelMark() === 'tailscale') {
                    TailscaleMarkView({
                      connected: this.tailscaleStage === 'ready',
                      tint: 'rgba(255,255,255,0.85)',
                      markSize: 18
                    })
                  } else if (this.activeTunnelMark() === 'easytier') {
                    EasyTierMarkView({
                      connected: this.easyTierTunnelStage === 'ready',
                      engineEnabled: this.easyTierTunnelEnabled,
                      // 没连上（含未启用）保持动效，和 Tailscale 九点一致
                      animateAlways: true,
                      tint: 'rgba(255,255,255,0.85)',
                      markSize: 18
                    })
                  } else if (this.activeTunnelMark() === 'cloudflare') {
                    Image($r('app.media.route_cloudflare_white'))
                      .width(18)
                      .height(18)
                      .objectFit(ImageFit.Contain)
                  }
                  if (this.editKind === 'server') {
                    ServerGlyph({ glyphSize: 18, darkColor: '#FFFFFF', lightColor: '#FFFFFF' })
                  } else {
                    HostGlyph({ glyphSize: 18, darkColor: '#FFFFFF', lightColor: '#FFFFFF' })
                  }
                  Text(this.hostPillLabel())
                    .fontSize(14)
                    .fontColor('#FFFFFF')
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .constraintSize({ maxWidth: 200 })
                  Circle({ width: 8, height: 8 }).fill(this.hostPillDotColor())
                  Image($r('app.media.chev_down_white'))
                    .height(13)
                }
                .padding({ left: 14, right: 14, top: 7, bottom: 7 })
                .onClick(() => {
                  this.refreshSavedHosts();
                  this.hostSheetOpen = true;
                })
              }
            }
            .height(49)
            .justifyContent(FlexAlign.Center)

            Blank()

            // 配对（person-key）：玻璃圆钮 + 配对菜单。
            // 卡片同款玻璃 + 光感；圆角保持 49 圆钮（24.5）
            Stack({ alignContent: Alignment.TopEnd }) {
              PressLightGlass({ radiusVp: 24.5, pressScale: 0.96, dimmed: this.pairMenuOpen }) {
                Row() {
                  Image($r('app.media.person_key_white'))
                    // 与 Bot 模式同一尺寸：Bot 是 28，这里是 23，两模式首页并排看会明显不一致
                    .height(28)
                    .objectFit(ImageFit.Contain)
                }
                .width(49)
                .height(49)
                .justifyContent(FlexAlign.Center)
                .onAreaChange((oldArea: Area, newArea: Area) => {
                  const gx: number = Number(newArea.globalPosition.x);
                  if (isFinite(gx) && gx > 0) {
                    this.pairBtnX = gx;
                  }
                })
                .onClick(() => {
                  this.pairMenuOpen = !this.pairMenuOpen;
                })
                .bindMenu(this.pairMenuOpen, this.pairMenuBuilder(), {
                  outlineColor: this.separatorColor(),
                  outlineWidth: 1,
                  anchorPosition: { x: this.pairMenuAnchorX(), y: 56 },
                  onWillDisappear: () => {
                    this.pairMenuOpen = false;
                  },
                  onDisappear: () => {
                    this.pairMenuOpen = false;
                  },
                  onDidDisappear: () => {
                    this.pairMenuOpen = false;
                  }
                })
                .opacity(this.pairMenuOpen ? 0 : 1)
                .hitTestBehavior(this.pairMenuOpen ? HitTestMode.None : HitTestMode.Default)
              }
            }

            // 设置：玻璃圆钮（打开左侧栏同一套设置页）。
            // 卡片同款玻璃 + 光感；自定义组件不能链属性，间距挂外层包裹容器上
            Column() {
              PressLightGlass({ radiusVp: 24.5, pressScale: 0.96 }) {
                Row() {
                  Image($r('app.media.settings_white'))
                    .height(23)
                    .objectFit(ImageFit.Contain)
                }
                .width(49)
                .height(49)
                .justifyContent(FlexAlign.Center)
                .onClick(() => {
                  this.pageStack.pushPathByName('app-settings', null);
                })
              }
            }
            .margin({ left: 10.6 })
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)
          .margin({ top: 0, bottom: 24 })
          .onAreaChange((oldValue: Area, newValue: Area) => {
            this.rowY = Number(newValue.globalPosition.y);
            this.rowH = Number(newValue.height);
          })

          // ── 平板/宽屏：对齐 iOS iPad 两栏布局（左：Hero/工作区/新建会话；右：最近会话）──
          if (this.isWideLayout()) {
            Row({ space: 44 }) {
              Column() {
                this.homeHeroActions()
              }
              .layoutWeight(46)
              .alignItems(HorizontalAlign.Start)

              Column() {
                this.homeRecentBlock()
              }
              .layoutWeight(54)
              .alignItems(HorizontalAlign.Start)
            }
            .width('100%')
            .constraintSize({ maxWidth: HOME_MAX_WIDTH })
            .alignItems(VerticalAlign.Top)
          } else {
            this.homeHeroActions()
            this.homeRecentBlock()
          }
          }
          .width('100%')
          // 内容不足一屏时也保持顶部对齐（否则 Scroll 会把短内容垂直居中）
          .constraintSize({ minHeight: '100%' })
          .padding({ left: 22, right: 22, top: (this.safeTopStorage > 0 ? this.safeTopStorage : 38.9) + 14, bottom: (this.safeBottomStorage > 0 ? this.safeBottomStorage : 28) + 12 })
          }
          .width('100%')
          .height('100%')
          .scrollBar(BarState.Off)
          .edgeEffect(EdgeEffect.Spring)
          // 滚动期间暂停背景动效（对齐 iOS WorkspaceScrollPhaseObserver：scrollPhase != idle 即暂停）
          .onScrollStart(() => {
            this.homeScrolling = true;
          })
          .onScrollStop(() => {
            this.homeScrolling = false;
          })

          // 抽屉遮罩：压在内容层内部，点击收回（对齐小程序 .drawer-mask，必须留在本层才能贴合圆角）
          if (this.drawerOpen) {
            Column()
              .width('100%')
              .height('100%')
              .backgroundColor('rgba(0,0,0,0.16)')
              .onClick(() => {
                this.drawerOpen = false;
                Haptics.play();
              })
          }
        }
        .width('100%')
        // 侧栏展开时上下缩小：高度减去上下各一份内缩，再整体下移一份，保证上下留白一致
        .height(this.drawerOpen ? ('calc(100% - ' + (this.drawerInsetVp() * 2) + 'vp)') : '100%')
        // 左上/左下圆角 + clip：小程序 contentCornerRadius 为 48（单位 px≈vp），非 rpx
        .borderRadius({ topLeft: this.drawerOpen ? 48 : 0, bottomLeft: this.drawerOpen ? 48 : 0 })
        .clip(true)
        .translate({ x: this.drawerShift(), y: this.drawerInsetVp() })
        .animation({ duration: 320, curve: Curve.FastOutSlowIn })
        // 抽屉展开时内容层浮起：左侧投影 + 细边，形成「卡片盖在侧栏上」的层次
        .shadow(this.drawerOpen
          ? { radius: 30, color: this.isDark ? 'rgba(0,0,0,0.62)' : 'rgba(0,0,0,0.24)', offsetX: -10, offsetY: 0 }
          : { radius: 0, color: 'rgba(0,0,0,0)', offsetX: 0, offsetY: 0 })
        .border({
          width: this.drawerOpen ? 0.5 : 0,
          color: this.isDark ? 'rgba(255,255,255,0.10)' : 'rgba(0,0,0,0.08)'
        })
        // 首页横向手势：右滑打开左侧栏，左滑打开会话设置（只吃横向滑动，避免抢走 Scroll 的竖向手势）
        .gesture(
          PanGesture({ fingers: 1, direction: PanDirection.Horizontal, distance: 12 })
            .onActionEnd((event: GestureEvent) => {
              this.onHomeSwipeEnd(event);
            })
        )

        // ── 以下浮层必须留在根层：跟随内容层会被 translate/clip 影响 ──
        // 会话长按菜单的锚点：固定在屏幕正中，系统菜单从这里展开，因此居中显示
        Column()
          .width(1)
          .height(1)
          .position({ x: this.menuAnchorX(), y: this.menuAnchorY() })
          .bindMenu(this.sessionMenuOpen, this.sessionActionMenu(), {
            placement: Placement.BottomLeft,
            onWillDisappear: () => {
              this.sessionMenuOpen = false;
            },
            onDisappear: () => {
              this.sessionMenuOpen = false;
            }
          })
        // 重命名 / 归档确认：居中玻璃弹窗（与长按菜单同款材质）
        if (this.renameSessionOpen) {
          this.renameSessionAlert()
        }
        if (this.archiveConfirmIds.length > 0) {
          this.archiveSessionAlert()
        }
        // 半模态锚点：ArkUI 同一个节点只能挂一个 bindSheet（后挂的会把前面的覆盖掉），
        // 所以「添加工作区」「设备认证」各用一个 1×1 隐形锚点，避免互相顶掉。
        Column()
          .width(1)
          .height(1)
          .opacity(0.01)
          .bindSheet($$this.dirSheetOpen, this.dirSheetContent(), {
            height: '82%',
            dragBar: false,
            showClose: false,
            preferType: SheetType.BOTTOM,
            backgroundColor: this.immersiveSupported() ? Color.Transparent : (this.isDark ? '#2E2E2E' : '#F7F8FA'),
            systemMaterial: this.hostSheetMaterial(),
            onDisappear: () => {
              this.closeDirSheet();
            }
          })
        Column()
          .width(1)
          .height(1)
          .opacity(0.01)
          .bindSheet($$this.manualSheetOpen, this.manualSheetOverlay(), {
            height: '58%',
            dragBar: false,
            showClose: false,
            preferType: SheetType.BOTTOM,
            backgroundColor: this.immersiveSupported() ? Color.Transparent : (this.isDark ? '#2E2E2E' : '#F7F8FA'),
            systemMaterial: this.hostSheetMaterial(),
            onDisappear: () => {
              this.manualHint = '';
            }
          })

      }
      .width('100%')
      .height('100%')
      // 抽屉打开时根层为白色：圆角裁开处透出白色，才能看出圆角（对齐小程序 .home-root #FFFFFF）
      .backgroundColor(this.drawerOpen ? (this.isDark ? '#181A1F' : '#FFFFFF') : this.bg())
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
      // 系统半模态：ImmersiveMaterial（沉浸光感）+ 空间动效；不支持时回退半透明底
      .bindSheet($$this.hostSheetOpen, this.hostSheetContent(), {
        height: '65%',
        dragBar: false,
        showClose: false,
        preferType: SheetType.BOTTOM,
        backgroundColor: this.immersiveSupported() ? Color.Transparent : (this.isDark ? '#2E2E2E' : '#F7F8FA'),
        systemMaterial: this.hostSheetMaterial(),
        onDisappear: () => {
          this.hostEditMode = false;
          this.hostSelectedIds = [];
          this.editingGatewayId = '';
          this.hostEditOpen = false;
          this.hostDeleteOpen = false;
          this.routeSheetOpen = false;
          this.routeSegmentNote = '';
        }
      })
    }
    .hideTitleBar(true)
    .onShown(() => {
      // 回到首页：登记可见并重写白字
      this.applyStatusBarWhite();
    })
    .onHidden(() => {
      // 压栈到别的页面：颜色由路由回调 didShow 决定（浅色页面需要黑字），这里只做兜底刷新
      StatusBarStyle.refresh();
    })
    .backgroundColor(this.drawerOpen ? (this.isDark ? '#181A1F' : '#FFFFFF') : this.bg())
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
  }

  /** 会话 cwd 是否落在某个工作区目录下（用于判断「未分组」空会话能否复用） */
  private cwdInsideAnyWorkspace(cwd: string): boolean {
    if (cwd.length === 0) {
      return false;
    }
    for (const ws of this.workspaces) {
      const path: string = ws.path;
      if (path.length === 0) {
        continue;
      }
      if (cwd === path || cwd.startsWith(path)) {
        return true;
      }
    }
    return false;
  }

  private createSession(): void {
    // 首页正在按某个工作区筛选时，新建会话要落在该工作区（不是「未分组」）。
    // 带 workspaceId 调 Host 创建，Host 会把会话挂到该工作区，并把 cwd 设成工作区路径；
    // 会话页输入框右上角的工作区胶囊就是按 cwd 匹配工作区的。
    const targetWorkspaceId: string = (this.wsFilter !== 'all' && this.wsFilter !== 'ungrouped')
      ? this.wsFilter : '';
    let targetWorkspacePath: string = '';
    for (const ws of this.workspaces) {
      if (ws.workspaceId === targetWorkspaceId) {
        targetWorkspacePath = ws.path;
        break;
      }
    }
    // 上一次新建、还没发过消息的空会话：直接接着用它。
    // 空会话不进列表（dsh 端一致），每点一次就造一个只会在主机上堆一串看不见的会话。
    // 但如果当前选中了某个工作区，只有当这个空会话本来就属于该工作区时才复用，
    // 否则会「新建会话直接进了别的工作区/未分组」。
    const reusable: string = SessionStore.reusableBlankSessionId(this.sessions);
    if (reusable.length > 0) {
      let reusableCwd: string = '';
      for (const one of this.sessions) {
        if (one.id === reusable) {
          reusableCwd = one.cwd;
          break;
        }
      }
      let reusableMatches: boolean = false;
      if (targetWorkspaceId.length > 0) {
        // 选中某工作区：只复用本来就落在该工作区里的空会话
        reusableMatches = targetWorkspacePath.length > 0
          && (reusableCwd === targetWorkspacePath || reusableCwd.startsWith(targetWorkspacePath));
      } else {
        // 全部会话 / 未分组：只复用「不属于任何工作区」的空会话。
        // 之前这里直接复用上一次的空会话，如果它是在某个工作区里创建的，
        // 点「未分组/全部会话」新建进去就显示成那个工作区了。
        reusableMatches = !this.cwdInsideAnyWorkspace(reusableCwd);
      }
      if (reusableMatches) {
        SessionStore.get().open(reusable);
        openSessionRoute(this.pageStack);
        return;
      }
    }
    this.creating = true;
    this.createHint = '';
    // 新会话按「新会话默认配置 → Agent 预设」创建（网关不持久化默认预设，需客户端显式传）
    const defaultPreset: string = AppStorage.get<string>('defaultAgentPreset') ?? '';
    const presetToUse: string = defaultPreset.length > 0
      ? defaultPreset : PreferencesStore.get().getString('defaultAgentPreset', '');
    GatewayClient.get().createSession(targetWorkspaceId, presetToUse).then((id: string) => {
      this.creating = false;
      // 记成「可复用的空会话」：下次点新建直接回来，不再多造一个
      SessionStore.rememberBlankSession(id);
      SessionStore.get().open(id);
      // 立刻刷新会话列表/工作区归属：会话页胶囊按 cwd 判断工作区，
      // 列表帧没到之前会先显示「未分组」，看起来就像没进工作区。
      SessionStore.get().refreshSessionsNow();
      GatewayClient.get().requestWorkspaces().catch(() => {
      });
      setTimeout(() => {
        SessionStore.get().refreshSessionsNow();
      }, 700);
      // 会话页胶囊按 cwd 匹配工作区，列表帧晚到时第一眼会显示「未分组」：
      // 把目标工作区先作为 pending 交给会话页，进去就直接显示正确分区。
      if (targetWorkspaceId.length > 0) {
        let targetTitle: string = targetWorkspaceId.substring(0, 8);
        for (const ws of this.workspaces) {
          if (ws.workspaceId === targetWorkspaceId) {
            targetTitle = ws.title.length > 0 ? ws.title : ws.path;
            break;
          }
        }
        AppStorage.setOrCreate<string>('pendingSessionWorkspaceSessionId', id);
        AppStorage.setOrCreate<string>('pendingSessionWorkspaceId', targetWorkspaceId);
        AppStorage.setOrCreate<string>('pendingSessionWorkspaceLabel', targetTitle);
      }
      openSessionRoute(this.pageStack);
    }).catch((error: Error) => {
      this.creating = false;
      this.createHint = error.message.length > 0 ? error.message : '创建会话失败';
    });
  }
}

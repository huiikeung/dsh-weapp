/**
 * Bot 独立聊天页（对齐 dsh-mobile BotPrivateChatView + docs/bot-mode-ios-spec.md §4）。
 *
 * 顶部：原生标题栏（HdsNavDestination）—— 内容从标题栏下滚过时系统渐变模糊 + 沉浸光感材质，
 *       与工作模式会话页（ConversationPage）完全同一套；标题栏内是「玻璃返回圆钮 + 身份（头像/名字/
 *       副标题）+ 玻璃更多圆钮」三件套（按钮 36、图标与文字色同一套 navIcon 色）。
 * 正文：消息时间线（§4.3）—— 头像 28、头像与气泡间距 8、气泡内边距 14×12、圆角 20、
 *       内容最大宽 292（手机）/ 720（平板）、行间距 18；气泡下方 11pt 时间与发送状态；
 *       群聊发言者 12pt；活动行居中（文案 + 头像 18 + 名字）；实时工作行头像 28 +「· N 秒」。
 * 底部：待处理交互卡（提问 / 审批，时间线内 BotCard）+ 工作模式同款输入条：
 *       收起 / 展开都走 HdsGlassSurface 沉浸光感组件（系统液态玻璃材质 + 圆角），
 *       与工作模式会话页（ConversationPage / ConversationComposer）完全同一套。
 *       「+」菜单与工作模式一致：相册图片 / 本地文件（图片走 images base64，文件走 receipts 上传）。
 */
import {
  BOT_BG_DEFAULT, BotPalette, botPalette,
  BotAnswerChoice, BotChat, BotChatImage, BotChatMessage, BotInteraction,
  BotPresentedFile, BotQuestionAnswer,
  BotSnapshot, BotStore, characterDef, emptyBotSnapshot, LiveMarkView, liveWorkState, markStateOf, MarkStateInputs,
  BotImageCache, GatewayClient, Logger, pickDocuments, pickImages, uploadAttachment, downloadAttachment,
  SpeechFailure, SpeechInput, buildSendImagePayload
} from 'nativecore';
import type { DownloadResult, PickedAttachment, SpeechLimits, UploadResult } from 'nativecore';
import { common } from '@kit.AbilityKit';
import { abilityAccessCtrl } from '@kit.AbilityKit';
import { webview } from '@kit.ArkWeb';
import { pasteboard } from '@kit.BasicServicesKit';
import { fileIo, fileUri } from '@kit.CoreFileKit';
import { ComposerFileCard } from '../components/ComposerFileCard';
import { filePreview } from '@kit.PreviewKit';
import { pdfViewManager, PdfView } from '@kit.PDFKit';
import { util } from '@kit.ArkTS';
import { HdsNavDestination, HdsTitleBarContentStyle, ScrollEffectType, HdsTabs, hdsMaterial } from '@kit.UIDesignKit';
import { KeyboardAvoidMode, uiMaterial, window as arkWindow } from '@kit.ArkUI';
import { MarkdownBodyView } from '../components/MarkdownBodyView';
import { fileKindIcon, fileKindOf as botFileKindOf } from '../common/FileKind';
import { BotMessageImage } from '../components/BotMessageImage';
import { BotGroupAvatar, BotBubblePalette } from '../components/BotGroupAvatar';
import { BotRoleSheet } from '../components/BotRoleSheet';
import { composerPopupMaterial, immersiveSheetSupported, sheetFallbackColor, sheetLookMaterial, sheetSystemMaterial } from '../common/SheetMaterial';
import { SpeechOutput } from '../services/SpeechOutput';
import { NavBackButton } from '../components/NavBackButton';
import { VoiceRipplePanel } from '../components/VoiceRipplePanel';
import { HdsGlassSurface } from '../components/HdsGlassSurface';
import { HoldingHand } from '../services/HoldingHand';
import { currentGlassMaterialLevel } from '../common/GlassMaterial';
import { isWideWidth, wideSideInset } from '../common/Responsive';

/** 标题栏内容风格：滚动模糊生效时保持正文色标题（系统默认会切成白字） */
const TITLE_BAR_CONTENT: HdsTitleBarContentStyle = {
  titleStyle: { mainTitleColor: $r('sys.color.font_primary') },
  menuStyle: { iconColor: $r('sys.color.icon_primary'), backgroundColor: $r('sys.color.comp_background_tertiary') }
};

// ==================== §8.4 关键尺寸 ====================

/** 消息头像 */
const MESSAGE_AVATAR: number = 28;
/** 头像与气泡间距 */
const MESSAGE_AVATAR_GAP: number = 8;
/** 气泡圆角 */
const BUBBLE_RADIUS: number = 20;
/** 气泡内边距（水平 / 垂直） */
const BUBBLE_PAD_H: number = 14;
const BUBBLE_PAD_V: number = 12;
/** 每条消息行底部间距 */
const MESSAGE_ROW_GAP: number = 18;
/** 助手行内容最大宽：手机 292 / 平板 720 */
const BUBBLE_MAX_COMPACT: number = 340;
const BUBBLE_MAX_WIDE: number = 720;
/** 原生标题栏高度（HdsNavDestination titleBar）：Bot 对话页身份是「透明大头像 + 名字沉浸光感椭圆」 */
const TITLE_BAR_HEIGHT: number = 100;
/**
 * 标题栏圆钮直径：与工作模式 ConversationPage.headerBtnSize(embedded) 取同一个 40
 * （HdsGlassSurface 的 HdsTabs 背板有最小尺寸，40 渲染出来约 45vp，与系统返回键同视觉大小）。
 */
const HEADER_BTN_SIZE: number = 40;
/** 输入条：左右留白 / 距屏幕底部 / 圆角 / 收起态胶囊高度 / 发送圆钮 */
const DOCK_SIDE: number = 14;
const DOCK_BOTTOM: number = 18;
const DOCK_RADIUS: number = 28;
const CAPSULE_RADIUS: number = 26;
/** 收起态胶囊高度：与工作模式会话页（52）一致——「+」/主圆钮（34/36）放进胶囊里 */
const CAPSULE_HEIGHT: number = 52;
const SEND_SIZE: number = 34;
/** 展开态发送圆钮（工作模式 primaryButton 36） */
const SEND_EXPANDED_SIZE: number = 34;
/** 收起态左右两个独立圆钮直径：与工作模式对话页圆钮（compactButtonSize = 46）完全一致 */
const CAPSULE_BUTTON_SIZE: number = 46;

const WEEK_LABELS: string[] = ['周日', '周一', '周二', '周三', '周四', '周五', '周六'];

/** 随消息发送的图片载荷（网关 images[]：mediaType + base64 + 文件名） */
interface BotImagePayload {
  mediaType: string;
  data: string;
  name: string;
}

@Component
export struct BotChatPage {
  /** 正文字号档位：与工作模式对话页共用「设置 → 字号大小」 */
  @StorageProp('contentFontSize') contentFontSize: string = '标准';
  /** 智感握姿（HoldingHand 服务写入 AppStorage）：1=左手 → 收起态胶囊镜像（主钮左、+ 右） */
  @StorageProp('holdingHand') holdingHand: number = 0;
  /** 智感握姿总开关（设置 → 对话，默认开启）：关闭后胶囊/置底按钮不再随握持手换边 */
  @StorageProp('holdingHandEnabled') holdingHandEnabled: boolean = true;
  @Consume('pageStack') pageStack: NavPathStack;
  @StorageLink('isDark') isDark: boolean = false;
  /** 着色矩阵缓存：同一颜色复用同一数组实例 */
  private tintCache: Map<string, number[]> = new Map<string, number[]>();

  /** 单色图标着色（颜色矩阵）：只换 RGB，保留透明度 */
  private iconTint(color: string): number[] {
    const cached: number[] | undefined = this.tintCache.get(color);
    if (cached !== undefined) {
      return cached;
    }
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
    }
    const matrix: number[] = [
      0, 0, 0, 0, red / 255,
      0, 0, 0, 0, green / 255,
      0, 0, 0, 0, blue / 255,
      0, 0, 0, alpha, 0
    ];
    this.tintCache.set(color, matrix);
    return matrix;
  }
  /** 设置 → Bot 背景配色：对话卡片底色跟着它走 */
  @StorageLink('botBgTheme') botBgTheme: string = BOT_BG_DEFAULT;
  @StorageLink('safeTopVp') safeTop: number = 0;
  @StorageLink('safeBottomVp') safeBottom: number = 0;
  @StorageLink('botState') @Watch('onStateChanged') state: BotSnapshot = emptyBotSnapshot();

  /** 角色弹窗（就地弹出，不离开对话页） */
  @State roleSheetOpen: boolean = false;
  @State roleBotId: string = '';

  @State draft: string = '';
  /** 引用回复：与工作模式同一张引用卡片（引文 + ×），发送时把「> 引文」拼进正文 */
  @State quotePreview: string = '';
  private quoteRawText: string = '';
  @State sending: boolean = false;
  /** 审批卡：提交中 / 失败原因 / 成功回执（本页局部状态） */
  @State approvalBusyId: string = '';
  @State approvalDoneText: string = '';
  @State approvalDoneOk: boolean = true;
  @State approvalError: string = '';
  @State approvalDetailOpen: boolean = false;
  private approvalLastError: string = '';
  private approvalSentOutcome: string = '';
  private approvalChatId: string = '';
  private approvalHideTimer: number = -1;
  /** 发送开始时间：发图卡住时靠它解锁，避免后续点击全被吞 */
  private sendStartedAt: number = 0;
  @State picked: string[] = [];
  @State pickedFor: string = '';
  @State customAnswer: string = '';
  @State moreOpen: boolean = false;
  /** 输入框展开态：锚在折叠胶囊上的玻璃弹窗（bindPopup + systemMaterial 沉浸光感） */
  @State inputSheetOpen: boolean = false;
  /** 展开弹窗卡实测高度：列表底部留白按它让出（消息不钻到卡后面） */
  @State private expandedCardH: number = 0;
  /** 键盘高度监听：键盘收起且无草稿/附件时折叠回胶囊（对齐工作模式） */
  private keyboardHeightCallback: ((height: number) => void) | null = null;
  private hostWindowRef: arkWindow.Window | null = null;
  private keyboardCollapseTimer: number = -1;
  /** 输入区实测高度：时间线底部留白（内容滚到玻璃后面，对齐工作模式） */
  @State dockHeight: number = 96;
  /** 是否跟随底部：用户往上翻时关掉（显示「回到底部」），点按钮 / 发送 / 滑到底再恢复 */
  @State autoStick: boolean = true;
  /** 程序化贴底（进入页面/新消息/点回到底部）期间不要触发「滚动收放」，否则首屏会被误判成用户上滑 */
  private programScrollUntil: number = 0;

  /** 对话页顶栏/输入区随滚动收放（对齐工作模式 ConversationPage） */
  @State chromeTopHidden: boolean = false;
  @State chromeDockHidden: boolean = false;
  private chromeScrollAccum: number = 0;
  private chromeScrollDir: number = 0;
  private chromeGestureSwitches: number = 0;
  private lastScrollYOffset: number = 0;
  private lastUserScrollAt: number = 0;
  /** 手指是否按在列表上：只有手指拖着滑离底部才算「用户主动离开」 */
  private listTouching: boolean = false;
  /** 页面宽度（宽屏限宽 / 气泡最大宽） */
  @State pageW: number = 0;
  /** 实时工作行计时：每秒刷新一次（读它让该行随定时器重绘） */
  @State liveClock: number = 0;
  /** 「+」附件的已选图片（发送时转 base64 随消息发出） */
  @State pickedAttachments: PickedAttachment[] = [];
  /** 「+」菜单展开态 */
  @State attachMenuOpen: boolean = false;
  /** 输入框上方的轻提示（附件失败等） */
  @State hint: string = '';
  /** 浮窗气泡：替代原来贴在输入框上方的那行红字/灰字 */
  @State private dockToast: string = '';
  @State private dockToastRed: boolean = false;
  private dockToastTimer: number = -1;
  /** 正文图片/附件图片缓存代次：拉取完成后 +1 触发 Markdown 与图片块重绘 */
  @State imageRevision: number = 0;
  /** 交付文件里的图片：path → 本地缓存路径（imageRevision 变化时重绘） */
  private fileImagePaths: Map<string, string> = new Map<string, string>();
  private fileImageBusy: string[] = [];
  private fileImageFailures: string[] = [];
  /** 最近一条消息带的会话 id：Bot 聊天里 chat.sessionId 可能为空，交付文件下载需要它 */
  private fileSessionHint: string = '';
  /** 语音输入开关（设置页「语音输入」）与当前是否处于语音模式 */
  @StorageLink('voiceInputEnabled') voiceInputEnabled: boolean = true;
  @State voiceMode: boolean = false;
  /** 正在朗读的 Bot 回复 id / 是否暂停（与工作模式共用 SpeechOutput 单例） */
  @StorageLink('speechActiveId') speechActiveId: string = '';
  @StorageLink('speechPaused') speechPaused: boolean = false;
  @State voiceRecording: boolean = false;
  @State voiceCancelArmed: boolean = false;
  @State voiceStatus: string = '';
  @State voicePhase: string = 'idle';
  /** 边说边转的实时文字（录音中持续刷新，松手后作为最终结果兜底） */
  @State voiceLiveText: string = '';
  private voiceLiveTimer: number = -1;
  private voiceLiveBusy: boolean = false;
  /** 在途的「边说边转」请求：最终转写前必须等它结束，否则网关会因为「request busy」拒掉最终结果 */
  private voiceLiveInFlight: Promise<void> | null = null;
  private dictation: SpeechInput = new SpeechInput();
  private speechLimits: SpeechLimits | null = null;
  private voiceHoldToken: number = 0;
  private voiceHoldTimer: number = -1;
  private voiceStartX: number = 0;
  private voiceStartY: number = 0;
  private voiceHolding: boolean = false;
  private voiceArmedLocal: boolean = false;
  private voiceHoldConsumed: boolean = false;
  /** 松手自动发送标志：仅按下时原草稿为空且仍处于语音态 */
  private voiceSubmitOnTranscript: boolean = false;
  private voiceOriginalDraft: string = '';
  /** 等待识别期间用户已改草稿：结果先挂起，确认后插入，不覆盖现有文字 */
  @State voicePendingText: string = '';
  /** 图片大图预览（与工作模式同一套：底部玻璃 sheet + 双指缩放） */
  @State previewOpen: boolean = false;
  /** 交付文件预览弹窗（底部原生玻璃 sheet） */
  @State filePreviewOpen: boolean = false;
  @State filePreviewName: string = '';
  @State filePreviewLocalPath: string = '';
  @State filePreviewText: string = '';
  @State filePreviewSize: string = '';
  @State filePreviewLoading: boolean = false;
  @State filePreviewError: string = '';
  @State filePreviewIsImage: boolean = false;
  /** PDF 直接在底部弹窗里用 PDFKit 的 PdfView 渲染（可以嵌进任意容器，不必跳系统预览） */
  @State filePreviewIsPdf: boolean = false;
  private pdfController: pdfViewManager.PdfController = new pdfViewManager.PdfController();
  /** HTML 网页：底部弹窗里用 Web 组件渲染（完整 CSS/JS），不再当纯文本展示 */
  @State filePreviewIsHtml: boolean = false;
  /** 远程网页（http/https）：同一套底部弹窗，只是地址来自网络 */
  @State filePreviewIsWeb: boolean = false;
  @State filePreviewHtmlUrl: string = '';
  private htmlWebController: webview.WebviewController = new webview.WebviewController();
  private filePreviewSource: BotPresentedFile | null = null;
  @State previewPath: string = '';
  @State previewZoom: number = 1;
  private previewZoomBase: number = 1;

  private scroller: Scroller = new Scroller();
  private lastTailKey: string = '';
  private liveTimer: number = -1;
  private hintTimer: number = -1;
  /** §8.7 气泡色板：按名册 id 排序稳定取色（仅在名册变化时重建，见 rebuildPalette） */
  private palette: BotBubblePalette = new BotBubblePalette([], '');
  /** 色板签名：名册 id 集合 + 主 Bot，用来跳过无意义的重复重建 */
  private paletteSignature: string = '';

  aboutToAppear(): void {
    // TEMP-DEBUG: 沉浸光感诊断 —— 设备支持与应用材质模式（定位输入半模态无光感问题，验证后删除）
    try {
      const info: uiMaterial.MaterialInfo = uiMaterial.getMaterialInfo();
      Logger.info('immersive-debug supported=' + immersiveSheetSupported()
        + ' state=' + info.state + ' type=' + info.type
        + ' runtimeLevel=' + uiMaterial.getGlobalMaterialLevel());
    } catch (error) {
      Logger.info('immersive-debug getMaterialInfo failed: ' + JSON.stringify(error));
    }
    this.rebuildImageIndex();
    // 智感握姿：订阅握持手/操作手变化（收起态胶囊据此镜像左右），离开页面时停止
    HoldingHand.start();
    // 键盘收起 = 折叠输入卡的时机之一（对齐工作模式：有草稿/附件保持展开）
    this.bindKeyboardHeightListener();
    BotStore.get().setForeground(true);
    this.rebuildPalette();
    this.liveClock = Date.now();
    this.ensureLiveTimer();
    this.scheduleScroll();
  }

  aboutToDisappear(): void {
    this.stopLiveTimer();
    this.unbindKeyboardHeightListener();
    HoldingHand.stop();
    SpeechOutput.get().stop().catch(() => {
    });
    // 页面被弹掉（按钮返回 / 系统手势返回）就等于「聊天已关闭」：清掉当前选择，
    // 否则首页会一直把这条聊天的回复当成「正在看」而不计未读（对齐 iOS 聊天页 dismissed 时 select(nil)）
    BotStore.get().clearChatSelection();
  }

  /**
   * 监听系统键盘高度（与工作模式 ConversationPage 同一套模式）：
   * 键盘收起时若没有草稿/附件就折叠回胶囊 —— 有内容保持展开（塌回去再点开很折腾）。
   * 只有「之前在显示、现在变 0」才算收起：键盘弹出的过渡里会先上报一次 0。
   */
  private bindKeyboardHeightListener(): void {
    if (this.keyboardHeightCallback !== null) {
      return;
    }
    const ctx = this.getUIContext().getHostContext();
    if (ctx === undefined) {
      return;
    }
    let lastHeight: number = 0;
    const cb = (height: number): void => {
      const wasShown: boolean = lastHeight > 0;
      lastHeight = height;
      if (height > 0) {
        if (this.keyboardCollapseTimer >= 0) {
          clearTimeout(this.keyboardCollapseTimer);
          this.keyboardCollapseTimer = -1;
        }
        return;
      }
      if (!wasShown) {
        return;
      }
      if (this.keyboardCollapseTimer >= 0) {
        return;
      }
      // 再等 60ms 确认没有被新的弹出抢先
      this.keyboardCollapseTimer = setTimeout(() => {
        this.keyboardCollapseTimer = -1;
        if (lastHeight > 0) {
          return;
        }
        if (this.draft.trim().length === 0 && this.pickedAttachments.length === 0 && this.quotePreview.length === 0) {
          this.inputSheetOpen = false;
        }
      }, 60);
    };
    this.keyboardHeightCallback = cb;
    arkWindow.getLastWindow(ctx).then((win: arkWindow.Window) => {
      this.hostWindowRef = win;
      win.on('keyboardHeightChange', cb);
    }).catch(() => {
    });
  }

  private unbindKeyboardHeightListener(): void {
    const cb = this.keyboardHeightCallback;
    const win = this.hostWindowRef;
    this.keyboardHeightCallback = null;
    this.hostWindowRef = null;
    if (win !== null && cb !== null) {
      try {
        win.off('keyboardHeightChange', cb);
      } catch (err) {
      }
    }
  }

  /** 上一次弹过的错误文本：状态没变就不重复弹气泡 */
  private lastErrorToast: string = '';

  onStateChanged(): void {
    // 审批提交结果/错误（与 botState 变化同步）：成功提交后主机刷新会移除审批卡，据此显示回执
    this.checkApprovalResult();
    // 主机错误（如 file-not-found）改成浮窗气泡，不再贴在输入框上方当红字
    const err: string = this.state.error ?? '';
    if (err.length > 0 && err !== this.lastErrorToast) {
      this.lastErrorToast = err;
      // 审批失败码转成人话（与卡片内提示一致），避免直接弹 not-pending / request-timeout
      const toastText: string = err === this.approvalLastError ? this.approvalErrorText(err) : err;
      this.showDockToast(toastText, true);
    } else if (err.length === 0) {
      this.lastErrorToast = '';
    }
    // 消息变化时重建「附件 id → 会话 id」索引，正文里的 /__bot_image__/ 才能解析
    this.rebuildImageIndex();
    // 记下最近一条消息的会话 id：Bot 聊天的 chat.sessionId 常为空，
    // 而交付文件的 file-resolve / file-download 必须带会话 id
    for (let i = this.state.messages.length - 1; i >= 0; i--) {
      const sid: string = this.state.messages[i].sessionId;
      if (sid.length > 0) {
        this.fileSessionHint = sid;
        break;
      }
    }
    const chatId: string = this.state.selectedChatId ?? '';
    for (const interaction of this.state.interactions) {
      if (interaction.chatId === chatId && interaction.kind === 'question' && interaction.id !== this.pickedFor) {
        this.pickedFor = interaction.id;
        this.picked = [];
        this.customAnswer = '';
      }
    }
    this.rebuildPalette();
    this.ensureLiveTimer();
    this.scheduleScroll();
  }

  /**
   * 气泡色板只在「名册 id 集合 / 主 Bot」变化时重建。
   * 之前每次 publish（流式增量、每秒计时器刷新都会触发）都 new 一个色板并重排全部 id，
   * 长会话流式时是纯粹的白白开销。
   */
  private rebuildPalette(): void {
    const mainId: string = this.state.mainBotId ?? '';
    let signature: string = mainId;
    for (const chat of this.state.chats) {
      if (chat.room) {
        continue;
      }
      signature += '|' + chat.id;
    }
    if (signature === this.paletteSignature) {
      return;
    }
    this.paletteSignature = signature;
    this.palette = new BotBubblePalette(this.state.chats, mainId);
  }

  private stopLiveTimer(): void {
    if (this.liveTimer >= 0) {
      clearInterval(this.liveTimer);
      this.liveTimer = -1;
    }
  }

  /** 有实时工作才开秒表，避免空转重绘 */
  private ensureLiveTimer(): void {
    const exists: boolean = this.liveStartedAtMs() > 0;
    if (exists && this.liveTimer < 0) {
      this.liveClock = Date.now();
      this.liveTimer = setInterval(() => {
        this.liveClock = Date.now();
      }, 1000);
    } else if (!exists) {
      this.stopLiveTimer();
    }
  }

  /** 末条消息 / 交互变化才滚底（流式增量也跟随） */
  /**
   * 「回到底部」按钮的右边距：与右下角蓝色主按钮中心对齐（按钮自身 40）。
   * 蓝钮 44 贴 dock 右边（DOCK_SIDE）→ 中心距右 36 → 右边距 16。
   */
  private scrollBottomRightInset(): number {
    return DOCK_SIDE + 2 + this.wideInset();
  }

  /** 智感握姿是否取镜像（开关开 + 左手握持）：胶囊换边、置底按钮随主圆钮挪到左侧 */
  private gripMirror(): boolean {
    return this.holdingHandEnabled && this.holdingHand === HoldingHand.LEFT;
  }

  private scheduleScroll(): void {
    // 用户正在往上看（已滑离底部）：不跟着新内容滚，等点「回到底部」再恢复
    if (!this.autoStick) {
      return;
    }
    const messages: BotChatMessage[] = this.state.messages;
    let tail: string = messages.length === 0 ? '' : messages[messages.length - 1].id
      + ':' + messages[messages.length - 1].text.length.toString();
    tail = tail + '#' + this.interactionKey();
    if (tail === this.lastTailKey) {
      return;
    }
    this.lastTailKey = tail;
    setTimeout(() => {
      try {
        this.programScrollUntil = Date.now() + 400;
        this.scroller.scrollEdge(Edge.Bottom);
      } catch (error) {
      }
    }, 30);
  }

  private interactionKey(): string {
    const chatId: string = this.state.selectedChatId ?? '';
    let key: string = '';
    for (const interaction of this.state.interactions) {
      if (interaction.chatId === chatId) {
        key = key + interaction.id + ',';
      }
    }
    return key;
  }

  private chat(): BotChat | null {
    const id: string = this.state.selectedChatId ?? '';
    for (const chat of this.state.chats) {
      if (chat.id === id) {
        return chat;
      }
    }
    return null;
  }

  private pendingQuestion(): BotInteraction | null {
    const chatId: string = this.state.selectedChatId ?? '';
    for (const interaction of this.state.interactions) {
      if (interaction.chatId === chatId && interaction.kind === 'question') {
        return interaction;
      }
    }
    return null;
  }

  private pendingApproval(): BotInteraction | null {
    const chatId: string = this.state.selectedChatId ?? '';
    for (const interaction of this.state.interactions) {
      if (interaction.chatId === chatId && interaction.kind === 'approval') {
        return interaction;
      }
    }
    return null;
  }

  // ==================== 主题（§8.1 Bot token） ====================

  private ink(): string {
    return this.isDark ? '#F2EEF6' : '#252332';
  }

  private subColor(): string {
    return this.isDark ? '#D8D2E1' : '#5C536C';
  }

  private pageBg(): string {
    // 与工作模式对话页（ConversationPage.pageBg）一致：深色纯黑 #000000、浅色 #F2F2F4
    return this.isDark ? '#000000' : '#F2F2F4';
  }

  /** Bot 背景配色（设置 → Bot 背景配色），深/浅各一套 */
  private themePalette(): BotPalette {
    return botPalette(this.botBgTheme);
  }

  /** 卡片底（提问 / 审批 / 已答卡片）：跟随 Bot 背景配色（半透明主题色，深浅各一档） */
  private cardColor(): string {
    const palette: BotPalette = this.themePalette();
    return this.isDark ? palette.veilDark + '0.82)' : palette.veil + '0.92)';
  }

  private lineColor(): string {
    return this.isDark ? '#484354' : '#DAD6E3';
  }

  /** 用户气泡：浅 #E8EFFC / 深 #2A3D57 */
  private userBubble(): string {
    return this.isDark ? '#2A3D57' : '#E8EFFC';
  }

  private botBlue(): string {
    return this.isDark ? '#A1BFF6' : '#2E6BE6';
  }

  /** 顶栏图标色：与工作模式 navIconColor 同一套（深色近白 / 浅色近墨） */
  private navIconColor(): string {
    return this.isDark ? 'rgba(241,244,250,0.92)' : 'rgba(16,19,24,0.88)';
  }

  private topInset(): number {
    return this.safeTop > 0 ? this.safeTop : 38.9;
  }


  private wideInset(): number {
    return wideSideInset(this.pageW);
  }

  /** 助手行内容最大宽（§8.4：手机 292 / 平板 720） */
  private bubbleMaxWidth(): number {
    return isWideWidth(this.pageW) ? BUBBLE_MAX_WIDE : BUBBLE_MAX_COMPACT;
  }

  /** 输入胶囊的内容宽度 */
  private dockContentWidth(): number {
    const width: number = this.pageW - 2 * (DOCK_SIDE + this.wideInset());
    return width > 0 ? width : this.bubbleMaxWidth();
  }

  /** 回复卡片/文档卡宽度：比输入胶囊略短一点（用户要求不与输入框等长） */
  private replyCardWidth(): number {
    const width: number = this.dockContentWidth() - 32;
    return width > 0 ? width : this.bubbleMaxWidth();
  }

  // ==================== 消息判定 ====================

  /** 会话正文字号（vp）：与工作模式 ConversationRowView.contentSize 完全一致 */
  private contentSize(): number {
    const mode: string = this.contentFontSize;
    if (mode === '小') {
      return 13;
    }
    if (mode === '大') {
      return 16;
    }
    if (mode === '特大') {
      return 17;
    }
    return 14;
  }

  private isMine(message: BotChatMessage): boolean {
    return message.kind === 'user';
  }

  private isStreaming(message: BotChatMessage): boolean {
    return message.streaming === true || message.kind === 'stream';
  }

  /** §4.3(7) 活动行：成员动态（已创建 / 已发消息给） */
  private isActivity(message: BotChatMessage): boolean {
    const activity: string | undefined = message.activity;
    return activity !== undefined && activity.length > 0;
  }

  /** 群聊里非自己且带名字时显示发言者 */
  private showSpeaker(message: BotChatMessage): boolean {
    const chat: BotChat | null = this.chat();
    return chat !== null && chat.room && !this.isMine(message) && !this.isActivity(message)
      && message.name.length > 0;
  }

  /** 头像：群聊按 message.botId 取名册成员，未知/私聊回落当前聊天 */
  private faceChat(message: BotChatMessage): BotChat | null {
    const id: string | undefined = message.botId;
    if (id !== undefined && id.length > 0) {
      for (const chat of this.state.chats) {
        if (chat.id === id) {
          return chat;
        }
      }
    }
    // 主机回包经常不带 botId：群聊里回落「按发言者名字在名册里找」，
    // 私聊才回落到当前聊天本身。不这么做时群聊所有发言者都拿群聊自己的头像/颜色。
    const chat: BotChat | null = this.chat();
    if (chat !== null && chat.room && message.name.length > 0) {
      for (const candidate of this.state.chats) {
        if (!candidate.room && candidate.name === message.name) {
          return candidate;
        }
      }
    }
    return chat;
  }

  /**
   * 助手气泡底色：按发言者在 §8.7 色板里取色。
   * 主机回包经常不带 botId —— 之前直接把 undefined 丢给调色板，全部落到「兜底色」，
   * 所以每个 Bot 的气泡看起来都是一个颜色。这里补齐：
   *   · 私聊 → 用当前聊天自己的 id（一个私聊就是一个 Bot，颜色随 Bot 变）；
   *   · 群聊 → 按发言者名字在名册里匹配（匹配不到才用兜底色，不猜）。
   */
  private bubbleColor(message: BotChatMessage): string {
    const own: string = message.botId ?? '';
    if (own.length > 0) {
      return this.palette.rgb(own, this.isDark, true);
    }
    const chat: BotChat | null = this.chat();
    if (chat !== null && !chat.room) {
      return this.palette.rgb(chat.id, this.isDark, true);
    }
    if (message.name.length > 0) {
      for (const candidate of this.state.chats) {
        if (!candidate.room && candidate.name === message.name) {
          return this.palette.rgb(candidate.id, this.isDark, true);
        }
      }
    }
    return this.palette.rgb('', this.isDark, true);
  }

  private hasImage(chat: BotChat): boolean {
    const image: string | undefined = chat.image;
    return image !== undefined && image.length > 0;
  }

  private imageOf(chat: BotChat): string {
    const image: string | undefined = chat.image;
    return image === undefined ? '' : image;
  }

  private firstChar(chat: BotChat): string {
    return chat.name.length > 0 ? chat.name.substring(0, 1) : 'B';
  }

  private isMainBot(chat: BotChat): boolean {
    return chat.id === (this.state.mainBotId ?? '');
  }

  /** 动态头像可用：非群聊 + 主机下发了引擎认识的外形（+ 平面图或正在运行） */
  private hasLiveMark(chat: BotChat): boolean {
    if (chat.room) {
      return false;
    }
    const shape: string = chat.shape ?? '';
    if (shape.length === 0 || characterDef(shape) === null) {
      return false;
    }
    const work = this.state.liveWork[chat.id];
    return this.hasImage(chat) || chat.running || work !== undefined;
  }

  /** Bot 的工作映射为标记状态（mark-states botState）：运行中显示在干什么 */
  private markStateFor(chat: BotChat): string {
    const work = this.state.liveWork[chat.id];
    const inputs: MarkStateInputs = {
      running: chat.running || work !== undefined,
      activity: work !== undefined ? liveWorkState(work.kind) : '',
      alert: false,
      failed: false,
      background: false,
      replied: false
    };
    return markStateOf(inputs);
  }

  // ==================== 时间 / 发送状态（§4.3 通用） ====================

  private two(value: number): string {
    return value < 10 ? '0' + value.toString() : value.toString();
  }

  private timeLabel(message: BotChatMessage): string {
    const ms: number | undefined = message.timeMs;
    if (ms === undefined || ms <= 0) {
      return '';
    }
    if (message.kind !== 'user' && message.kind !== 'bot' && message.kind !== 'post') {
      return '';
    }
    const date: Date = new Date(ms);
    const now: Date = new Date();
    const clock: string = this.two(date.getHours()) + ':' + this.two(date.getMinutes());
    const week: string = WEEK_LABELS[date.getDay()];
    const sameDay: boolean = date.getFullYear() === now.getFullYear()
      && date.getMonth() === now.getMonth() && date.getDate() === now.getDate();
    if (sameDay) {
      return week + ' ' + clock;
    }
    return (date.getMonth() + 1).toString() + '月' + date.getDate().toString() + '日 ' + week + ' ' + clock;
  }

  private deliveryLabel(message: BotChatMessage): string {
    if (!this.isMine(message)) {
      return '';
    }
    const delivery: string = message.delivery ?? '';
    if (delivery === 'sending') {
      return '发送中';
    }
    if (delivery === 'sent') {
      return '已发送';
    }
    if (delivery === 'unknown') {
      return '发送状态待确认，请同步聊天后核对';
    }
    return '';
  }

  // ==================== 实时工作行（§4.3(10)） ====================

  private liveKind(): string {
    const chatId: string = this.state.selectedChatId ?? '';
    const work = this.state.liveWork[chatId];
    return work === undefined ? '' : work.kind;
  }

  private liveStartedAtMs(): number {
    const chatId: string = this.state.selectedChatId ?? '';
    const work = this.state.liveWork[chatId];
    if (work === undefined || work.startedAtMs === undefined) {
      return 0;
    }
    return work.startedAtMs;
  }

  private liveSeconds(): number {
    const started: number = this.liveStartedAtMs();
    if (started <= 0) {
      return 0;
    }
    const elapsed: number = Math.floor((this.liveClock - started) / 1000);
    return elapsed > 0 ? elapsed : 0;
  }

  private liveText(): string {
    const kind: string = this.liveKind();
    if (kind === 'web-search') {
      return '上网搜索…';
    }
    if (kind === 'web-read') {
      return '正在浏览网页…';
    }
    if (kind === 'image') {
      return '正在生成图片…';
    }
    if (kind === 'switching-folder') {
      return '正在切换工作文件夹…';
    }
    if (kind === 'thinking') {
      return '正在思考…';
    }
    return '正在处理…';
  }

  /** 显示条件：有实时工作；同一聊天有提问/审批卡时不显示；thinking 且末条在流式时不显示 */
  private showLiveWork(): boolean {
    if (this.liveKind().length === 0) {
      return false;
    }
    if (this.pendingQuestion() !== null || this.pendingApproval() !== null) {
      return false;
    }
    const messages: BotChatMessage[] = this.state.messages;
    if (this.liveKind() === 'thinking' && messages.length > 0) {
      return !this.isStreaming(messages[messages.length - 1]);
    }
    return true;
  }

  // ==================== 输入 / 交互动作 ====================

  private placeholderText(): string {
    const chat: BotChat | null = this.chat();
    if (chat === null) {
      return '描述你想要构建的内容';
    }
    return chat.room ? '发消息到群聊…' : '发消息给 ' + chat.name + '…';
  }

  private canSend(): boolean {
    return (this.draft.trim().length > 0 || this.pickedAttachments.length > 0 || this.quoteRawText.length > 0) && !this.sending;
  }

  /** 发送：图片走 images(base64)，其余文件走 receipts 上传（与工作模式同一条链路） */
  private onSend(): void {
    // 引用先拼进正文（与工作模式 token 一致：「> 引文」+ 空行 + 草稿）
    const quoted: string = this.quoteRawText.length > 0 ? ('> ' + this.quoteRawText + String.fromCharCode(10, 10)) : '';
    const text: string = (quoted + this.draft).trim();
    const selected: PickedAttachment[] = this.pickedAttachments.slice();
    // 先把上一次可能卡死的发送解锁（必须在下面的 sending 判断之前，
    // 否则上一张图卡住后 sending 永远是 true，之后每次点发送都静默 return —— 就是「点了没反应」）
    if (this.sending && this.sendStartedAt > 0 && Date.now() - this.sendStartedAt > 60000) {
      Logger.warn('[BOTSEND] stuck sending reset after '
        + Math.round((Date.now() - this.sendStartedAt) / 1000).toString() + 's');
      this.sending = false;
      this.sendStartedAt = 0;
    }
    if (text.length === 0 && selected.length === 0) {
      return;
    }
    if (this.sending) {
      Logger.info('[BOTSEND] bail sending=1');
      return;
    }
    // 发消息 = 回到底部看新回复
    this.autoStick = true;
    this.sending = true;
    this.sendStartedAt = Date.now();
    Logger.info('[BOTSEND] start images=' + selected.filter((one: PickedAttachment) => this.isImageAttachment(one.name)).length.toString()
      + ' all=' + selected.length.toString());
    // 兜底超时：任何一段（转码/上传/等主机回执）卡住都不能让 sending 一直占着
    const sendTimeout: Promise<boolean> = new Promise<boolean>((resolve: (ok: boolean) => void) => {
      setTimeout(() => {
        Logger.warn('[BOTSEND] timeout 90s');
        resolve(false);
      }, 90000);
    });
    Promise.race([this.sendWithAttachments(text, selected), sendTimeout]).then((ok: boolean) => {
      this.sending = false;
      this.sendStartedAt = 0;
      if (ok) {
        this.draft = '';
        this.pickedAttachments = [];
        this.quotePreview = '';
        this.quoteRawText = '';
        this.inputSheetOpen = false;
        this.hint = '';
      } else {
        // 发送被拒/超时也要可见，不能静默变成"点了没反应"
        this.showDockToast('发送失败：请检查连接后重试', true);
      }
    }).catch((error: Error) => {
      Logger.warn('[BOTSEND] failed: ' + error.message);
      this.sending = false;
      this.sendStartedAt = 0;
      this.showDockToast('发送失败：' + error.message, true);
    });
  }

  /** 轮询等待 Bot 会话空闲（最多 timeoutMs）；返回是否等到 */
  private waitBotIdle(timeoutMs: number): Promise<boolean> {
    return new Promise<boolean>((resolve: (idle: boolean) => void) => {
      const started: number = Date.now();
      const tick = (): void => {
        const chat: BotChat | null = this.chat();
        if (chat === null || !chat.running) {
          resolve(true);
          return;
        }
        if (Date.now() - started > timeoutMs) {
          resolve(false);
          return;
        }
        setTimeout(tick, 500);
      };
      tick();
    });
  }

  private async sendWithAttachments(text: string, selected: PickedAttachment[]): Promise<boolean> {
    const images: Object[] = [];
    const files: PickedAttachment[] = [];
    for (const attachment of selected) {
      if (this.isImageAttachment(attachment.name)) {
        // 与工作模式同一条管线：HEIC/BMP/超大图先转 JPEG，避免网关按 mediaType 拒绝
        this.showHint('正在处理图片 ' + attachment.name);
        const payload: Object | undefined = await this.imagePayloadWithTimeout(attachment);
        if (payload !== undefined) {
          images.push(payload);
          continue;
        }
        throw new Error('图片处理失败：' + attachment.name);
      }
      files.push(attachment);
    }
    // Bot 运行中发图会被排进队列，队列项不保留图片 → 等这一轮结束再发
    if (images.length > 0) {
      const chatNow: BotChat | null = this.chat();
      if (chatNow !== null && chatNow.running) {
        this.showHint('等待本轮结束再发送图片…');
        Logger.info('[BOTSEND] waiting bot idle before image send');
        const idle: boolean = await this.waitBotIdle(120000);
        if (!idle) {
          throw new Error('Bot 仍在运行，为避免图片丢失已取消发送，请稍后重试');
        }
      }
    }
    const receipts: string[] = [];
    if (files.length > 0) {
      // 文件必须先传到主机换 receiptId（bot 协议 send-attachments 的 receipts[]）
      const chat: BotChat | null = this.chat();
      const sessionId: string = chat === null ? '' : (chat.sessionId ?? '');
      if (sessionId.length === 0) {
        throw new Error('当前聊天没有官方会话，暂不能发送文件');
      }
      const client: GatewayClient = GatewayClient.get();
      if (!client.isConnected()) {
        throw new Error('未连接主机，暂不能发送文件');
      }
      for (const attachment of files) {
        this.showHint('正在上传 ' + attachment.name);
        const result: UploadResult = await uploadAttachment(client, sessionId, attachment);
        receipts.push(result.receiptId);
      }
    }
    return BotStore.get().sendMessage(text, images, receipts);
  }



  // ==================== 长按语音输入（与工作模式对话页同一套 SpeechInput 链路） ====================

  private clearVoiceTimer(): void {
    if (this.voiceHoldTimer >= 0) {
      clearTimeout(this.voiceHoldTimer);
      this.voiceHoldTimer = -1;
    }
  }

  /** 折叠态占位区/展开态「按住说话」统一的触摸处理：按住 350ms 起录、上滑 64 取消、松手转文字 */
  private onVoiceTouch(event: TouchEvent): void {
    if (!this.voiceInputEnabled) {
      return;
    }
    let touch: TouchObject | undefined = undefined;
    if (event.touches.length > 0) {
      touch = event.touches[0];
    } else if (event.changedTouches.length > 0) {
      touch = event.changedTouches[0];
    }
    if (touch === undefined) {
      return;
    }
    if (event.type === TouchType.Down) {
      this.voiceStartX = touch.x;
      this.voiceStartY = touch.y;
      this.voiceHolding = false;
      this.voiceArmedLocal = false;
      this.clearVoiceTimer();
      this.voiceHoldTimer = setTimeout(() => {
        this.voiceHoldTimer = -1;
        this.voiceHolding = true;
        this.voiceHoldConsumed = true;
        this.onVoiceHoldStart();
      }, 350);
      return;
    }
    if (event.type === TouchType.Move) {
      const dy: number = touch.y - this.voiceStartY;
      const dx: number = touch.x - this.voiceStartX;
      if (!this.voiceHolding) {
        if (Math.abs(dy) > 12 || Math.abs(dx) > 12) {
          this.clearVoiceTimer();
        }
        return;
      }
      const cancel: boolean = dy < -64;
      if (cancel !== this.voiceArmedLocal) {
        this.voiceArmedLocal = cancel;
        this.onVoiceHoldMove(cancel);
      }
      return;
    }
    if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
      this.clearVoiceTimer();
      if (this.voiceHolding) {
        this.voiceHolding = false;
        const cancel: boolean = this.voiceArmedLocal || (event.type === TouchType.Cancel)
          || (touch.y - this.voiceStartY < -64);
        this.onVoiceHoldEnd(cancel);
        return;
      }
      // 轻点：文字态展开输入（与工作模式一致）
      if (!this.voiceMode) {
        this.focusComposer();
      }
    }
  }

  private setVoicePhase(phase: string): void {
    this.voicePhase = phase;
    // 「转写中」也要让浮层留着（显示「正在识别…」），所以 recording 只覆盖前三个阶段
    this.voiceRecording = phase === 'authorizing' || phase === 'starting' || phase === 'recording';
    if (this.voiceCancelArmed) {
      this.voiceStatus = '松手取消';
    } else if (phase === 'authorizing') {
      this.voiceStatus = '正在获取麦克风权限';
    } else if (phase === 'starting') {
      this.voiceStatus = '正在开启麦克风';
    } else if (phase === 'recording') {
      this.voiceStatus = '松手转文字 · 上滑取消';
    } else if (phase === 'transcribing') {
      this.voiceStatus = '正在转文字…';
    } else {
      this.voiceStatus = '';
    }
  }

  private resetVoice(): void {
    this.stopLiveTranscribe();
    this.speechLimits = null;
    this.voiceCancelArmed = false;
    this.setVoicePhase('idle');
    // 录音/识别结束后：识别结果已写入草稿，打开输入半模态让用户立刻看到、可以直接发
    if (this.draft.trim().length > 0) {
      this.voiceMode = false;
      this.inputSheetOpen = true;
    }
  }

  /** 只在按住时申请一次麦克风权限（已授权时系统直接返回，不反复弹窗） */
  private async requestMicPermission(): Promise<boolean> {
    try {
      const context = getContext(this) as common.UIAbilityContext;
      const manager = abilityAccessCtrl.createAtManager();
      const result = await manager.requestPermissionsFromUser(context, ['ohos.permission.MICROPHONE']);
      if (result.authResults.length === 0) {
        return false;
      }
      return result.authResults[0] === 0;
    } catch (err) {
      return false;
    }
  }

  private async onVoiceHoldStart(): Promise<void> {
    if (this.voicePhase !== 'idle') {
      return;
    }
    const token: number = ++this.voiceHoldToken;
    this.voiceCancelArmed = false;
    this.speechLimits = null;
    this.setVoicePhase('authorizing');
    try {
      const limits: SpeechLimits = await this.dictation.catalog();
      if (token !== this.voiceHoldToken) {
        this.resetVoice();
        return;
      }
      this.speechLimits = limits;
      Logger.info('BOT_VOICE catalog provider=' + limits.providerId + ' lang=' + limits.language
        + ' maxBytes=' + limits.maxBytes.toString());
      const granted: boolean = await this.requestMicPermission();
      Logger.info('BOT_VOICE mic granted=' + (granted ? '1' : '0'));
      if (token !== this.voiceHoldToken) {
        if (granted) {
          this.showHint('麦克风已授权，按住输入框再说一次');
        }
        this.resetVoice();
        return;
      }
      if (!granted) {
        throw new SpeechFailure('voice/permission', SpeechFailure.messageFor('voice/permission'));
      }
      this.voiceOriginalDraft = this.draft;
      this.voiceSubmitOnTranscript = false;
      this.voicePendingText = '';
      this.setVoicePhase('starting');
      await this.dictation.start(limits, (message: string) => {
        Logger.warn('BOT_VOICE capture error: ' + message);
        this.resetVoice();
      });
      if (token !== this.voiceHoldToken) {
        this.dictation.cancel();
        this.resetVoice();
        return;
      }
      this.setVoicePhase('recording');
      this.startLiveTranscribe();
      Logger.info('BOT_VOICE recording started');
    } catch (err) {
      Logger.warn('BOT_VOICE start failed: ' + (err instanceof Error ? err.message : String(err)));
      this.failVoice(err);
    }
  }

  private onVoiceHoldMove(cancel: boolean): void {
    if (this.voiceCancelArmed === cancel) {
      return;
    }
    this.voiceCancelArmed = cancel;
    if (!this.voiceRecording) {
      return;
    }
    this.voiceStatus = cancel ? '松手取消' : '松手转文字 · 上滑取消';
  }

  private onVoiceHoldEnd(cancel: boolean): void {
    this.voiceHoldToken++;
    this.voiceCancelArmed = false;
    if (cancel) {
      this.dictation.cancel();
      this.resetVoice();
      return;
    }
    const limits: SpeechLimits | null = this.speechLimits;
    if (this.voicePhase !== 'recording' || limits === null) {
      if (this.dictation.isActive()) {
        this.dictation.cancel();
      }
      this.resetVoice();
      // 松手太快（还没进入 recording）时也要给用户明确反馈，而不是静默什么都不发生
      if (!this.voiceHoldConsumed) {
        this.showHint('说话时间太短，按住再说话');
      }
      this.voiceHoldConsumed = false;
      return;
    }
    this.voiceSubmitOnTranscript = this.voiceMode && this.voiceOriginalDraft.trim().length === 0;
    this.stopLiveTranscribe();
    this.setVoicePhase('transcribing');
    Logger.info('BOT_VOICE hold end, transcribing');
    // 先等在途的中间转写结束，再发最终转写，避免 request busy 把最终结果吞掉
    this.waitLiveIdle().then(() => {
      return this.dictation.stopAndTranscribe(limits);
    }).then((text: string) => {
      Logger.info('BOT_VOICE transcript len=' + text.length.toString() + ' text=' + text.substring(0, 60));
      // 最终结果为空时用「边说边转」的最后一次中间结果兜底，避免松手太快时丢字
      const finalText: string = text.trim().length > 0 ? text : this.voiceLiveText;
      this.voiceLiveText = '';
      this.handleBotVoiceTranscript(finalText);
    }).catch((err: Object) => {
      Logger.warn('BOT_VOICE transcribe failed: ' + (err instanceof Error ? err.message : String(err)));
      // 最终转写失败时，只要边说边转已经拿到文字，就直接用它，不要丢掉用户说的话
      if (this.voiceLiveText.trim().length > 0) {
        const fallback: string = this.voiceLiveText;
        this.voiceLiveText = '';
        this.handleBotVoiceTranscript(fallback);
        return;
      }
      this.failVoice(err);
    });
  }

  private failVoice(err: Object): void {
    this.resetVoice();
    // 失败后退出语音态，回到键盘输入，避免用户「说完了但界面没反应」
    this.voiceMode = false;
    const failure: SpeechFailure | null = err instanceof SpeechFailure ? err : null;
    const message: string = failure !== null
      ? failure.message
      : (err instanceof Error ? err.message : SpeechFailure.messageFor(''));
    this.showHint(message);
    // 同时弹一次 toast：输入框上方的提示容易被忽略，语音失败必须让用户看到
    try {
      this.getUIContext().getPromptAction().showToast({ message: message, duration: 3000 });
    } catch (ignored) {
    }
  }

  /** 识别最终结果：空白原草稿且仍在语音态 → 直接发送；草稿被改过 → 挂起待确认；否则追加。 */
  private handleBotVoiceTranscript(text: string): void {
    const trimmed: string = text.trim();
    const original: string = this.voiceOriginalDraft;
    const changed: boolean = this.draft !== original;
    const shouldSend: boolean = this.voiceSubmitOnTranscript && this.voiceMode;
    this.resetVoice();
    this.voiceSubmitOnTranscript = false;
    if (trimmed.length === 0) {
      return;
    }
    if (changed) {
      this.voicePendingText = trimmed;
      this.voiceMode = false;
      this.inputSheetOpen = true;
      return;
    }
    if (shouldSend) {
      this.voicePendingText = '';
      this.draft = trimmed;
      this.voiceMode = false;
      this.onSend();
      return;
    }
    this.voicePendingText = '';
    const base: string = original.trim();
    this.draft = base.length === 0 ? trimmed : (original + String.fromCharCode(10) + trimmed);
    this.voiceMode = false;
    this.inputSheetOpen = true;
  }

  private insertBotVoicePending(): void {
    const pending: string = this.voicePendingText.trim();
    if (pending.length === 0) {
      return;
    }
    const base: string = this.draft.trim();
    this.draft = base.length === 0 ? pending : (this.draft + String.fromCharCode(10) + pending);
    this.voicePendingText = '';
    this.voiceMode = false;
  }

  private dismissBotVoicePending(): void {
    this.voicePendingText = '';
  }

  /** 识别期间草稿已改动时的待确认条：插入 / 丢弃 */
  @Builder
  voicePendingRow() {
    if (this.voicePendingText.length > 0) {
      Row({ space: 8 }) {
        Text(this.voicePendingText)
          .fontSize(12)
          .fontColor(this.subColor())
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
        Text('插入')
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor('#4C8CF5')
          .padding({ left: 8, right: 8, top: 4, bottom: 4 })
          .onClick(() => {
            this.insertBotVoicePending();
          })
        Text('丢弃')
          .fontSize(12)
          .fontColor(this.subColor())
          .padding({ left: 4, right: 8, top: 4, bottom: 4 })
          .onClick(() => {
            this.dismissBotVoicePending();
          })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
    }
  }

  private insertVoiceText(text: string): void {
    const trimmed: string = text.trim();
    if (trimmed.length === 0) {
      return;
    }
    // 识别结果直接写进草稿并退出语音态（输入框重新显示，用户能立刻看到文字）
    this.draft = this.draft + trimmed;
    this.voiceMode = false;
    this.inputSheetOpen = true;
  }

  private toggleVoiceMode(): void {
    this.voiceMode = !this.voiceMode;
    if (this.voiceMode) {
      try {
        this.getUIContext().getFocusController().clearFocus();
      } catch (ignored) {
      }
    } else {
      this.focusComposer();
    }
  }

  // ==================== 图片预览 / 文件卡（对齐工作模式 + iOS FileReferenceCard） ====================

  /** 可复制（有正文；用户与助手气泡都有，对齐工作模式 user/assistant 行都有复制） */
  private canCopyMessage(message: BotChatMessage): boolean {
    return message.text.trim().length > 0;
  }

  /** 只有助手回复才给「引用」（对齐工作模式：引用只出现在助手回复页脚） */
  private canQuoteMessage(message: BotChatMessage): boolean {
    return !this.isMine(message) && message.text.trim().length > 0;
  }

  private copyMessageText(message: BotChatMessage): void {
    const text: string = message.text;
    if (text.trim().length === 0) {
      return;
    }
    try {
      const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
      pasteboard.getSystemPasteboard().setData(data).then(() => {
        this.getUIContext().getPromptAction().showToast({ message: '已复制' });
      }).catch(() => {
        this.showHint('复制失败');
      });
    } catch (error) {
      this.showHint('复制失败');
    }
  }

  /**
   * 引用回复：与工作模式一致 —— 引文进「引用卡片」而不是直接拼进草稿，
   * 卡片显示在展开态输入条里，发送时才把「> 引文」拼到正文前面。
   */
  private quoteMessageText(message: BotChatMessage): void {
    const raw: string = message.text.trim();
    if (raw.length === 0) {
      return;
    }
    let preview: string = '';
    const lines: string[] = raw.split(String.fromCharCode(10));
    for (const line of lines) {
      const trimmed: string = line.trim();
      if (trimmed.length > 0) {
        preview = trimmed;
        break;
      }
    }
    if (preview.length === 0) {
      return;
    }
    if (preview.length > 160) {
      preview = preview.substring(0, 160) + '…';
    }
    this.quotePreview = preview;
    this.quoteRawText = raw;
    this.voiceMode = false;
    this.inputSheetOpen = true;
    setTimeout(() => {
      try {
        this.getUIContext().getFocusController().requestFocus('bot-chat-draft');
      } catch (err) {
      }
    }, 80);
  }

  /** attachmentId → sessionId（Markdown 正文里 /__bot_image__/<id> 需要它才能拉图） */
  private botImageIndex: Map<string, string> = new Map<string, string>();

  private rebuildImageIndex(): void {
    this.botImageIndex.clear();
    for (const message of this.state.messages) {
      for (const image of message.images) {
        this.botImageIndex.set(image.attachmentId, image.sessionId);
      }
    }
  }

  /**
   * 正文里 ![](/__bot_image__/<attachmentId>) / ![](/__bot_image__/<id>/<name>) 的图片：
   * 解析成 BotImageCache 的本地路径；尚未缓存时后台拉取，拉完用 imageRevision 触发重绘。
   * 这样助手回复正文里的图片会**直接显示成图片预览**（可点开大图），而不是留一行裸路径。
   */
  private resolveBotImage(src: string): string {
    const marker: string = '/__bot_image__/';
    const at: number = src.indexOf(marker);
    if (at < 0) {
      return '';
    }
    let rest: string = src.substring(at + marker.length);
    const cut: number = rest.indexOf('/');
    if (cut >= 0) {
      rest = rest.substring(0, cut);
    }
    const attachmentId: string = rest.trim();
    if (attachmentId.length === 0) {
      return '';
    }
    const sessionId: string = this.botImageIndex.get(attachmentId) ?? '';
    if (sessionId.length === 0) {
      return '';
    }
    const key: string = sessionId + ':' + attachmentId;
    const cached: string = BotImageCache.get().cachedPath(key);
    if (cached.length > 0) {
      return cached;
    }
    BotImageCache.get().load(key, this.state.selectedChatId ?? '', sessionId, attachmentId, 'image/png',
      (ready: string) => {
        this.imageRevision += 1;
      });
    return '';
  }

  /** 单图/多图的自适应尺寸：按图片宽高比给接近 iOS 的预览大小 */
  /** 卡片内可用宽度：助手卡片有内边距，图片不能按气泡最大宽铺满，否则右侧被裁 */
  private cardContentWidth(): number {
    return this.bubbleMaxWidth() - 2 * BUBBLE_PAD_H;
  }

  private imageBoxWidth(image: BotChatImage, single: boolean, maxWidth: number): number {
    const limit: number = Math.min(maxWidth, 360);
    if (!single) {
      return Math.round((limit - 6) / 2);
    }
    // 单图不再铺满气泡宽，限制在 280 以内（此前太大）
    return Math.min(limit, 280);
  }

  private imageBoxHeight(image: BotChatImage, single: boolean, maxWidth: number): number {
    const width: number = this.imageBoxWidth(image, single, maxWidth);
    const ratio: number = image.width > 0 && image.height > 0 ? image.height / image.width : 0.75;
    const height: number = Math.round(width * ratio);
    return Math.max(80, Math.min(height, 240));
  }

  /** 交付文件里那些「其实是图片」的（png/jpg/...）：下载后直接当图片预览，不再显示文件卡 */
  private isImageFile(name: string): boolean {
    const ext: string = this.fileExtension(name);
    return ext === 'png' || ext === 'jpg' || ext === 'jpeg' || ext === 'gif'
      || ext === 'webp' || ext === 'bmp' || ext === 'heic';
  }

  /** 交付图片是否已尝试过且失败（用于显示「点击重试」，避免一直转圈） */
  private fileImageFailed(file: BotPresentedFile): boolean {
    return this.fileImageFailures.indexOf(file.path) >= 0;
  }

  /** 会话 id 兜底顺序：消息自带 → 页面缓存 → 当前会话 */
  private sessionIdForFiles(hint: string): string {
    if (hint.length > 0) {
      return hint;
    }
    if (this.fileSessionHint.length > 0) {
      return this.fileSessionHint;
    }
    const chat: BotChat | null = this.chat();
    return chat !== null && chat.sessionId !== undefined ? chat.sessionId : '';
  }

  private retryFileImage(file: BotPresentedFile): void {
    const at: number = this.fileImageFailures.indexOf(file.path);
    if (at >= 0) {
      this.fileImageFailures.splice(at, 1);
    }
    const busyAt: number = this.fileImageBusy.indexOf(file.path);
    if (busyAt >= 0) {
      this.fileImageBusy.splice(busyAt, 1);
    }
    this.imageRevision += 1;
  }

  /**
   * 交付图片的本地路径。sessionId 优先用消息自带的（Bot 聊天里 chat.sessionId 可能为空，
   * 之前就是因为取不到会话 id 直接 return，图片永远停在「加载中」）。
   */
  private fileImagePath(file: BotPresentedFile, sessionIdHint: string): string {
    const key: string = file.path;
    const cached: string = this.fileImagePaths.get(key) ?? '';
    if (cached.length > 0) {
      return cached;
    }
    if (this.fileImageBusy.indexOf(key) >= 0 || this.fileImageFailures.indexOf(key) >= 0) {
      return '';
    }
    const sessionId: string = this.sessionIdForFiles(sessionIdHint);
    if (sessionId.length === 0) {
      this.fileImageFailures.push(key);
      this.imageRevision += 1;
      Logger.warn('BOT_FILE no sessionId for ' + file.path);
      return '';
    }
    const context = getContext(this) as common.UIAbilityContext;
    if (context === undefined) {
      return '';
    }
    this.fileImageBusy.push(key);
    // 交付文件给的是主机上的**绝对路径**，而 file-download-open 只接受工作区相对路径：
    // 先用 file-resolve 解析出相对路径，再分块下载。
    const client: GatewayClient = GatewayClient.get();
    Logger.info('BOT_FILE resolve ' + file.path);
    client.resolveFile(sessionId, file.path).then((resolved) => {
      const rel: string = resolved.path !== undefined ? String(resolved.path) : '';
      if (rel.length === 0) {
        throw new Error('empty resolved path');
      }
      return downloadAttachment(context, client, sessionId, rel);
    }).then((result: DownloadResult) => {
      Logger.info('BOT_FILE downloaded ' + result.localPath);
      this.fileImagePaths.set(key, result.localPath);
      this.imageRevision += 1;
    }).catch((error: Error) => {
      Logger.warn('BOT_FILE failed: ' + (error instanceof Error ? error.message : String(error)));
      this.fileImageFailures.push(key);
      this.imageRevision += 1;
    });
    return '';
  }

  /** 交付图片的展示尺寸：单图铺满气泡宽、多图两列（与附件图片同一套） */
  @Builder
  fileImageCard(file: BotPresentedFile, single: boolean, sessionIdHint: string) {
    Stack({ alignContent: Alignment.Center }) {
      if (this.fileImagePath(file, sessionIdHint).length > 0) {
        Image(this.fileUri(this.fileImagePath(file, sessionIdHint)))
          .width('100%')
          .height(single ? 150 : 120)
          .objectFit(ImageFit.Cover)
          .borderRadius(12)
      } else if (this.fileImageFailed(file)) {
        // 失败不再一直转圈：给明确状态，点一下重试
        Column({ space: 6 }) {
          Text('图片加载失败')
            .fontSize(13)
            .fontColor(this.subColor())
          Text('点击重试')
            .fontSize(13)
            .fontColor(this.botBlue())
        }
        .width('100%')
        .height(single ? 180 : 120)
        .justifyContent(FlexAlign.Center)
        .backgroundColor(this.isDark ? 'rgba(255,255,255,0.06)' : 'rgba(0,0,0,0.05)')
        .borderRadius(12)
      } else {
        Row({ space: 8 }) {
          LoadingProgress()
            .width(16)
            .height(16)
            .color(this.subColor())
          Text('图片加载中…')
            .fontSize(13)
            .fontColor(this.subColor())
        }
        .width('100%')
        .height(single ? 180 : 120)
        .justifyContent(FlexAlign.Center)
        .backgroundColor(this.isDark ? 'rgba(255,255,255,0.06)' : 'rgba(0,0,0,0.05)')
        .borderRadius(12)
      }
    }
    .width(single ? '62%' : '48%')
    .margin({ bottom: 8 })
    .onClick(() => {
      const ready: string = this.fileImagePath(file, sessionIdHint);
      if (ready.length > 0) {
        // 点击打开底部玻璃弹窗大图预览
        this.openImagePreview(this.fileUri(ready));
        return;
      }
      if (this.fileImageFailed(file)) {
        this.retryFileImage(file);
        return;
      }
      this.showHint('图片还在加载，请稍候');
    })
  }

  /**
   * ArkUI 的 Image 只认 file:// 前缀的本地文件：
   * downloadAttachment 返回的是裸绝对路径（/data/storage/...），
   * 直接丢给 Image 会「什么都看不到」，这里统一补前缀。
   */
  private fileUri(path: string): string {
    if (path.length === 0) {
      return '';
    }
    return path.startsWith('file://') ? path : 'file://' + path;
  }

  private openImagePreview(path: string): void {
    Logger.info('[BotPreview] tap pathLen=' + path.length.toString());
    if (path.length === 0) {
      return;
    }
    this.previewPath = this.fileUri(path);
    this.previewZoom = 1;
    this.previewZoomBase = 1;
    this.previewOpen = true;
  }

  /** 大图 + 双指缩放（1~4 倍，松手保持）—— 与工作模式 zoomablePreviewImage 同一套 */
  @Builder
  zoomablePreviewImage(path: string) {
    if (path.length > 0) {
      Image(path)
        .width('100%')
        .layoutWeight(1)
        .objectFit(ImageFit.Contain)
        .margin({ bottom: 12 })
        .scale({ x: this.previewZoom, y: this.previewZoom })
        .gesture(
          PinchGesture({ fingers: 2 })
            .onActionStart(() => {
              this.previewZoomBase = this.previewZoom;
            })
            .onActionUpdate((event: GestureEvent) => {
              const next: number = this.previewZoomBase * event.scale;
              this.previewZoom = next < 1 ? 1 : (next > 4 ? 4 : next);
            })
        )
    }
  }

  /** 图片预览弹窗内容（底部玻璃 sheet，下拉/点空白关闭，与工作模式同构） */
  @Builder
  imagePreviewSheet() {
    Column() {
      Row() {
        Column()
          .width(36)
          .height(4)
          .borderRadius(2)
          .backgroundColor(this.isDark ? 'rgba(255,255,255,0.30)' : 'rgba(16,19,24,0.18)')
      }
      .width('100%')
      .justifyContent(FlexAlign.Center)
      .padding({ top: 8, bottom: 6 })

      this.zoomablePreviewImage(this.previewPath)
    }
    .width('100%')
    .height('100%')
    .padding({ left: 12, right: 12, top: 4, bottom: 8 })
    .backgroundColor(Color.Transparent)
  }

  private fileExtension(name: string): string {
    const normalized: string = name.replace(/\\/g, '/');
    const base: string = normalized.substring(normalized.lastIndexOf('/') + 1).toLowerCase();
    const dot: number = base.lastIndexOf('.');
    return dot >= 0 ? base.substring(dot + 1) : '';
  }

  private fileNameOf(file: BotPresentedFile): string {
    const normalized: string = file.name.length > 0 ? file.name : file.path;
    const base: string = normalized.replace(/\\/g, '/');
    const at: number = base.lastIndexOf('/');
    return at >= 0 ? base.substring(at + 1) : base;
  }

  /** 文件类型主色（对齐 iOS FileIconKind.colorRgb，按扩展名分组） */
  private fileTint(kind: string): string {
    if (kind === 'pdf') return '#D92D20';
    if (kind === 'document') return '#155EEF';
    if (kind === 'sheet') return '#079455';
    if (kind === 'slides') return '#E62E05';
    if (kind === 'code') return '#444CE7';
    if (kind === 'image') return '#7F56D9';
    if (kind === 'media') return '#DD2590';
    if (kind === 'video') return '#155EEF';
    return '#344054';
  }

  /** 扩展名 → 图标分组（对齐 shared FileIconKind 的映射口径） */
  private fileKindOf(name: string): string {
    const ext: string = this.fileExtension(name);
    if (ext === 'pdf') return 'pdf';
    if (ext === 'doc' || ext === 'docx' || ext === 'odt' || ext === 'epub' || ext === 'rtf') return 'document';
    if (ext === 'xls' || ext === 'xlsx' || ext === 'csv' || ext === 'tsv' || ext === 'ods') return 'sheet';
    if (ext === 'ppt' || ext === 'pptx' || ext === 'odp') return 'slides';
    if (ext === 'png' || ext === 'jpg' || ext === 'jpeg' || ext === 'gif' || ext === 'webp' || ext === 'svg') return 'image';
    if (ext === 'mp3' || ext === 'wav' || ext === 'm4a') return 'media';
    if (ext === 'mp4' || ext === 'mov' || ext === 'mkv') return 'video';
    if (ext === 'txt' || ext === 'md' || ext === 'markdown') return 'text';
    const code: string[] = ['c', 'cpp', 'h', 'hpp', 'cs', 'java', 'kt', 'swift', 'py', 'js', 'jsx', 'ts', 'tsx',
      'html', 'css', 'scss', 'vue', 'svelte', 'go', 'rs', 'dart', 'rb', 'php', 'sh', 'ps1', 'sql', 'json',
      'yaml', 'yml', 'xml', 'toml', 'ini', 'conf', 'env', 'gradle', 'cmake', 'make', 'bat'];
    if (code.indexOf(ext) >= 0) return 'code';
    if (ext === 'zip' || ext === 'rar' || ext === '7z') return 'archive';
    if (ext === 'apk' || ext === 'ipa') return 'package';
    return 'unknown';
  }

  /**
   * 文件卡背景色：主色与表面混色（对齐 iOS cardBackgroundRgb，浅色这边压重过）。
   * 浅色原来 8% 主色 + 纯白，落在浅薰衣草流体背景上几乎是白片、卡片边界发虚；
   * 改成 14% 主色 + 略灰的纸面（246,245,249），卡片才立得起来。
   */
  private fileCardBg(kind: string): string {
    const tint: string = this.fileTint(kind);
    const amount: number = this.isDark ? 0.16 : 0.14;
    const surface: number[] = this.isDark ? [28, 28, 30] : [246, 245, 249];
    const value: number = parseInt(tint.substring(1), 16);
    const red: number = Math.round(((value >> 16) & 255) * amount + surface[0] * (1 - amount));
    const green: number = Math.round(((value >> 8) & 255) * amount + surface[1] * (1 - amount));
    const blue: number = Math.round((value & 255) * amount + surface[2] * (1 - amount));
    return 'rgb(' + red.toString() + ',' + green.toString() + ',' + blue.toString() + ')';
  }

  /**
   * 文件卡左侧彩色图标（对齐 dsh-mobile 安卓端截图）：
   * 该类型主色填充的圆角方块 + 白色大写扩展名文字（DOCX / PNG / PDF …）。
   */
  /**
   * 文件图标：和工作模式共用现成的 Untitled UI 文件图标（ficon_*.svg，自带页面折角），
   * 不再自绘「彩色方块 + 扩展名字」。
   */
  @Builder
  fileGlyph(name: string) {
    Image(fileKindIcon(botFileKindOf(name)))
      .width(48)
      .height(48)
      .objectFit(ImageFit.Contain)
      .flexShrink(0)
  }

  /** 文件卡图标里的扩展名徽标（大写，最多 4~5 个字符） */
  private fileBadge(name: string): string {
    const ext: string = this.fileExtension(name);
    if (ext.length === 0) {
      return 'FILE';
    }
    const upper: string = ext.toUpperCase();
    return upper.length > 5 ? upper.substring(0, 5) : upper;
  }

  /**
   * 文件卡（对齐 iOS FileReferenceCard）：图标 + 文件名 + 描述，宽度自适应、最大 320，
   * 背景按文件类型着色，圆角 12，点按交给页面处理。
   */
  @Builder
  fileCard(file: BotPresentedFile) {
    Row({ space: 12 }) {
      this.fileGlyph(this.fileNameOf(file))
      Column({ space: 4 }) {
        Text(this.fileNameOf(file))
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.ink())
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
        Text(file.description !== undefined && file.description.length > 0
          ? file.description
          : this.fileKindLabel(this.fileKindOf(this.fileNameOf(file))))
          .fontSize(11.5)
          .fontColor(this.subColor())
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
    }
    .padding({ left: 14, right: 14, top: 12, bottom: 12 })
    // 与回复气泡完全同宽（气泡正文统一用 bubbleMaxWidth）
    .width('100%')
    .constraintSize({ minHeight: 76 })
    // 文档卡恢复彩色底板（按文件类型着色），放在回复卡片外面
    .backgroundColor(this.fileCardBg(this.fileKindOf(this.fileNameOf(file))))
    .borderRadius(14)
    .onClick(() => {
      this.onOpenFile(file);
    })
  }


  /**
   * 点正文里的文件链接（蓝色下划线）：
   * 图片 / 文本 / PDF → 底部弹窗预览；docx/xlsx/pptx 等 → 下载后交给系统 PreviewKit 全屏预览。
   * 非文件链接（http 等）保持原来的「复制链接」行为。
   */
  private onMarkdownFileLink(text: string, href: string): void {
    let target: string = href.trim();
    if (target.length >= 2) {
      const bf: string = target.charAt(0);
      const bl: string = target.charAt(target.length - 1);
      if ((bf === '<' && bl === '>') || (bf === '`' && bl === '`')) {
        target = target.substring(1, target.length - 1).trim();
      }
    }
    if (target.length === 0) {
      return;
    }
    const lower: string = target.toLowerCase();
    if (target.startsWith('#') || lower.startsWith('mailto:') || lower.startsWith('tel:')) {
      this.showHint('已复制链接');
      const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, target);
      pasteboard.getSystemPasteboard().setData(data).catch((err: Error) => {
        Logger.warn('BOT_LINK copy failed ' + err.message);
      });
      return;
    }
    if (lower.startsWith('http://') || lower.startsWith('https://')) {
      // 网页：底部弹窗里用 Web 组件渲染（与本地 html 同一套）
      const title: string = text.trim().length > 0 && text.trim() !== target ? text.trim() : this.webHostOf(target);
      this.filePreviewName = title;
      this.filePreviewIsHtml = true;
      this.filePreviewIsImage = false;
      this.filePreviewIsPdf = false;
      this.filePreviewText = '';
      this.filePreviewError = '';
      this.filePreviewLoading = false;
      this.filePreviewIsWeb = true;
      this.filePreviewHtmlUrl = target;
      this.filePreviewOpen = true;
      return;
    }
    if (target.startsWith('file://')) {
      target = target.substring('file://'.length);
    }
    try {
      target = decodeURIComponent(target);
    } catch (err) {
    }
    const hashIndex: number = target.indexOf('#');
    if (hashIndex >= 0) {
      target = target.substring(0, hashIndex);
    }
    const queryIndex: number = target.indexOf('?');
    if (queryIndex >= 0) {
      target = target.substring(0, queryIndex);
    }
    const path: string = target.trim();
    if (path.length === 0) {
      return;
    }
    const name: string = this.baseNameOf(path);
    // 方括号写法（[文件.xlsx]）给的是纯文件名：先在当前会话的交付文件里找同名条目，拿到真实路径
    const hit: BotPresentedFile | null = this.findPresentedFile(name);
    if (hit !== null) {
      this.onOpenFile(hit);
      return;
    }
    const file: BotPresentedFile = { name: name, path: path };
    this.onOpenFile(file);
  }


  /** 在当前会话的消息里按文件名找交付文件（找不到返回 null） */
  private findPresentedFile(name: string): BotPresentedFile | null {
    if (name.length === 0) {
      return null;
    }
    const messages: BotChatMessage[] = this.state.messages;
    for (let i = messages.length - 1; i >= 0; i--) {
      for (const file of messages[i].files) {
        if (this.fileNameOf(file) === name) {
          return file;
        }
      }
    }
    return null;
  }

  /** 正文里提到的 .md 文件（[标题](x.md) 或裸路径），用于在 Bot 模式下补一张文件卡 */
  private mentionedMdFiles(message: BotChatMessage): BotPresentedFile[] {
    const out: BotPresentedFile[] = [];
    const text: string = message.text;
    if (text.length === 0 || text.toLowerCase().indexOf('.md') < 0) {
      return out;
    }
    const linkPattern: RegExp = new RegExp('\\[([^\\]]+)\\]\\(([^)\\s]+\\.md)\\)', 'gi');
    const matches: RegExpMatchArray | null = text.match(linkPattern);
    if (matches !== null) {
      for (const raw of matches) {
        // 只转义一层：解码后是 \(([^)\s]+\.md)\)；多写一层会变成「\\(…)\)」→ 括号不配对，
        // new RegExp 直接抛 SyntaxError: capture syntax error（渲染期抛异常 = 整个 App 被杀）
        const inner: RegExp = new RegExp('\\(([^)\\s]+\\.md)\\)', 'i');
        const hit: RegExpMatchArray | null = raw.match(inner);
        if (hit !== null && hit.length > 1) {
          this.pushMdFile(out, hit[1]);
        }
      }
    }
    // 裸路径：xxx.md（前后是空白或标点）
    const barePattern: RegExp = new RegExp('[\\w./\\-\\u4e00-\\u9fa5]+\\.md\\b', 'gi');
    const bare: RegExpMatchArray | null = text.match(barePattern);
    if (bare !== null) {
      for (const raw of bare) {
        this.pushMdFile(out, raw);
      }
    }
    return out;
  }

  private pushMdFile(out: BotPresentedFile[], path: string): void {
    const trimmed: string = path.trim();
    if (trimmed.length === 0) {
      return;
    }
    const exists: boolean = out.some((one: BotPresentedFile) => one.path === trimmed);
    if (exists) {
      return;
    }
    const name: string = this.baseNameOf(trimmed);
    const file: BotPresentedFile = { name: name, path: trimmed };
    out.push(file);
  }
  /** 路径最后一段作为文件名（兼容 / 与 \\） */
  private baseNameOf(path: string): string {
    let cut: number = path.lastIndexOf('/');
    const win: number = path.lastIndexOf('\\');
    if (win > cut) {
      cut = win;
    }
    return cut >= 0 ? path.substring(cut + 1) : path;
  }

  /** 网页链接的兜底标题：取域名 */
  private webHostOf(target: string): string {
    const start: number = target.indexOf('//');
    const rest: string = start >= 0 ? target.substring(start + 2) : target;
    const slash: number = rest.indexOf('/');
    return slash > 0 ? rest.substring(0, slash) : rest;
  }
  /** 没有 description 时的兜底副标题（文档/图片/表格…） */
  private fileKindLabel(kind: string): string {
    if (kind === 'pdf') return 'PDF 文档';
    if (kind === 'document') return '文档';
    if (kind === 'sheet') return '表格';
    if (kind === 'slides') return '演示文稿';
    if (kind === 'image') return '图片';
    if (kind === 'html') return '网页';
    if (kind === 'code') return '代码文件';
    if (kind === 'media') return '音频';
    if (kind === 'video') return '视频';
    if (kind === 'archive') return '压缩包';
    if (kind === 'package') return '安装包';
    return '文件';
  }

  /**
   * 应用内文档预览：交给系统 PreviewKit（docx/xlsx/pptx/pdf 都能渲染）。
   * 返回 false 表示这台设备/该类型不支持，调用方回退到原来的文件信息卡片。
   */
  private async previewInApp(context: common.UIAbilityContext, localPath: string, title: string): Promise<boolean> {
    try {
      const uri: string = fileUri.getUriFromPath(localPath);
      const can: boolean = await filePreview.canPreview(context, uri);
      if (!can) {
        return false;
      }
      // mimeType 传空串：由系统按 URI 后缀推断（避免自己维护扩展名映射表）
      const info: filePreview.PreviewInfo = { uri: uri, mimeType: '', title: title };
      await filePreview.openPreview(context, info);
      Logger.info('BOT_FILE previewInApp ok ' + title);
      return true;
    } catch (err) {
      Logger.warn('BOT_FILE previewInApp failed ' + title + ' '
        + (err instanceof Error ? err.message : String(err)));
      return false;
    }
  }

  /**
   * 点交付文件卡：图片看大图、文本看内容；docx/xlsx/pptx/pdf 先交给系统 PreviewKit 在应用内预览，
   * 真正不支持时才回退到底部玻璃弹窗里的文件信息卡。
   */
  private onOpenFile(file: BotPresentedFile): void {
    const sessionId: string = this.sessionIdForFiles('');
    if (sessionId.length === 0) {
      this.showHint('会话未就绪，稍后再试');
      return;
    }
    this.filePreviewSource = file;
    this.filePreviewName = this.fileNameOf(file);
    this.filePreviewLocalPath = '';
    this.filePreviewText = '';
    this.filePreviewError = '';
    this.filePreviewSize = '';
    this.filePreviewIsImage = this.isImageFile(this.filePreviewName);
    this.filePreviewIsPdf = this.isPdfFile(this.filePreviewName);
    // 网页：半模态里用 Web 组件渲染（保留完整 CSS/JS），不进纯文本分支
    this.filePreviewIsHtml = this.isHtmlFile(this.filePreviewName);
    this.filePreviewIsWeb = false;
    this.filePreviewHtmlUrl = '';
    const isText: boolean = this.isTextFile(this.filePreviewName);
    // 图片 / 文本 / PDF 走自家底部弹窗；其它文档（docx / xlsx / pptx …）不弹弹窗，
    // 下载完直接交给系统 PreviewKit 全屏预览（它没法嵌进我们的弹窗）
    const systemPreviewOnly: boolean = !this.filePreviewIsImage && !this.filePreviewIsPdf && !isText
      && !this.filePreviewIsHtml;
    this.filePreviewLoading = true;
    this.filePreviewOpen = !systemPreviewOnly;
    const context = getContext(this) as common.UIAbilityContext;
    const client: GatewayClient = GatewayClient.get();
    Logger.info('BOT_FILE preview ' + file.path + ' system=' + (systemPreviewOnly ? '1' : '0'));
    client.resolveFile(sessionId, file.path).then((resolved) => {
      const rel: string = resolved.path !== undefined ? String(resolved.path) : '';
      if (rel.length === 0) {
        throw new Error('empty resolved path');
      }
      return downloadAttachment(context, client, sessionId, rel);
    }).then((result: DownloadResult): Promise<void> => {
      this.filePreviewLocalPath = result.localPath;
      this.filePreviewSize = this.formatFileSize(result.size);
      if (this.filePreviewIsImage) {
        this.filePreviewLoading = false;
        this.imageRevision += 1;
        return Promise.resolve();
      }
      if (this.filePreviewIsHtml) {
        // 网页：本地路径转 file:// 交给 Web 组件，弹窗内直接渲染
        this.filePreviewHtmlUrl = result.localPath.startsWith('file://')
          ? result.localPath : 'file://' + result.localPath;
        this.filePreviewLoading = false;
        return Promise.resolve();
      }
      if (this.isTextFile(this.filePreviewName)) {
        return this.readTextFile(result.localPath).then((text: string) => {
          this.filePreviewText = text;
          this.filePreviewLoading = false;
        });
      }
      if (this.filePreviewIsPdf) {
        // PDF：不走系统预览，直接用 PDFKit 的 PdfView 嵌在底部弹窗里渲染
        return this.loadPdfPreview(result.localPath);
      }
      // 其它文档：系统 PreviewKit 全屏预览（弹窗根本没打开，失败给提示）
      return this.previewInApp(context, result.localPath, this.filePreviewName).then((opened: boolean) => {
        this.filePreviewLoading = false;
        if (!opened) {
          this.showHint('该格式暂不支持在应用内预览');
        }
      });
    }).catch((error: Error) => {
      Logger.warn('BOT_FILE preview failed: ' + error.message);
      this.filePreviewLoading = false;
      if (systemPreviewOnly) {
        this.showHint('文件下载失败，请确认主机在线后重试');
      } else {
        this.filePreviewError = '文件下载失败，请确认主机在线后重试';
      }
    });
  }

  /** 本地文件大小的人话格式 */
  private formatFileSize(bytes: number): string {
    if (bytes <= 0) {
      return '';
    }
    if (bytes < 1024) {
      return bytes.toString() + ' B';
    }
    if (bytes < 1024 * 1024) {
      return (bytes / 1024).toFixed(1) + ' KB';
    }
    return (bytes / (1024 * 1024)).toFixed(1) + ' MB';
  }

  private isPdfFile(name: string): boolean {
    return this.fileExtension(name) === 'pdf';
  }

  /** 网页文件：走 Web 组件渲染而不是文本预览 */
  private isHtmlFile(name: string): boolean {
    return /\.(html?|xhtml)$/i.test(name.trim());
  }

  /** 把 PDF 载入 PdfView；失败时在弹窗里给错误文案 */
  private loadPdfPreview(localPath: string): Promise<void> {
    return this.pdfController.loadDocument(localPath).then(() => {
      this.filePreviewLoading = false;
    }).catch((error: Error) => {
      Logger.warn('BOT_FILE pdf load failed: ' + error.message);
      this.filePreviewLoading = false;
      this.filePreviewError = 'PDF 解析失败，请重试';
    });
  }

  private isTextFile(name: string): boolean {
    const ext: string = this.fileExtension(name);
    return ext === 'txt' || ext === 'md' || ext === 'json' || ext === 'csv' || ext === 'log'
      || ext === 'xml' || ext === 'yml' || ext === 'yaml' || ext === 'html' || ext === 'css'
      || ext === 'js' || ext === 'ts' || ext === 'ets' || ext === 'kt' || ext === 'java'
      || ext === 'py' || ext === 'swift' || ext === 'sh';
  }

  private async readTextFile(localPath: string): Promise<string> {
    try {
      const content: string = fileIo.readTextSync(localPath);
      // 太长就截断，避免一次渲染巨大文本卡住页面
      return content.length > 40000 ? content.substring(0, 40000) + '\n\n…（内容过长，仅显示前 40000 字）' : content;
    } catch (error) {
      return '';
    }
  }

  /** 网页链接图标：与正文行内链接一致（公众号 / 微信 → 微信图标，其余 → 地球，深色走深色描边版） */
  private webLinkIcon(url: string): Resource {
    const value: string = url.trim().toLowerCase();
    if (value.indexOf('mp.weixin.qq.com') >= 0 || value.indexOf('weixin.qq.com') >= 0
      || value.indexOf('wechat.com') >= 0) {
      return $r('app.media.proc_wechat');
    }
    return this.isDark ? $r('app.media.proc_web_dark') : $r('app.media.proc_web');
  }

  /** 交付文件预览弹窗（底部原生玻璃 sheet，与图片预览/角色弹窗同一套材质） */
  @Builder
  filePreviewSheet() {
    Column() {
      // 标题行：图标 + 文件名 + 大小
      Row({ space: 12 }) {
        if (this.filePreviewIsWeb) {
          // 网页链接：和正文里同一套地球图标（公众号/微信走微信图标），不再套「未知文件」的问号图标
          Image(this.webLinkIcon(this.filePreviewHtmlUrl))
            .width(38)
            .height(38)
            .objectFit(ImageFit.Contain)
            .flexShrink(0)
        } else {
          this.fileGlyph(this.filePreviewName)
        }
        Column({ space: 3 }) {
          Text(this.filePreviewName)
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.ink())
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
          if (this.filePreviewSize.length > 0) {
            Text(this.filePreviewSize)
              .fontSize(12)
              .fontColor(this.subColor())
          }
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
        Row() {
          SymbolGlyph($r('sys.symbol.xmark'))
            .fontSize(16)
            .fontColor([this.subColor()])
        }
        .width(30)
        .height(30)
        .borderRadius(15)
        .justifyContent(FlexAlign.Center)
        .backgroundColor(this.isDark ? 'rgba(255,255,255,0.10)' : 'rgba(16,19,24,0.06)')
        .onClick(() => {
          this.filePreviewOpen = false;
        })
      }
      .width('100%')
      .padding({ top: 14, bottom: 12 })
      .alignItems(VerticalAlign.Center)

      // 内容区
      Column() {
        if (this.filePreviewLoading) {
          Column({ space: 10 }) {
            LoadingProgress()
              .width(26)
              .height(26)
              .color(this.botBlue())
            Text('正在从主机加载…')
              .fontSize(13)
              .fontColor(this.subColor())
          }
          .width('100%')
          .height('100%')
          .justifyContent(FlexAlign.Center)
        } else if (this.filePreviewError.length > 0) {
          Text(this.filePreviewError)
            .fontSize(14)
            .fontColor(this.subColor())
            .padding(24)
        } else if (this.filePreviewIsHtml && this.filePreviewHtmlUrl.length > 0) {
          // 网页：Web 组件渲染完整 HTML（CSS/JS 都生效，可交互）
          Web({ src: this.filePreviewHtmlUrl, controller: this.htmlWebController })
            .width('100%')
            .layoutWeight(1)
            .fileAccess(true)
            .javaScriptAccess(true)
            .domStorageAccess(true)
            .backgroundColor(Color.Transparent)
            .borderRadius(14)
            .clip(true)
        } else if (this.filePreviewIsPdf && this.filePreviewLocalPath.length > 0) {
          // PDF 用 PDFKit 的 PdfView 在弹窗里渲染（可滚动、可缩放，由组件自己处理）
          PdfView({ controller: this.pdfController })
            .width('100%')
            .layoutWeight(1)
        } else if (this.filePreviewIsImage && this.filePreviewLocalPath.length > 0) {
          this.zoomablePreviewImage(this.fileUri(this.filePreviewLocalPath))
        } else if (this.filePreviewText.length > 0) {
          Scroll() {
            Text(this.filePreviewText)
              .fontSize(13)
              .lineHeight(20)
              .fontFamily('monospace')
              .fontColor(this.ink())
              .width('100%')
              .textAlign(TextAlign.Start)
              .padding({ left: 14, right: 14, top: 12, bottom: 20 })
          }
          .width('100%')
          .layoutWeight(1)
          .scrollBar(BarState.Off)
          .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
          .borderRadius(14)
          .backgroundColor(this.isDark ? 'rgba(255,255,255,0.05)' : 'rgba(16,19,24,0.04)')
        } else {
          // 不支持内联预览的格式（docx / pdf / ppt …）：给文件信息 + 明确说明
          Column({ space: 14 }) {
            this.fileGlyph(this.filePreviewName)
            Text('该格式暂不支持在应用内预览')
              .fontSize(14)
              .fontColor(this.subColor())
            Text('文件已下载到本机，可在主机侧打开查看')
              .fontSize(12)
              .fontColor(this.subColor())
          }
          .width('100%')
          .height('100%')
          .justifyContent(FlexAlign.Center)
        }
      }
      .width('100%')
      .layoutWeight(1)
    }
    .width('100%')
    .height('100%')
    .padding({ left: 16, right: 16, top: 4, bottom: 16 })
  }

  // ==================== 「+」附件（对齐工作模式 composer 的加号菜单） ====================

  /** 主机是否支持随消息发图片（bot 能力位） */
  private attachSupported(): boolean {
    return this.state.supported && this.state.attachmentsSupported;
  }

  private showHint(message: string): void {
    this.showDockToast(message, false);
  }

  /** 输入框上方的浮窗气泡：3 秒自动消失，红色用于错误 */
  private showDockToast(message: string, red: boolean): void {
    if (message.length === 0) {
      return;
    }
    if (this.dockToastTimer >= 0) {
      clearTimeout(this.dockToastTimer);
      this.dockToastTimer = -1;
    }
    this.hint = message;
    this.dockToastRed = red;
    this.dockToast = message;
    this.dockToastTimer = setTimeout(() => {
      this.dockToast = '';
      this.hint = '';
      this.dockToastTimer = -1;
    }, 3000);
  }

  private isImageAttachment(name: string): boolean {
    const lower: string = name.toLowerCase();
    return lower.endsWith('.jpg') || lower.endsWith('.jpeg') || lower.endsWith('.png')
      || lower.endsWith('.webp') || lower.endsWith('.heic') || lower.endsWith('.heif')
      || lower.endsWith('.gif') || lower.endsWith('.bmp');
  }

  private appendPicked(picked: PickedAttachment[]): void {
    if (picked.length === 0) {
      this.showDockToast('没有选到附件', true);
      return;
    }
    const merged: PickedAttachment[] = this.pickedAttachments.slice();
    for (const one of this.localizeImages(picked)) {
      if (merged.length >= 8) {
        this.showHint('一次最多添加 8 个附件');
        break;
      }
      merged.push(one);
    }
    this.pickedAttachments = merged;
    // 选完附件打开输入半模态：附件行在 sheet 里可见，可直接继续输入或发送
    this.inputSheetOpen = true;
  }

  private pickAttachmentImages(): void {
    if (!this.attachSupported()) {
      this.showHint('当前主机不支持在 Bot 里发送图片');
      return;
    }
    Logger.info('[PICK] bot images start');
    pickImages(4).then((picked: PickedAttachment[]) => {
      Logger.info('[PICK] bot images returned n=' + picked.length.toString()
        + (picked.length > 0 ? ' first=' + picked[0].name + ' uri=' + picked[0].uri.substring(0, 40) : ''));
      this.appendPicked(picked);
    }).catch((error: Error) => {
      Logger.warn('[PICK] bot images failed: ' + error.message);
      this.showDockToast('选择图片失败：' + error.message, true);
    });
  }

  /** 本地文件：与工作模式同一个文档选择器（图片也可选，发送时按扩展名分流） */
  private pickAttachmentFiles(): void {
    try {
      const context = getContext(this) as common.UIAbilityContext;
      pickDocuments(context, 4).then((picked: PickedAttachment[]) => {
        this.appendPicked(picked);
      }).catch((error: Error) => {
        this.showHint('选择文件失败：' + error.message);
      });
    } catch (error) {
      this.showHint('选择文件失败');
    }
  }

  /** 选择器返回的 URI 可能是临时授权，复制到应用缓存目录后再读 */
  private localizeImages(picked: PickedAttachment[]): PickedAttachment[] {
    const out: PickedAttachment[] = [];
    let dir: string = '';
    try {
      const context = getContext(this) as common.UIAbilityContext;
      dir = context.cacheDir + '/bot-picked-images';
      try {
        fileIo.mkdirSync(dir);
      } catch (ignored) {
      }
    } catch (error) {
      dir = '';
    }
    for (const one of picked) {
      if (dir.length === 0) {
        out.push(one);
        continue;
      }
      const raw: string = one.uri.startsWith('file://') ? one.uri.substring(7) : one.uri;
      const dot: number = raw.lastIndexOf('.');
      const ext: string = dot > raw.lastIndexOf('/') ? raw.substring(dot) : '.jpg';
      const dest: string = dir + '/' + Date.now().toString() + '-' + out.length.toString() + ext;
      try {
        const source: fileIo.File = fileIo.openSync(one.uri, fileIo.OpenMode.READ_ONLY);
        try {
          fileIo.copyFileSync(source.fd, dest);
        } finally {
          fileIo.closeSync(source);
        }
        out.push({ uri: 'file://' + dest, name: one.name });
      } catch (error) {
        out.push(one);
      }
    }
    return out;
  }

  private removePickedImage(uri: string): void {
    this.pickedAttachments = this.pickedAttachments.filter((item: PickedAttachment) => item.uri !== uri);
  }

  private imageMediaTypeOf(name: string): string {
    const lower: string = name.toLowerCase();
    if (lower.endsWith('.png')) {
      return 'image/png';
    }
    if (lower.endsWith('.gif')) {
      return 'image/gif';
    }
    if (lower.endsWith('.webp')) {
      return 'image/webp';
    }
    if (lower.endsWith('.bmp')) {
      return 'image/bmp';
    }
    if (lower.endsWith('.heic') || lower.endsWith('.heif')) {
      return 'image/heic';
    }
    return 'image/jpeg';
  }

  /** 图片载荷带超时：解码/转码卡住不能拖死整次发送 */
  private imagePayloadWithTimeout(attachment: PickedAttachment): Promise<Object | undefined> {
    return new Promise<Object | undefined>((resolve: (value: Object | undefined) => void) => {
      let settled: boolean = false;
      const timer: number = setTimeout(() => {
        if (settled) {
          return;
        }
        settled = true;
        Logger.warn('[WriteBody] bot image payload timeout ' + attachment.name);
        resolve(undefined);
      }, 20000);
      buildSendImagePayload(attachment.uri, attachment.name).then((payload: Object | undefined) => {
        if (settled) {
          return;
        }
        settled = true;
        clearTimeout(timer);
        resolve(payload);
      }).catch((error: Error) => {
        if (settled) {
          return;
        }
        settled = true;
        clearTimeout(timer);
        Logger.warn('bot image payload failed ' + attachment.name + ': ' + error.message);
        resolve(undefined);
      });
    });
  }

  /** 图片附件 → { mediaType, data(base64), name }（单张 ≤12MB） */
  private imagePayloadOf(attachment: PickedAttachment): Object | undefined {
    try {
      const raw: string = attachment.uri.startsWith('file://') ? attachment.uri.substring(7) : attachment.uri;
      const source: fileIo.File = fileIo.openSync(raw, fileIo.OpenMode.READ_ONLY);
      try {
        const size: number = fileIo.statSync(source.fd).size;
        if (size <= 0 || size > 12 * 1024 * 1024) {
          return undefined;
        }
        const buffer: ArrayBuffer = new ArrayBuffer(size);
        fileIo.readSync(source.fd, buffer);
        const bytes: Uint8Array = new Uint8Array(buffer);
        const encoded: string = new util.Base64Helper().encodeToStringSync(bytes);
        const payload: BotImagePayload = {
          mediaType: this.imageMediaTypeOf(attachment.name),
          data: encoded,
          name: attachment.name
        };
        return payload as Object;
      } finally {
        fileIo.closeSync(source);
      }
    } catch (error) {
      return undefined;
    }
  }

  /** 打开输入半模态并聚焦文本域（键盘随 sheet 弹出） */
  private focusComposer(): void {
    this.inputSheetOpen = true;
    // 展开卡内容刚挂载：延迟拉起键盘，保证真机一次点按即弹
    setTimeout(() => {
      try {
        this.getUIContext().getFocusController().requestFocus('bot-chat-draft');
      } catch (error) {
      }
    }, 120);
    setTimeout(() => {
      try {
        this.getUIContext().getFocusController().requestFocus('bot-chat-draft');
      } catch (error) {
      }
    }, 300);
  }

  /**
   * 「+」圆钮：展开态 27（与工作模式 composer 的加号同尺寸）、收起态 46（独立圆钮）。
   * outlined=false 用于收起态：底色/描边已经由外层玻璃圆盘提供，不再叠一圈细线。
   * ring=false（收起态）：连描边圆环也不画 —— 玻璃按压形变时描边是刚性圆环不跟着形变，
   * 会和玻璃边缘分离成「两个圆」（对齐工作模式：工作模式收起态特意去掉了描边圆环）。
   */
  @Builder
  plusButton(size: number, outlined: boolean, ring: boolean) {
    Stack() {
      Text('+')
        .fontSize(size >= 36 ? 28 : 15)
        .fontColor(this.isDark ? '#F2EEF6' : '#252332')
    }
    .width(size)
    .height(size)
    .borderRadius(size / 2)
    // 纯白描边在白底/白玻璃上会「消失」，所以圆内补一层极淡的墨色填充（深色补白色），
    // 让「+」始终看得出来；材质仍由外层 HdsGlassSurface 提供。
    .backgroundColor(outlined
      ? (this.isDark ? 'rgba(255,255,255,0.10)' : 'rgba(16,19,24,0.06)')
      : Color.Transparent)
    .border(ring ? {
      width: 1,
      // 展开态卡片是白色玻璃 → 用白亮边；收起态圆钮浮在纯白页面上 → 白边会消失，改淡墨边
      color: this.isDark ? 'rgba(255,255,255,0.30)'
        : (outlined ? 'rgba(255,255,255,0.95)' : 'rgba(16,19,24,0.12)')
    } : { width: 0 })
    .opacity(this.attachSupported() ? 1 : 0.4)
    .enabled(true)
    .onClick(() => {
      this.attachMenuOpen = !this.attachMenuOpen;
    })
    .bindMenu(this.attachMenuOpen, this.attachMenu(), {
      placement: Placement.TopLeft,
      offset: { x: 0, y: 4 },
      onDisappear: () => {
        this.attachMenuOpen = false;
      }
    })
  }

  /** 展开态底部工具条的图标按钮：32 圆底 + 20 图标（与工作模式 toolbarButton 同一套） */
  @Builder
  attachToolButton(icon: Resource, label: string, onTap: () => void) {
    // 逐行照抄工作模式 ConversationComposer.toolbarButton（32 圆底 + 20 图标 +
    // #F1F4FA/#101318 着色 × 0.72/0.62 透明度），不再额外乘任何 opacity
    Stack() {
      Image(icon)
        .width(20)
        .height(20)
        .objectFit(ImageFit.Contain)
        .syncLoad(true)
        .colorFilter(this.toolbarIconTint())
        .opacity(this.toolbarIconOpacity())
    }
    .width(32)
    .height(32)
    .borderRadius(16)
    .accessibilityText(label)
    .onClick(() => {
      onTap();
    })
  }

  /** = 工作模式 chipIconOpacity() */
  private toolbarIconOpacity(): number {
    return this.isDark ? 0.72 : 0.62;
  }

  /** 「+」菜单的一行：左图标 + 标题，右侧灰色说明（与工作模式 ConversationComposer.attachMenuRow 同一套） */
  @Builder
  attachMenuRow(icon: Resource, iconDark: Resource, tintDark: boolean, label: string, desc: string,
    onTap: () => void) {
    Row({ space: 8 }) {
      if (this.isDark) {
        Image(iconDark)
          .width(20)
          .height(20)
          .objectFit(ImageFit.Contain)
          .colorFilter(tintDark ? this.navIconTint() : this.noTint())
      } else {
        Image(icon)
          .width(20)
          .height(20)
          .objectFit(ImageFit.Contain)
      }
      Text(label)
        .fontSize(14)
        .fontColor(this.ink())
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .constraintSize({ maxWidth: 84 })
      Text(desc)
        .fontSize(11.5)
        .fontColor(this.subColor())
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .textAlign(TextAlign.End)
        .layoutWeight(2)
    }
    .width('100%')
    .height(46)
    .padding({ left: 16, right: 20 })
    .borderRadius(10)
    .stateStyles({
      pressed: {
        .backgroundColor(this.isDark ? 'rgba(255,255,255,0.10)' : 'rgba(16,19,24,0.06)')
      },
      normal: {
        .backgroundColor(Color.Transparent)
      }
    })
    .onClick(() => {
      this.attachMenuOpen = false;
      onTap();
    })
  }

  @Builder
  attachMenu() {
    Column({ space: 0 }) {
      this.attachMenuRow($r('app.media.menu_image'), $r('app.media.menu_image'), true,
        '相册图片', '从相册选择', () => {
          this.pickAttachmentImages();
        })
      this.attachMenuRow($r('app.media.menu_external_file'), $r('app.media.menu_external_file'), true,
        '文件', '选择本地文件', () => {
          this.pickAttachmentFiles();
        })
    }
    .width(236)
    .padding({ top: 6, bottom: 8 })
    .alignItems(HorizontalAlign.Start)
  }

  /** 不改变颜色的颜色矩阵（图标自带配色，只在需要跟随主题时才着色） */
  private noTint(): number[] {
    return [
      1, 0, 0, 0, 0,
      0, 1, 0, 0, 0,
      0, 0, 1, 0, 0,
      0, 0, 0, 1, 0
    ];
  }

  /** 工具条图标着色：实色（深色 #F1F4FA / 浅色 #101318），alpha 固定 1，透明度交给 opacity */
  private toolbarIconTint(): number[] {
    // = 工作模式 chipIconColor()：#F1F4FA / #101318（实色，alpha 交给 opacity）
    const r: number = this.isDark ? 241 : 16;
    const g: number = this.isDark ? 244 : 19;
    const b: number = this.isDark ? 250 : 24;
    // 注意：ArkUI colorFilter 的 4×5 矩阵末列是 0~1 归一化值（不是 0~255），
    // 之前直接传 241/244/250 会被钳成 1 → 图标恒为纯白（浅色模式下看不见，这就是根因）
    return [
      0, 0, 0, 0, r / 255,
      0, 0, 0, 0, g / 255,
      0, 0, 0, 0, b / 255,
      0, 0, 0, 1, 0
    ];
  }

  /** 图标按 navIcon 色（深色近白 / 浅色近墨）着色 */
  private navIconTint(): number[] {
    const rgba: number[] = this.rgbaOf(this.navIconColor());
    // 末列必须归一化到 0~1（传 0~255 会被钳成白色）
    return [
      0, 0, 0, 0, rgba[0] / 255,
      0, 0, 0, 0, rgba[1] / 255,
      0, 0, 0, 0, rgba[2] / 255,
      0, 0, 0, rgba[3], 0
    ];
  }

  private rgbaOf(color: string): number[] {
    const match: RegExpMatchArray | null = color.match(/[\d.]+/g);
    if (match === null || match.length < 3) {
      return [255, 255, 255, 1];
    }
    const alpha: number = match.length > 3 ? Number(match[3]) : 1;
    return [Number(match[0]), Number(match[1]), Number(match[2]), alpha];
  }

  /**
   * 已选附件（与工作模式对话页输入框逐个对齐）：
   *   · 图片 → 52×52 缩略图卡
   *   · 文件 → 整条附件卡（内置 ficon 图标 + 文件名 + 类型/大小 + 右上角 ×）
   *   · 横向排列可左右滑动，第二张露出一部分
   */
  @Builder
  attachmentRow() {
    List({ space: 10 }) {
      ForEach(this.pickedAttachments, (attachment: PickedAttachment) => {
        ListItem() {
          if (this.isImageAttachment(attachment.name)) {
            Stack({ alignContent: Alignment.TopEnd }) {
              Image(attachment.uri)
                .width(52)
                .height(52)
                .borderRadius(10)
                .objectFit(ImageFit.Cover)
                .backgroundColor(this.isDark ? 'rgba(255,255,255,0.06)' : 'rgba(16,19,24,0.04)')
              Stack() {
                Text('×')
                  .fontSize(11)
                  .fontWeight(FontWeight.Bold)
                  .fontColor('#FFFFFF')
              }
              .width(18)
              .height(18)
              .borderRadius(9)
              .backgroundColor('rgba(0,0,0,0.62)')
              .alignContent(Alignment.Center)
              .margin({ top: 2, right: 2 })
              .onClick(() => {
                this.removePickedImage(attachment.uri);
              })
            }
          } else {
            ComposerFileCard({
              name: attachment.name,
              uri: attachment.uri,
              isDark: this.isDark,
              onRemove: () => {
                this.removePickedImage(attachment.uri);
              }
            })
          }
        }
      }, (attachment: PickedAttachment) => attachment.uri)
    }
    .width('100%')
    .height(68)
    .padding({ left: 2, right: 2, top: 4, bottom: 2 })
    .listDirection(Axis.Horizontal)
    .alignListItem(ListItemAlign.Center)
    .scrollBar(BarState.Off)
    .edgeEffect(EdgeEffect.Spring)
    .margin({ bottom: 10 })
  }

  private togglePick(label: string, multi: boolean): void {
    if (!multi) {
      this.picked = this.picked.indexOf(label) >= 0 ? [] : [label];
      return;
    }
    const index: number = this.picked.indexOf(label);
    const next: string[] = this.picked.slice();
    if (index >= 0) {
      next.splice(index, 1);
    } else {
      next.push(label);
    }
    this.picked = next;
  }

  /**
   * 点头像不再进二级页：写待打开的角色 id 后返回 Bot 首页，
   * 由首页弹出与 Chief 卡完全相同的底部弹窗（内容一致）。
   */
  private openIdentity(): void {
    const chat: BotChat | null = this.chat();
    if (chat === null || chat.room) {
      return;
    }
    this.openRoleSheet(chat.id);
  }

  // ==================== 组件 ====================

  /**
   * BotFace（对齐 iOS §8.6 + 首页/我的 Bot）：有主机图 → 渲染图；主 Bot 无图 → 鲸鱼标记
   * （深色切白色变体）；其余 → 首字（BotBlue on BotLavenderSoft）。圆角 size/3。
   */
  @Builder
  botFace(chat: BotChat, size: number) {
    if (this.hasLiveMark(chat)) {
      // 动态头像：引擎就绪前显示主机平面图，就绪后转身 / 眨眼 / 干活；
      // 不套裁剪容器（画布要向四周多出 MARGIN 溢出气泡）
      LiveMarkView({
        shape: chat.shape ?? '',
        color: chat.color ?? 'gray',
        markSize: size,
        state: this.markStateFor(chat),
        live: true,
        image: this.imageOf(chat),
        seedKey: chat.id
      })
        .width(size)
        .height(size)
        .flexShrink(0)
        // 对话里的头像也能点：打开与 Chief 卡相同的角色弹窗（群聊不响应）
        .onClick(() => {
          this.openRoleFor(chat);
        })
    } else {
      Stack({ alignContent: Alignment.Center }) {
        if (this.hasImage(chat)) {
          Image(this.imageOf(chat))
            .width(size)
            .height(size)
            .objectFit(ImageFit.Cover)
            .draggable(false)
        } else if (this.isMainBot(chat)) {
          // 与首页一致：不铺方形底，鲸鱼放大
          Image($r('app.media.dsh_whale'))
            .width(size * 0.82)
            .height(size * 0.82)
            .objectFit(ImageFit.Contain)
        } else {
          Text(this.firstChar(chat))
            .fontSize(size * 0.56)
            .fontWeight(FontWeight.Bold)
            .fontColor(this.botBlue())
        }
      }
      .width(size)
      .height(size)
      .borderRadius(size / 3)
      // 对齐 iOS BotFace：头像本体不铺底板（主 Bot 是鲸鱼、其余是首字，均为透明底）
      .clip(true)
      .flexShrink(0)
      // 对话里的头像也能点：打开与 Chief 卡相同的角色弹窗（群聊不响应）
      .onClick(() => {
        this.openRoleFor(chat);
      })
    }
  }

  /** 点某个 Bot 的头像：就地弹出与首页 Chief 卡同一个角色弹窗（不离开对话页） */
  private openRoleFor(chat: BotChat): void {
    if (chat.room) {
      return;
    }
    this.openRoleSheet(chat.id);
  }

  private openRoleSheet(id: string): void {
    if (id.length === 0) {
      return;
    }
    this.roleBotId = id;
    // sheet 内容只构建一次，目标 Bot 走 AppStorage 才能跟着切换
    AppStorage.setOrCreate<string>('botSheetTargetId', id);
    BotStore.get().openRole(id);
    this.roleSheetOpen = true;
  }

  /** 顶栏身份头像：群聊走成员拼贴（§8.6），私聊走 BotFace */
  @Builder
  identityFace(chat: BotChat, faceSize: number = 36) {
    if (chat.room) {
      BotGroupAvatar({
        chatId: chat.id,
        chats: this.state.chats,
        mainBotId: this.state.mainBotId ?? '',
        faceSize: faceSize,
        isDark: this.isDark
      })
    } else {
      this.botFace(chat, faceSize)
    }
  }

  private subtitleText(chat: BotChat | null): string {
    if (chat === null) {
      return '';
    }
    if (chat.room) {
      return '群聊';
    }
    return chat.role.length > 0 ? chat.role : '随时为你效劳';
  }

  /** 顶栏内容（交给原生标题栏承载：滚动时系统渐变模糊 + 沉浸光感材质） */
  @Builder
  nativeTitleBar() {
    // 三件套：左返回、中间身份（透明头像在上，名字+描述包在沉浸光感椭圆里，整条标题栏水平居中）、右更多
    Stack({ alignContent: Alignment.Center }) {
      // 中间：整条标题栏的正中；点击打开角色资料
      Column({ space: 0 }) {
        if (this.chat() !== null) {
          // 头像本体透明底（不要参考图里那种白色圆形底板）；点头像也能打开角色弹窗
          Column() {
            this.identityFace(this.chat() as BotChat, 52)
          }
          // 头像必须显示在名字胶囊上方（z 序高于胶囊），不被椭圆压住
          .zIndex(1)
          .onClick(() => {
            this.openIdentity();
          })
        }
        // 只有文字部分用沉浸光感椭圆包裹；点文字椭圆任意位置打开角色弹窗
        Column() {
          HdsGlassSurface({ radiusRatio: 0.5 }) {
            Column({ space: 1 }) {
              Text(this.chat() !== null ? (this.chat() as BotChat).name : '聊天')
                .fontSize(13.5)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.ink())
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .textAlign(TextAlign.Center)
                .constraintSize({ maxWidth: 180 })
            }
            .padding({ left: 20, right: 20, top: 6, bottom: 6 })
            .alignItems(HorizontalAlign.Center)
            .onClick(() => {
              this.openIdentity();
            })
          }
        }
        // 头像框内鲸鱼四周有透明留白（鲸鱼只占头像框 82%）：只轻微上提，留出一点间距
        .offset({ x: 0, y: 0 })
      }
      .constraintSize({ maxWidth: 240 })
      .alignItems(HorizontalAlign.Center)
      // 与返回/更多按钮顶部大致齐平后再下移一点（用户要求头像再往下一点）
      .offset({ x: 0, y: -(TITLE_BAR_HEIGHT - 56) / 2 + (52 - 40) / 2 + 6 })
      .onClick(() => {
        this.openIdentity();
      })

      // 左右操作钮叠在身份之上，避免被中间内容挤压
      Row() {
        // 与工作模式会话页同一尺寸：内嵌标题栏里按 40 给（渲染约 45vp，与系统返回键同视觉大小）
        NavBackButton({
          isDark: this.isDark,
          diameter: HEADER_BTN_SIZE,
          onBack: () => {
            BotStore.get().closeChat();
            this.pageStack.pop();
          }
        })
          .id('bot-chat-back')
        Blank()
        // 更多：与工作模式「⋯」完全同一套 —— HdsGlassSurface 沉浸光感背板 +
        // 系统 more 符号 + 透明底 + 关掉按压缩放。
        HdsGlassSurface() {
          Button({ type: ButtonType.Circle }) {
            SymbolGlyph($r('sys.symbol.more'))
              .fontSize(HEADER_BTN_SIZE * 0.45)
              .fontColor([this.navIconColor()])
              .fontWeight(FontWeight.Medium)
          }
          .id('bot-chat-more')
          .width(HEADER_BTN_SIZE)
          .height(HEADER_BTN_SIZE)
          .backgroundColor(Color.Transparent)
          .stateEffect(false)
          .accessibilityText('更多')
          .onClick(() => {
            this.moreOpen = !this.moreOpen;
          })
          .bindMenu(this.moreOpen, this.moreMenu(), {
            placement: Placement.BottomRight,
            offset: { x: 0, y: 4 },
            onDisappear: () => {
              this.moreOpen = false;
            }
          })
        }
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
      // 身份块整体加高后 Stack 是居中的；返回/更多按钮要回到原来的视觉高度（56 高标题栏时代）
      // 这里反向偏移 (TITLE_BAR_HEIGHT - 56) / 2，按钮不再跟着变大后的标题栏下沉
      .offset({ x: 0, y: -(TITLE_BAR_HEIGHT - 56) / 2 })
    }
    .width('100%')
    // avoidLayoutSafeArea=true：标题栏从屏幕顶开始，这里手动让出状态栏高度，椭圆才不会被时间/信号压住
    .height(this.topInset() + TITLE_BAR_HEIGHT)
    .padding({ left: DOCK_SIDE, right: DOCK_SIDE, top: this.topInset() })
    // 上滑收起（对齐工作模式）：淡出 + 上移，并让出点击，避免挡住正文
    .opacity(this.chromeTopHidden ? 0 : 1)
    .translate({ y: this.chromeTopHidden ? -14 : 0 })
    .hitTestBehavior(this.chromeTopHidden ? HitTestMode.None : HitTestMode.Default)
    .animation({ duration: 110, curve: Curve.EaseOut })
  }

  @Builder
  moreMenu() {
    Menu() {
      MenuItem({ content: '重新同步' })
        .onClick(() => {
          BotStore.get().refreshAll();
        })
      MenuItem({ content: '查看角色资料' })
        .onClick(() => {
          this.openIdentity();
        })
      MenuItem({ content: '加载更早消息' })
        .onClick(() => {
          BotStore.get().loadEarlier();
        })
    }
  }

  /** 时间线顶部：加载更早消息（§4.2） */
  @Builder
  earlierRow() {
    Row() {
      Text(this.state.historyLoading ? '正在读取更早消息…' : '加载更早消息')
        .fontSize(12.5)
        .fontColor(this.subColor())
    }
    .width('100%')
    .height(36)
    .justifyContent(FlexAlign.Center)
    .opacity(this.state.historyLoading ? 0.5 : 1)
    .onClick(() => {
      if (!this.state.historyLoading && this.state.hasEarlier) {
        BotStore.get().loadEarlier();
      }
    })
  }

  /** §4.3(7) 活动行：居中「已创建 / 已发消息给」+ 头像 18 + 名字 */
  @Builder
  activityRow(message: BotChatMessage) {
    Row({ space: 6 }) {
      Text(message.activity === 'bot-created' ? '已创建' : '已发消息给')
        .fontSize(12)
        .fontColor(this.subColor())
      if (this.faceChat(message) !== null) {
        this.botFace(this.faceChat(message) as BotChat, 18)
      }
      Text(message.name)
        .fontSize(12)
        .fontColor(this.subColor())
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .width('100%')
    .justifyContent(FlexAlign.Center)
  }

  /** §4.3(9) 已回答问答卡：字母徽标 + 选项 */
  @Builder
  answeredCard(message: BotChatMessage) {
    Column({ space: 10 }) {
      ForEach(message.questionAnswers, (answer: BotQuestionAnswer) => {
        Column({ space: 8 }) {
          Text(answer.question)
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.subColor())
            .width('100%')
          Row({ space: 10 }) {
            ForEach(answer.choices, (choice: BotAnswerChoice, index: number) => {
              Row({ space: 8 }) {
                Text(choice.letter !== undefined && choice.letter.length > 0
                  ? choice.letter
                  : String.fromCharCode(65 + index))
                  .fontSize(13)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(this.botBlue())
                  .padding({ left: 8, right: 8, top: 5, bottom: 5 })
                  .backgroundColor(this.isDark ? 'rgba(161,191,246,0.12)' : 'rgba(46,107,230,0.12)')
                  .borderRadius(7)
                Text(choice.label)
                  .fontSize(16)
                  .fontColor(this.ink())
                  .layoutWeight(1)
              }
              .alignItems(VerticalAlign.Center)
            })
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
      })
    }
    .width('100%')
    .constraintSize({ maxWidth: 360 })
    .padding({ left: 16, right: 12, top: 16, bottom: 16 })
    .backgroundColor(this.cardColor())
    .borderRadius(20)
    .border({ width: 1, color: this.lineColor() })
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  messageRow(message: BotChatMessage) {
    Column({ space: 4 }) {
      if (this.showSpeaker(message)) {
        Text(message.name)
          .fontSize(12)
          .fontColor(this.subColor())
          .margin({ left: DOCK_SIDE + BUBBLE_PAD_H })
          .width('100%')
      }
      if (this.isActivity(message)) {
        this.activityRow(message)
      } else if (message.kind === 'answer' && message.questionAnswers.length > 0) {
        Row() {
          // 提问/回答卡片左侧不显示头像（与普通回复卡片保持一致）
          // 已结束的提问卡：宽度与回复卡片一致（展开中的提问卡宽度不变）
          Column() {
            this.answeredCard(message)
          }
          .width(this.replyCardWidth())
          .alignItems(HorizontalAlign.Start)
          Blank()
        }
        .width('100%')
        .padding({ left: DOCK_SIDE, right: DOCK_SIDE })
        .alignItems(VerticalAlign.Top)
      } else if (message.kind === 'view') {
        // view 消息是「摘要视图」正文：内容同样是 Markdown，必须走同一个渲染器，
        // 否则里面的文件会退化成一段不可点的纯文字。
        Column() {
          MarkdownBodyView({
            text: message.text,
            fontSize: 14,
            resolveImage: (src: string): string => this.resolveBotImage(src),
            imageRevision: this.imageRevision,
            // Bot 模式：长按正文直接选中文字复制（Body 上没有别的手势抢占）
            selectable: true,
            // Bot 模式气泡正文两端对齐（工作模式保持左对齐）
            justifyText: true,
            onImageTap: (src: string) => {
              if (src.length > 0) {
                this.openImagePreview(src);
              }
            },
            linkTapEnabled: true,
            onLinkTap: (text: string, href: string) => {
              this.onMarkdownFileLink(text, href);
            }
          })
        }
        .width('100%')
        .padding({ left: DOCK_SIDE, right: DOCK_SIDE, top: 4, bottom: MESSAGE_ROW_GAP })
        .alignItems(HorizontalAlign.Start)
      } else if (message.kind === 'event' || message.kind === 'divider' || message.kind === 'closed') {
        Text(message.text.length > 0 ? message.text : '协作动态')
          .fontSize(12)
          .fontColor(this.subColor())
          .width('100%')
          .textAlign(TextAlign.Center)
          .padding({ left: DOCK_SIDE, right: DOCK_SIDE })
      } else {
        Row() {
          if (this.isMine(message)) {
            Blank()
          }
          Column({ space: 6 }) {
            // 回复卡片：只放正文 + 底部操作/时间；图片与文件卡放到卡片外面
            // 没有正文（只有图片/文件）的回复不渲染空卡片，避免出现「只有时间的独立卡片」
            if (message.text.length > 0) {
            Column({ space: 6 }) {
            if (this.isMine(message)) {
              Text(message.text)
                .fontSize(this.contentSize())
                .lineHeight(this.contentSize() * 1.45)
                .fontColor(this.ink())
                .textAlign(TextAlign.Start)
                .constraintSize({ maxWidth: this.bubbleMaxWidth() - 2 * BUBBLE_PAD_H })
            } else if (message.text.length > 0) {
              // Markdown 正文：内部各块是 width 100%，必须给容器一个确定宽度，
              // 否则百分比会按最大约束先算再被外层裁剪（文字左右被切掉）
              Column() {
                // 正文里的 ![](/__bot_image__/...) 直接渲染成图片并支持点开大图（与工作模式一致）
                MarkdownBodyView({
                  text: message.text,
                  fontSize: this.contentSize(),
                  resolveImage: (src: string): string => this.resolveBotImage(src),
                  imageRevision: this.imageRevision,
                  // Bot 模式：长按正文直接选中文字复制
                  selectable: true,
                  // Bot 模式气泡正文两端对齐
                  justifyText: true,
                  onImageTap: (src: string) => {
                    if (src.length > 0) {
                      this.openImagePreview(src);
                    }
                  },
                  // 正文里的文件路径（蓝色下划线）点了直接走文件预览：图片 / 文本 / PDF 弹窗，其它文档交给系统预览
                  linkTapEnabled: true,
                  onLinkTap: (text: string, href: string) => {
                    this.onMarkdownFileLink(text, href);
                  }
                })
              }
              .width(this.replyCardWidth() - 2 * BUBBLE_PAD_H)
            }
            // 页脚（对齐工作模式）：助手回复 = 复制 / 引用 / 时间；用户气泡 = 时间 / 复制（复制在时间右边）。
            if (!this.isStreaming(message)
              && (this.timeLabel(message).length > 0 || this.deliveryLabel(message).length > 0
                || this.canCopyMessage(message))) {
              Row({ space: 7 }) {
                if (!this.isMine(message) && this.canCopyMessage(message)) {
                  // 读取这条 Agent 回复（再点暂停/继续）；用户自己发的消息没有喇叭，只保留复制
                  Row() {
                    Image(this.speechActiveId === ('bot-' + message.id) && !this.speechPaused
                      ? $r('app.media.speech_pause') : $r('app.media.speech_speaker'))
                      .width(16)
                      .height(16)
                      .objectFit(ImageFit.Contain)
                      .opacity(this.speechActiveId === ('bot-' + message.id) ? 0.82 : 0.45)
                  }
                  .width(26)
                  .height(26)
                  .justifyContent(FlexAlign.Center)
                  .alignItems(VerticalAlign.Center)
                  .onClick(() => {
                    SpeechOutput.get().toggle('bot-' + message.id, [message.text],
                      getContext(this) as common.UIAbilityContext).catch(() => {
                    });
                  })
                  Row() {
                    Image($r('app.media.copy_gray'))
                      .width(14)
                      .height(14)
                      .objectFit(ImageFit.Contain)
                      .opacity(0.45)
                  }
                  .width(26)
                  .height(26)
                  .justifyContent(FlexAlign.Center)
                  .alignItems(VerticalAlign.Center)
                  .onClick(() => {
                    this.copyMessageText(message);
                  })
                }
                if (!this.isMine(message) && this.canQuoteMessage(message)) {
                  Row() {
                    Image($r('app.media.quote_bubble'))
                      .width(20)
                      .height(20)
                      .objectFit(ImageFit.Contain)
                      .opacity(0.45)
                  }
                  .width(22)
                  .height(30)
                  .justifyContent(FlexAlign.Center)
                  .alignItems(VerticalAlign.Center)
                  .onClick(() => {
                    this.quoteMessageText(message);
                  })
                }
                // 卡片下面不显示时间（保持卡片干净）：只保留复制/引用等操作
                // 卡片底部显示这条回复的时间（发送的消息不显示时间）
                if (!this.isMine(message) && this.timeLabel(message).length > 0) {
                  Text(this.timeLabel(message))
                    .fontSize(11)
                    .fontColor(this.subColor())
                }
                if (this.deliveryLabel(message).length > 0) {
                  Text(this.deliveryLabel(message))
                    .fontSize(11)
                    .fontColor(this.subColor())
                }

              }
              // 操作按钮行紧贴卡片
              .margin({ top: 2 })
              .alignItems(VerticalAlign.Center)
            }

            }
            // 助手回复比输入框略短；发送的消息按文字多少自适应（不超过气泡最大宽）
            .constraintSize({ maxWidth: this.isMine(message) ? this.bubbleMaxWidth() : this.replyCardWidth() })
            // 发送气泡：文字行高会让底部看起来更空，底 padding 比顶部小一点
            .padding(this.isMine(message)
              ? { left: BUBBLE_PAD_H, right: BUBBLE_PAD_H, top: BUBBLE_PAD_V, bottom: BUBBLE_PAD_V - 5 }
              : { left: BUBBLE_PAD_H, right: BUBBLE_PAD_H, top: BUBBLE_PAD_V, bottom: BUBBLE_PAD_V })
            .backgroundColor(this.isMine(message) ? this.userBubble() : this.bubbleColor(message))
            .borderRadius(BUBBLE_RADIUS)
            .alignItems(HorizontalAlign.Start)
            .clip(true)
            }

            if (message.images.length > 0) {
              // 图片区：单图铺满气泡宽（按宽高比自适应高度），多图两列 —— 更接近 iOS 的图片预览
              Flex({ wrap: FlexWrap.Wrap, justifyContent: this.isMine(message) ? FlexAlign.End : FlexAlign.Start }) {
                ForEach(message.images, (image: BotChatImage) => {
                  BotMessageImage({
                    chatId: this.state.selectedChatId ?? '',
                    attachmentId: image.attachmentId,
                    sessionId: image.sessionId,
                    mediaType: image.mediaType,
                    boxWidth: this.imageBoxWidth(image, message.images.length === 1, this.replyCardWidth()),
                    boxHeight: this.imageBoxHeight(image, message.images.length === 1, this.replyCardWidth()),
                    onOpen: (ready: string) => {
                      this.openImagePreview(ready);
                    }
                  })
                    .margin({ right: message.images.length === 1 ? 0 : 6, bottom: 6 })
                }, (image: BotChatImage) => image.sessionId + ':' + image.attachmentId)
              }
            }
            if (this.mentionedMdFiles(message).length > 0) {
              // Bot 模式：正文里提到的 .md 也补一张文件卡（其余类型暂不处理）
              Flex({ wrap: FlexWrap.Wrap, justifyContent: this.isMine(message) ? FlexAlign.End : FlexAlign.Start }) {
                ForEach(this.mentionedMdFiles(message), (file: BotPresentedFile) => {
                  if (!message.files.some((one: BotPresentedFile) => this.fileNameOf(one) === this.fileNameOf(file))) {
                    Column() {
                      this.fileCard(file)
                    }
                    .width('100%')
                    .alignItems(HorizontalAlign.Start)
                    .margin({ bottom: 8 })
                  }
                }, (file: BotPresentedFile) => 'md:' + file.path)
              }
              .width(this.replyCardWidth())
            }
            if (message.files.length > 0) {
              // 图片类交付物直接显示成图片（缩略图，点开是大图）；其余文件仍用文件卡。
              Flex({ wrap: FlexWrap.Wrap, justifyContent: this.isMine(message) ? FlexAlign.End : FlexAlign.Start }) {
                ForEach(message.files, (file: BotPresentedFile) => {
                  if (this.isImageFile(this.fileNameOf(file))) {
                    this.fileImageCard(file, message.files.length === 1, message.sessionId)
                  } else {
                    Column() {
                      this.fileCard(file)
                    }
                    .width('100%')
                    .alignItems(HorizontalAlign.Start)
                    .margin({ bottom: 8 })
                  }
                }, (file: BotPresentedFile) => file.path
                  + (this.isImageFile(this.fileNameOf(file)) ? ':img' : ':file'))
              }
              .width(this.replyCardWidth())
            }
            // 发送的消息：复制按钮在气泡外面、靠右对齐
            if (this.isMine(message) && !this.isStreaming(message) && this.canCopyMessage(message)) {
              Row() {
                Row() {
                  Image($r('app.media.copy_gray'))
                    .width(14)
                    .height(14)
                    .objectFit(ImageFit.Contain)
                    .opacity(0.45)
                }
                .width(26)
                .height(26)
                .justifyContent(FlexAlign.Center)
                .alignItems(VerticalAlign.Center)
                .onClick(() => {
                  this.copyMessageText(message);
                })
              }
              .width('100%')
              .justifyContent(FlexAlign.End)
            }
          }
          .constraintSize({ maxWidth: this.replyCardWidth() })
          .alignItems(this.isMine(message) ? HorizontalAlign.End : HorizontalAlign.Start)
          if (!this.isMine(message)) {
            Blank()
          }
        }
        .width('100%')
        .padding({ left: DOCK_SIDE, right: DOCK_SIDE })
        .alignItems(VerticalAlign.Top)
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .padding({ bottom: MESSAGE_ROW_GAP })
  }

  /** 实时工作行：头像 28 + 文案 + 「· N 秒」 */
  @Builder
  liveWorkRow() {
    Row({ space: MESSAGE_AVATAR_GAP }) {
      if (this.chat() !== null) {
        this.botFace(this.chat() as BotChat, MESSAGE_AVATAR)
      }
      Text(this.liveText() + ' · ' + this.liveSeconds().toString() + ' 秒')
        .fontSize(14)
        .fontColor(this.subColor())
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      Blank()
    }
    .width('100%')
    .padding({ left: DOCK_SIDE, right: DOCK_SIDE })
    .alignItems(VerticalAlign.Center)
  }

  /** §5.1 提问卡：时间线内卡片（BotCard、圆角 20、maxWidth 748） */
  @Builder
  questionCard(interaction: BotInteraction) {
    Column({ space: 12 }) {
      Column({ space: 6 }) {
        Text('助理在等你回答')
          .fontSize(12)
          .fontColor(this.subColor())
          .width('100%')
        Text(interaction.title)
          .fontSize(17)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.ink())
          .width('100%')
        if (interaction.detail.length > 0) {
          Text(interaction.detail)
            .fontSize(15)
            .fontColor(this.subColor())
            .width('100%')
        }
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)

      Flex({ wrap: FlexWrap.Wrap }) {
        ForEach(interaction.options, (option: string, index: number) => {
          Row({ space: 8 }) {
            Text(String.fromCharCode(65 + index))
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.picked.indexOf(option) >= 0 ? '#FFFFFF' : this.botBlue())
              .padding({ left: 8, right: 8, top: 5, bottom: 5 })
              .backgroundColor(this.picked.indexOf(option) >= 0
                ? this.botBlue()
                : (this.isDark ? 'rgba(161,191,246,0.12)' : 'rgba(46,107,230,0.12)'))
              .borderRadius(7)
            Text(option)
              .fontSize(16)
              .fontColor(this.ink())
          }
          .alignItems(VerticalAlign.Center)
          .padding({ right: 8 })
          .margin({ right: 6, bottom: 6 })
          .onClick(() => {
            this.togglePick(option, interaction.multiSelect);
          })
        })
      }
      .width('100%')

      TextArea({ text: this.customAnswer, placeholder: '补充回答（可留空）' })
        .fontSize(15)
        .height(64)
        .fontColor(this.ink())
        .placeholderColor(this.subColor())
        .backgroundColor(this.isDark ? 'rgba(255,255,255,0.06)' : 'rgba(16,19,24,0.04)')
        .borderRadius(12)
        .onChange((value: string) => {
          this.customAnswer = value;
        })

      Button('提交回答')
        .fontSize(16)
        .fontWeight(FontWeight.Medium)
        .fontColor('#FFFFFF')
        .backgroundColor(this.picked.length === 0 && this.customAnswer.trim().length === 0
          ? 'rgba(46,107,230,0.4)' : this.botBlue())
        .borderRadius(14)
        .height(44)
        .width('100%')
        .enabled(this.picked.length > 0 || this.customAnswer.trim().length > 0)
        .onClick(() => {
          const ok: boolean = BotStore.get().answerQuestion(interaction.id, this.picked, this.customAnswer);
          if (ok) {
            this.picked = [];
            this.customAnswer = '';
          }
        })
    }
    .width('100%')
    .padding(16)
    .backgroundColor(this.cardColor())
    .borderRadius(20)
    .border({ width: 1, color: this.lineColor() })
    .margin({ bottom: MESSAGE_ROW_GAP })
    .alignItems(HorizontalAlign.Start)
  }

  /** 审批失败码 → 用户可读提示（对齐 iOS 的错误提示文案） */
  private approvalErrorText(code: string): string {
    const raw: string = code.trim();
    if (raw.indexOf('not-pending') >= 0) {
      return '这条审批已失效或已被处理，请刷新后重试';
    }
    if (raw.indexOf('request-timeout') >= 0) {
      return '提交超时，请重试';
    }
    if (raw.indexOf('ws') >= 0 || raw.indexOf('disconnect') >= 0 || raw.indexOf('offline') >= 0) {
      return '连接已断开，重连后再试';
    }
    if (raw.indexOf('invalid') >= 0) {
      return '审批参数无效，请刷新后重试';
    }
    return raw.length > 0 ? '提交审批失败（' + raw + '）' : '提交审批失败，请重试';
  }

  /** 审批提交后的回执/错误检测：主机接受后审批卡会消失 → 显示「已允许/已拒绝」回执 */
  private checkApprovalResult(): void {
    if (this.approvalBusyId.length === 0) {
      return;
    }
    if ((this.state.selectedChatId ?? '') !== this.approvalChatId) {
      return;
    }
    const pending: BotInteraction | null = this.pendingApproval();
    if (pending === null || pending.id !== this.approvalBusyId) {
      const id: string = this.approvalBusyId;
      this.approvalBusyId = '';
      this.approvalError = '';
      this.approvalDoneOk = this.approvalSentOutcome !== 'rejected';
      this.approvalDoneText = this.approvalDoneOk ? '已允许一次' : '已拒绝';
      if (this.approvalHideTimer >= 0) {
        clearTimeout(this.approvalHideTimer);
      }
      this.approvalHideTimer = setTimeout(() => {
        this.approvalHideTimer = -1;
        this.approvalDoneText = '';
      }, 8000);
      Logger.info('bot approval result id=' + id + ' outcome=' + this.approvalSentOutcome);
      return;
    }
    const err: string = this.state.error ?? '';
    if (err.length > 0 && err !== this.approvalLastError) {
      this.approvalLastError = err;
      this.approvalBusyId = '';
      this.approvalError = this.approvalErrorText(err);
      Logger.warn('bot approval failed: ' + err);
    }
  }

  /** 提交审批决定：置忙、发请求；结果由 checkApprovalResult 从 botState 变化里补 */
  private submitApproval(interaction: BotInteraction, allow: boolean): void {
    if (this.approvalBusyId.length > 0) {
      return;
    }
    this.approvalError = '';
    this.approvalLastError = '';
    this.approvalDetailOpen = false;
    this.approvalChatId = this.state.selectedChatId ?? '';
    this.approvalSentOutcome = allow ? 'allowed-once' : 'rejected';
    const sent: boolean = BotStore.get().answerApproval(interaction.id, allow);
    if (!sent) {
      this.approvalError = '提交失败：请求未发出（连接可能已断开），请稍后重试';
      return;
    }
    this.approvalBusyId = interaction.id;
  }

  /** 审批结果回执（玻璃小条）：已允许一次 / 已拒绝 */
  @Builder
  approvalResultChip() {
    Row({ space: 8 }) {
      Text(this.approvalDoneOk ? '✓' : '✕')
        .fontSize(15)
        .fontWeight(FontWeight.Bold)
        .fontColor(this.approvalDoneOk ? '#34C759' : '#D9413A')
      Text(this.approvalDoneText)
        .fontSize(13)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.subColor())
    }
    .padding({ left: 14, right: 14, top: 9, bottom: 9 })
    .borderRadius(16)
    .backgroundColor(this.isDark ? 'rgba(32,32,36,0.55)' : 'rgba(255,255,255,0.55)')
    .backdropBlur(18)
    .border({
      width: 1,
      color: this.approvalDoneOk ? 'rgba(52,199,89,0.42)' : 'rgba(217,65,58,0.42)'
    })
  }

  /** §5.2 审批卡（沉浸光感玻璃）：等待审批 / 提交中 / 失败提示 / 拒绝 / 允许一次 */
  @Builder
  approvalCard(interaction: BotInteraction) {
    Column({ space: 12 }) {
      // 头部：琥珀色状态点 + 等待审批 + 提交中
      Row({ space: 8 }) {
        Circle().width(8).height(8).fill('#F59C0D')
        Text(this.approvalBusyId.length > 0 ? '提交中…' : '等待审批')
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.isDark ? '#F5B54A' : '#B26B00')
          .layoutWeight(1)
        if (this.approvalBusyId.length > 0) {
          LoadingProgress().width(18).height(18).color('#F59C0D')
        }
      }
      .width('100%')

      Text(interaction.title)
        .fontSize(16)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.ink())
        .maxLines(3)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')

      if (interaction.detail.length > 0) {
        Text(interaction.detail)
          .fontSize(14)
          .fontColor(this.subColor())
          .maxLines(this.approvalDetailOpen ? 14 : 3)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
        if (interaction.detail.length > 80) {
          Text(this.approvalDetailOpen ? '收起详情' : '展开详情')
            .fontSize(12)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.botBlue())
            .onClick(() => {
              this.approvalDetailOpen = !this.approvalDetailOpen;
            })
        }
      }

      if (this.approvalError.length > 0) {
        Row({ space: 6 }) {
          Text('!')
            .fontSize(12)
            .fontWeight(FontWeight.Bold)
            .fontColor('#D9413A')
          Text(this.approvalError)
            .fontSize(12)
            .fontColor('#D9413A')
            .layoutWeight(1)
        }
        .width('100%')
        .padding({ left: 10, right: 10, top: 8, bottom: 8 })
        .borderRadius(12)
        .backgroundColor('rgba(217,65,58,0.10)')
      }

      Row({ space: 10 }) {
        Button('拒绝')
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor('#D9413A')
          .backgroundColor(this.isDark ? 'rgba(255,255,255,0.08)' : 'rgba(16,19,24,0.04)')
          .borderRadius(14)
          .height(44)
          .layoutWeight(1)
          .enabled(this.approvalBusyId.length === 0)
          .opacity(this.approvalBusyId.length > 0 ? 0.5 : 1)
          .onClick(() => {
            this.submitApproval(interaction, false);
          })
        Button('允许一次')
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor('#FFFFFF')
          .backgroundColor(this.botBlue())
          .borderRadius(14)
          .height(44)
          .layoutWeight(1)
          .enabled(this.approvalBusyId.length === 0)
          .opacity(this.approvalBusyId.length > 0 ? 0.5 : 1)
          .onClick(() => {
            this.submitApproval(interaction, true);
          })
      }
      .width('100%')
    }
    .width('100%')
    .padding(16)
    .borderRadius(20)
    // 沉浸光感玻璃：半透明底 + 背景模糊 + 琥珀描边；不再用不透明卡片底
    .backgroundColor(this.isDark ? 'rgba(30,30,34,0.55)' : 'rgba(255,255,255,0.55)')
    .backdropBlur(26)
    .border({ width: 1, color: 'rgba(245,156,13,0.55)' })
    .shadow({
      radius: 18,
      color: this.isDark ? 'rgba(0,0,0,0.35)' : 'rgba(0,0,0,0.10)',
      offsetY: 6
    })
    .margin({ bottom: MESSAGE_ROW_GAP })
    .alignItems(HorizontalAlign.Start)
  }

  // ==================== 输入条（对齐工作模式会话页） ====================

  /** 收起态「+」圆钮块（智感握姿镜像时排到右侧） */
  @Builder
  capsulePlusBlock() {
    // 左「+」：独立圆钮，背板 = 工作模式同款 HdsGlassSurface 玻璃（46 圆）
    Stack({ alignContent: Alignment.Center }) {
      HdsGlassSurface({ radiusRatio: 0.5 }) {
        this.plusButton(CAPSULE_BUTTON_SIZE, false, false)
      }
    }
    .width(CAPSULE_BUTTON_SIZE)
    .height(CAPSULE_BUTTON_SIZE)
  }

  /** 收起态中间输入胶囊块（占位/草稿预览 + 语音触摸层，轻点展开） */
  @Builder
  capsuleMiddleBlock() {
    // 中间：独立输入胶囊（占位/草稿预览 + 语音触摸层，轻点展开），背板同款 HdsGlassSurface 玻璃
    // 不叠描边：玻璃按压形变时刚性描边不跟着形变，会和玻璃边缘分离成「两个胶囊」
    //（对齐工作模式收起态：玻璃自己的边缘就是边界，无额外描边）
    Stack({ alignContent: Alignment.Center }) {
      HdsGlassSurface({ radiusRatio: 0.5 }) {
        Column() {
          this.capsulePlaceholder()
        }
        .width('100%')
        .height(CAPSULE_HEIGHT)
        .padding({ left: 18, right: 18 })
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Start)
      }
    }
    .layoutWeight(1)
    .height(CAPSULE_HEIGHT)
  }

  /**
   * 折叠胶囊（保持原三块布局）：左 [+] 圆钮 / 中间输入胶囊 / 右蓝色主圆钮，互不相连。
   * 背板 = 工作模式同一套 HdsGlassSurface 沉浸玻璃：applyShadow 已关 + 四边渲染外扩 16vp，
   * 无直角伪影、流光/按压形变与工作模式一致（旧的 nativeGlassBackplate/sheetGlassBackplate 弃用）。
   * 展开态：折叠胶囊整个卸载，玻璃弹窗（bindPopup + systemMaterial）坐到原胶囊位。
   */
  @Builder
  composerCapsule() {
    if (this.inputSheetOpen) {
      // 展开态：折叠胶囊整个卸载（对齐工作模式：展开卡替换胶囊位，原输入条不再显示）。
      // 弹窗锚点 = 1×1 透明节点：胶囊卸载后锚点常驻、dock 塌缩到锚点高度，
      // 弹窗卡正好坐到原胶囊位（dock 底、紧贴键盘上沿）。systemMaterial 让系统
      // 直接画弹窗玻璃（圆角矩形 + 光随指动，浅色赋色暗一档保证卡边界可见）——
      // 悬浮 TabBar 材质只会渲染胶囊形（半径=高度一半），卡片一高就成椭圆，不能复用。
      Column()
        .width(1)
        .height(1)
        .opacity(0.01)
        .bindPopup(true, {
          builder: this.expandedInputContent(),
          placement: Placement.Top,
          targetSpace: 0,
          enableArrow: false,
          autoCancel: false,
          mask: false,
          focusable: true,
          showInSubWindow: false,
          radius: 24,
          // 玻璃底、圆角、投影与沉浸光感（按压缩放 + 光随指动）全由 systemMaterial 出：
          // 与半模态同一套 THICK 材质，仅浅色赋色暗一档（composerPopupMaterial），卡在浅色页面上才看得清边界
          systemMaterial: composerPopupMaterial(this.isDark),
          onStateChange: (event) => {
            if (!event.isVisible) {
              this.inputSheetOpen = false;
            }
          }
        })
    } else {
      // 收起态：整条一个胶囊（对齐工作模式布局）——「+」和主圆钮都放进胶囊里，
      // 中间是占位/草稿预览文字；玻璃/沉浸光感由这一整条 HdsGlassSurface 出。
      // 智感握姿：左手握持时整行镜像（主圆钮挪到左、「+」挪到右），高频钮始终在拇指可达侧。
      HdsGlassSurface({ radiusRatio: 0.5 }) {
        Row({ space: 6 }) {
          if (this.gripMirror()) {
            this.composerPrimaryButton(34, true)
            Column() {
              this.capsulePlaceholder()
            }
            .layoutWeight(1)
            .height(CAPSULE_HEIGHT)
            .justifyContent(FlexAlign.Center)
            this.plusButton(36, false, false)
          } else {
            this.plusButton(36, false, false)
            Column() {
              this.capsulePlaceholder()
            }
            .layoutWeight(1)
            .height(CAPSULE_HEIGHT)
            .justifyContent(FlexAlign.Center)
            this.composerPrimaryButton(34, true)
          }
        }
        .width('100%')
        .height(CAPSULE_HEIGHT)
        .padding({ left: 8, right: 8 })
        .alignItems(VerticalAlign.Center)
      }
    }
  }

  /** 中间胶囊宽度：整行宽度 - 左右两个圆钮 - 两个 8vp 间距 */
  private capsulePillWidth(): number {
    const rowW: number = this.pageW - 2 * (DOCK_SIDE + this.wideInset());
    return rowW - 2 * CAPSULE_BUTTON_SIZE - 16;
  }

  /** 折叠胶囊的草稿预览：多行压成一行（收起后仍能看到草稿） */
  private capsulePreviewText(): string {
    return this.draft.split(String.fromCharCode(10)).join(' ').trim();
  }

  /** 折叠胶囊文案：有草稿显示草稿，否则占位符 */
  private capsuleBodyText(): string {
    const preview: string = this.capsulePreviewText();
    return preview.length > 0 ? preview : this.placeholderText();
  }

  /**
   * 原生沉浸光感背板（与工作模式 ConversationPage.hdsGlassBackplate 完全同一套）：
   * 系统材质只在「底部悬浮 TabBar」合法作用域渲染，所以借 HdsTabs 的悬浮 Bar 出材质，
   * 尺寸全部用显式 w/h 传进去（不做二次测量），圆角按高度裁 —— 这样四角不会错位出残影。
   */
  @Builder
  nativeGlassBackplate(w: number, h: number, radius: number) {
    HdsTabs({ barPosition: BarPosition.End, index: 0 }) {
      TabContent() {
        Column().width(1).height(1).opacity(0).hitTestBehavior(HitTestMode.None)
      }
      .tabBar(this.emptyTabItem())
    }
    .barMode(BarMode.Fixed)
    .scrollable(false)
    .vertical(false)
    .barOverlap(true)
    .barFloatingStyle({
      adaptToHandedness: false,
      barSideMargin: 0,
      barBottomMargin: 0,
      barWidth: { smallWidth: w, mediumWidth: w, largeWidth: w },
      systemMaterialEffect: {
        materialType: hdsMaterial.MaterialType.IMMERSIVE,
        materialLevel: currentGlassMaterialLevel()
      }
    })
    .barHeight(h)
    .width(w)
    .height(h)
    // TabBar 自带一层不透明底色：清掉，否则圆角外会露出直角深色块
    .barBackgroundColor('#00000000')
    .borderRadius(radius)
    .clip(true)
    .hitTestBehavior(HitTestMode.None)
    .focusable(false)
    .enabled(false)
  }

  /**
   * 半模态同款材质背板：与输入半模态（bindSheet systemMaterial）完全同一套 uiMaterial 沉浸材质
   * （THICK + materialColor + colorInvert + applyShadow，见 SheetMaterial.sheetLookMaterial）。
   * 借普通 Tabs 的底部悬浮 Bar 出材质（悬浮 TabBar 是合法作用域）；几何与 nativeGlassBackplate
   * 一致 —— 显式 w/h/radius 传进去，不二次测量，位置大小不变，只换材质。
   * 设备不支持沉浸材质时退回半模态同款实色底（sheetFallbackColor）。
   */
  @Builder
  sheetGlassBackplate(w: number, h: number, radius: number) {
    Tabs({ barPosition: BarPosition.End, index: 0 }) {
      TabContent() {
        Column().width(1).height(1).opacity(0).hitTestBehavior(HitTestMode.None)
      }
      .tabBar(this.emptyTabItem())
    }
    .barMode(BarMode.Fixed)
    .scrollable(false)
    .vertical(false)
    .barOverlap(true)
    .barFloatingStyle({
      adaptToHandedness: false,
      barSideMargin: 0,
      barBottomMargin: 0,
      barWidth: { smallBarWidth: w, mediumBarWidth: w, largeBarWidth: w },
      systemMaterial: sheetLookMaterial(this.isDark)
    })
    .barHeight(h)
    .width(w)
    .height(h)
    // 不支持沉浸材质的设备：退回半模态同款实色底；支持时清掉 TabBar 自带底色，否则圆角外露直角色块
    .barBackgroundColor(immersiveSheetSupported() ? '#00000000' : sheetFallbackColor(this.isDark))
    .borderRadius(radius)
    .clip(true)
    // 材质节点要收到触摸才会触发光感交互（流光跟随/按压形变）；
    // Default 只参与命中不拦内容层点击，与 HdsGlassSurface 同一套
    .hitTestBehavior(HitTestMode.Default)
    .focusable(false)
  }

  @Builder
  emptyTabItem() {
    Column().width(1).height(1).opacity(0).hitTestBehavior(HitTestMode.None)
  }


  /** 折叠胶囊里的占位文字区：文字态显示草稿预览/占位符，轻点打开输入半模态；语音态按住说话 */
  @Builder
  capsulePlaceholder() {
    Stack({ alignContent: Alignment.Start }) {
      Text(this.voiceRecording ? this.voiceStatus
        : (this.voiceInputEnabled && this.voiceMode ? '按住说话' : this.capsuleBodyText()))
        .fontSize(this.voiceRecording ? 13 : 15)
        .fontColor(this.voiceCancelArmed ? '#D9413A'
          : (this.capsulePreviewText().length > 0
            ? (this.isDark ? 'rgba(241,244,250,0.86)' : 'rgba(16,19,24,0.78)')
            : (this.isDark ? 'rgba(241,244,250,0.42)' : 'rgba(16,19,24,0.34)')))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')
      if (this.voiceInputEnabled) {
        Column()
          .width('100%')
          .height('100%')
          .backgroundColor('#00000000')
          .onTouch((event: TouchEvent) => this.onVoiceTouch(event))
      }
    }
    .width('100%')
    .height(36)
    .onClick(() => {
      if (this.voiceHoldConsumed) {
        this.voiceHoldConsumed = false;
        return;
      }
      if (this.voiceRecording) {
        return;
      }
      if (this.voiceMode) {
        this.toggleVoiceMode();
        return;
      }
      this.focusComposer();
    })
  }

  /**
     * 展开输入弹窗内容：附件行 + 文本域（语音态切「按住说话」）
     * + 底部工具条（相册/文件图标 + 发送圆钮，与工作模式同一套）。
     * 玻璃底、圆角、投影与沉浸光感全由 bindPopup 的 systemMaterial 出，
     * 内容层只管布局；宽度与折叠胶囊同宽（pageW 算出，无需测量）。
     */
  @Builder
  expandedInputContent() {
    Column() {
      this.voicePendingRow()
      if (this.pickedAttachments.length > 0) {
        Column() {
          this.attachmentRow()
        }
        .margin({ bottom: 8 })
      }
      // 引用卡片：与工作模式 quoteCard 同一套样式（灰底圆角 + 引文 + 右上角 ×）
      if (this.quotePreview.length > 0) {
        Row() {
          // 与工作模式引用卡片一致：只放一对引号，颜色跟引文文字一致
          Image($r('app.media.quote_marks'))
            .width(16)
            .height(16)
            .objectFit(ImageFit.Contain)
            .colorFilter(this.iconTint(this.isDark ? '#F1F4FA' : '#101318'))
            .margin({ right: 6, top: 2 })
          Text(this.quotePreview)
            .fontSize(15)
            .lineHeight(21)
            .fontColor(this.isDark ? 'rgba(241,244,250,0.92)' : 'rgba(16,19,24,0.9)')
            .maxLines(3)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
          Stack() {
            Text('×')
              .fontSize(12)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.isDark ? 'rgba(0,0,0,0.75)' : 'rgba(255,255,255,0.95)')
          }
          .width(20)
          .height(20)
          .borderRadius(10)
          .backgroundColor(this.isDark ? 'rgba(255,255,255,0.92)' : 'rgba(16,19,24,0.72)')
          .alignContent(Alignment.Center)
          .margin({ left: 8 })
          .onClick(() => {
            this.quotePreview = '';
            this.quoteRawText = '';
          })
        }
        .width('100%')
        .padding({ left: 14, right: 10, top: 10, bottom: 10 })
        .borderRadius(14)
        .backgroundColor(this.isDark ? 'rgba(255,255,255,0.10)' : 'rgba(16,19,24,0.05)')
        .alignItems(VerticalAlign.Top)
        .margin({ bottom: 8 })
      }
      // 语音模式：原地切成「按住说话」（与工作模式一致：不显示键盘输入，改为长按录音面）
      if (this.voiceMode && this.voiceInputEnabled) {
        Stack({ alignContent: Alignment.Start }) {
          Text(this.voiceRecording ? this.voiceStatus : '按住说话')
            .fontSize(this.voiceRecording ? 14 : 16)
            .fontColor(this.voiceCancelArmed ? '#D9413A' : this.subColor())
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
          Column()
            .width('100%')
            .height('100%')
            .backgroundColor('#00000000')
            .onTouch((event: TouchEvent) => this.onVoiceTouch(event))
        }
        .width('100%')
        .height(38)
      } else {
      TextArea({ text: this.draft, placeholder: this.placeholderText() })
        .id('bot-chat-draft')
        // 与工作模式 .composer-input 完全一致：14vp / 字重 350 / 行高 20
        .fontSize(14)
        .fontWeight(350)
        .lineHeight(20)
        .fontColor(this.ink())
        .placeholderColor(this.isDark ? 'rgba(241,244,250,0.42)' : 'rgba(16,19,24,0.34)')
        .placeholderFont({ size: 14, weight: 350 })
        .backgroundColor(Color.Transparent)
        .padding({ left: 0, right: 0, top: 4, bottom: 4 })
        // 展开态书写区高度 76；多行最多长到 168
        .constraintSize({ minHeight: 76, maxHeight: 168 })
        .borderRadius(0)
        .onChange((value: string) => {
          this.draft = value;
        })
      }

      // 底部工具条：把「+」弹窗里的相册/文件直接摊成一排图标按钮（同工作模式展开态工具条），
      // 右侧主圆钮（34 圆，与 chip 行高一致——玻璃背板按内容实测裁形，36 会被 34 行高钳成 36×34 椭圆）：有草稿/附件 → 发送箭头；
      // 否则开了语音 → 麦克风/键盘切换（始终占据这个蓝色圆钮的位置，不会左右跳）。
      Row({ space: 2 }) {
        this.attachToolButton($r('app.media.menu_image'), '相册图片', () => {
          this.pickAttachmentImages();
        })
        this.attachToolButton($r('app.media.menu_external_file'), '文件', () => {
          this.pickAttachmentFiles();
        })
        Blank()
        // 展开态右下角主钮：黑白底（设计要求），不走玻璃光感
        this.composerPrimaryButton(SEND_EXPANDED_SIZE, false)
      }
      .width('100%')
      .height(34)
      .margin({ top: 8 })
      .alignItems(VerticalAlign.Center)
    }
    .width(this.pageW - 2 * (DOCK_SIDE + this.wideInset()))
    // 与工作模式展开卡同一套内边距（14/14/12/12），工具条第一个图标才能和对方对齐
    .padding({ left: 14, right: 14, top: 12, bottom: 12 })
    .alignItems(HorizontalAlign.Start)
    // 实测卡高回写：列表底部留白跟着让（消息停在卡上沿，不钻到卡后面）
    .onAreaChange((_old: Area, next: Area) => {
      const nh: number = Number(next.height);
      if (nh > 0 && Math.abs(nh - this.expandedCardH) >= 1) {
        this.expandedCardH = nh;
      }
    })
  }

  /**
    * 输入条主圆钮（与工作模式 primaryButton 同一套位置/尺寸/三态）：
    *   可发送 → 发送箭头；否则开了语音 → 麦克风/键盘切换；都没开 → 置灰箭头。
    * 语音图标始终在这个主圆钮里，不会因为展开/收起换位置。
    *  glass=true（收起态）：沉浸光感玻璃圆钮——HdsGlassSurface 出材质（按压 Q弹/流光），图标与工具条同色；
    *  glass=false（展开态右下角）：按设计保持黑白底（浅色=黑底白图标、夜间=白底黑图标），不走玻璃光感。
    */
  @Builder
  composerPrimaryButton(size: number, glass: boolean) {
    if (glass) {
      HdsGlassSurface({ radiusRatio: 0.5 }) {
        Stack() {
          if (this.canSend()) {
            Image($r('app.media.arrow_up_white'))
              .width(18)
              .height(18)
              .objectFit(ImageFit.Contain)
              .draggable(false)
              .colorFilter(this.toolbarIconTint())
              .opacity(this.toolbarIconOpacity())
          } else if (this.voiceInputEnabled) {
            Image(this.voiceMode ? $r('app.media.voice_keyboard') : $r('app.media.voice_wave'))
              .width(18)
              .height(18)
              .objectFit(ImageFit.Contain)
              .draggable(false)
              .syncLoad(true)
              .colorFilter(this.toolbarIconTint())
              .opacity(this.toolbarIconOpacity())
          } else {
            Image($r('app.media.arrow_up_white'))
              .width(18)
              .height(18)
              .objectFit(ImageFit.Contain)
              .draggable(false)
              .colorFilter(this.toolbarIconTint())
              .opacity(this.toolbarIconOpacity())
          }
        }
        .width(size)
        .height(size)
        .opacity(this.sending ? 0.66 : (this.canSend() || this.voiceInputEnabled ? 1 : 0.48))
        .enabled(!this.sending)
        .accessibilityText(this.canSend() ? '发送消息'
          : (this.voiceMode ? '切换到文字输入' : '切换到语音输入'))
        .onClick(() => {
          if (this.sending) {
            return;
          }
          if (this.canSend()) {
            this.onSend();
            return;
          }
          if (this.voiceInputEnabled) {
            this.toggleVoiceMode();
          }
        })
      }
    } else {
      // 展开态右下角：黑白填充 + 沉浸光感——HdsGlassSurface 材质叠近实黑白 materialTint
      // （底色不透、视觉仍是黑白，但按压 Q弹/流光保留）
      HdsGlassSurface({
        radiusRatio: 0.5,
        materialTint: this.isDark ? 'rgba(255,255,255,0.92)' : 'rgba(0,0,0,0.92)'
      }) {
        Stack() {
          if (this.canSend()) {
            Image($r('app.media.arrow_up_white'))
              .width(18)
              .height(18)
              .objectFit(ImageFit.Contain)
              .draggable(false)
              .colorFilter(this.iconTint(this.isDark ? '#000000' : '#FFFFFF'))
          } else if (this.voiceInputEnabled) {
            Image(this.voiceMode ? $r('app.media.voice_keyboard') : $r('app.media.voice_wave'))
              .width(18)
              .height(18)
              .objectFit(ImageFit.Contain)
              .draggable(false)
              .syncLoad(true)
              .colorFilter(this.iconTint(this.isDark ? '#000000' : '#FFFFFF'))
          } else {
            Image($r('app.media.arrow_up_white'))
              .width(18)
              .height(18)
              .objectFit(ImageFit.Contain)
              .draggable(false)
              .colorFilter(this.iconTint(this.isDark ? '#000000' : '#FFFFFF'))
          }
        }
        .width(size)
        .height(size)
        .opacity(this.sending ? 0.66 : (this.canSend() || this.voiceInputEnabled ? 1 : 0.48))
        .enabled(!this.sending)
        .accessibilityText(this.canSend() ? '发送消息'
          : (this.voiceMode ? '切换到文字输入' : '切换到语音输入'))
        .onClick(() => {
          if (this.sending) {
            return;
          }
          if (this.canSend()) {
            this.onSend();
            return;
          }
          if (this.voiceInputEnabled) {
            this.toggleVoiceMode();
          }
        })
      }
    }
  }


  /**
   * 语音输入的全屏浮层（页面中间显示文字）：
   *   录音中 —— 大号「正在聆听…」+ 实时音量条 + 提示「松手转文字 / 上滑取消」；
   *   转写中 —— 「正在识别…」；
   * 松手后识别结果直接写进输入框草稿。挂载顺序在输入条之上，保证盖住其它内容。
   */
  @Builder
  voiceHud() {
    Column({ space: 14 }) {
      Text(this.voiceRecording ? (this.voiceCancelArmed ? '松手取消'
        : (this.voiceLiveText.length > 0 ? this.voiceLiveText : '正在聆听…')) : '正在识别…')
        .fontSize(this.voiceLiveText.length > 0 && this.voiceRecording ? 16 : 20)
        .fontWeight(FontWeight.Medium)
        .fontColor('#FFFFFF')
        .maxLines(4)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .textAlign(TextAlign.Center)
      Row({ space: 4 }) {
        ForEach([0, 1, 2, 3, 4, 5, 6], (index: number) => {
          Column()
            .width(4)
            .height(this.voiceLevelBar(index))
            .borderRadius(2)
            .backgroundColor('rgba(255,255,255,0.85)')
        }, (index: number) => index.toString())
      }
      .height(36)
      .alignItems(VerticalAlign.Bottom)
      Text(this.voiceRecording ? '松手转文字 · 上滑取消' : '马上就好')
        .fontSize(13)
        .fontColor('rgba(255,255,255,0.72)')
    }
    .width(220)
    .padding({ left: 24, right: 24, top: 22, bottom: 22 })
    .borderRadius(24)
    .backgroundColor('rgba(20,20,24,0.72)')
    .border({ width: 0.8, color: 'rgba(255,255,255,0.18)' })
    .backdropBlur(24)
    .alignItems(HorizontalAlign.Center)
  }

  /** 启动「边说边转」：录音期间每 900ms 把已录音频发给网关转一次，中间结果实时显示 */
  private startLiveTranscribe(): void {
    this.stopLiveTranscribe();
    this.voiceLiveText = '';
    this.voiceLiveTimer = setInterval(() => {
      const limits: SpeechLimits | null = this.speechLimits;
      if (limits === null || this.voicePhase !== 'recording' || this.voiceLiveBusy) {
        return;
      }
      this.voiceLiveBusy = true;
      const task: Promise<void> = this.dictation.transcribePartial(limits).then((text: string) => {
        this.voiceLiveBusy = false;
        if (text.length > 0 && this.voicePhase === 'recording') {
          this.voiceLiveText = text;
        }
      }).catch(() => {
        this.voiceLiveBusy = false;
      });
      this.voiceLiveInFlight = task;
      task.then(() => {
        if (this.voiceLiveInFlight === task) {
          this.voiceLiveInFlight = null;
        }
      });
    }, 900);
  }

  private stopLiveTranscribe(): void {
    if (this.voiceLiveTimer >= 0) {
      clearInterval(this.voiceLiveTimer);
      this.voiceLiveTimer = -1;
    }
  }

  /**
   * 等「边说边转」的在途请求结束（最多 2.5s）。
   * 网关同一时刻只允许一个转写：不等它结束就发最终转写，会被回 request busy，
   * 最终结果就丢了（表现出来就是「松手偶尔没字」）。
   */
  private async waitLiveIdle(): Promise<void> {
    const pending: Promise<void> | null = this.voiceLiveInFlight;
    if (pending === null) {
      return;
    }
    await Promise.race([
      pending.catch(() => {
      }),
      new Promise<void>((resolve: () => void) => {
        setTimeout(() => resolve(), 2500);
      })
    ]);
    this.voiceLiveBusy = false;
    this.voiceLiveInFlight = null;
  }

  /** 中间浮层的音量条高度：读 dictation 的实时音量，5 档随机化让它看起来在跳动 */
  private voiceLevelBar(index: number): number {
    const level: number = this.voiceRecording ? this.dictation.level() : 0.12;
    const seed: number = (index * 37) % 11;
    const scale: number = 0.35 + (seed / 11) * 0.9;
    const height: number = 6 + level * 26 * scale;
    return height < 4 ? 4 : height;
  }

  /**
   * 滚动方向 → 顶栏/输入区收放（对齐工作模式）：
   *   offset > 0（手指上滑、往下读）→ 顶部标题栏收起，底部输入区保留；
   *   offset < 0（手指下滑、往回翻）→ 顶部标题栏恢复，底部输入区收起；
   *   滑到底由 onScrollStop 复位成「顶部 + 底部都显示」。
   */
  private applyScrollChrome(delta: number): void {
    if (Math.abs(delta) < 0.4) {
      return;
    }
    if (this.chromeGestureSwitches >= 1) {
      return;
    }
    if (delta > 0) {
      if (this.chromeScrollAccum < 0) {
        this.chromeScrollAccum = 0;
      }
      this.chromeScrollAccum += delta;
      const reverse: boolean = this.chromeScrollDir === -1;
      if (this.chromeScrollAccum < (reverse ? 24 : 10)) {
        return;
      }
      this.chromeScrollAccum = 0;
      this.chromeScrollDir = 1;
      this.chromeGestureSwitches = 1;
      if (!this.chromeTopHidden) {
        this.chromeTopHidden = true;
      }
      if (this.chromeDockHidden) {
        this.chromeDockHidden = false;
      }
      if (this.autoStick) {
        this.autoStick = false;
      }
    } else {
      if (this.chromeScrollAccum > 0) {
        this.chromeScrollAccum = 0;
      }
      this.chromeScrollAccum += delta;
      const reverse: boolean = this.chromeScrollDir === 1;
      if (this.chromeScrollAccum > (reverse ? -24 : -10)) {
        return;
      }
      this.chromeScrollAccum = 0;
      this.chromeScrollDir = -1;
      this.chromeGestureSwitches = 1;
      if (this.chromeTopHidden) {
        this.chromeTopHidden = false;
      }
      if (!this.chromeDockHidden) {
        this.chromeDockHidden = true;
      }
      if (this.autoStick) {
        this.autoStick = false;
      }
    }
  }

  @Builder
  composerDock() {
    Column({ space: 8 }) {
      this.voicePendingRow()
      // 收起态：折叠胶囊（+ 圆钮 / 输入胶囊 / 主圆钮，玻璃流光由 HdsGlassSurface 出）；
      // 展开态：胶囊整个不显示（对齐工作模式），输入卡换成锚在 dock 底的
      // 玻璃弹窗（bindPopup + systemMaterial 沉浸光感），坐到原胶囊位、键盘顶起时随页面上移。
      this.composerCapsule()
    }
    .width('100%')
    .padding({
      left: DOCK_SIDE + this.wideInset(),
      right: DOCK_SIDE + this.wideInset(),
      bottom: DOCK_BOTTOM + this.safeBottom
    })
    .onAreaChange((_old: Area, next: Area) => {
      const height: number = Number(next.height);
      if (height > 0 && Math.abs(height - this.dockHeight) > 1) {
        this.dockHeight = height;
      }
    })
    // 输入区自己要参与命中测试：否则横向拖拽会穿透到底层列表
    .hitTestBehavior(HitTestMode.Default)
    .onClick(() => {
    })
    .gesture(
      PanGesture({ fingers: 1, direction: PanDirection.Horizontal, distance: 6 })
        .onActionStart(() => {
        })
        .onActionUpdate(() => {
        })
    )
    // 提示改成浮在输入框上方的气泡：不占布局、不影响输入条高度
    .bindPopup(this.dockToast.length > 0, {
      builder: this.dockToastBubble(),
      placement: Placement.Top,
      popupColor: Color.Transparent,
      enableArrow: false,
      autoCancel: false,
      focusable: false,
      mask: false,
      radius: 14,
      offset: { x: 0, y: -6 },
      onStateChange: (event) => {
        if (!event.isVisible) {
          this.dockToast = '';
        }
      }
    })
  }

  /** 浮窗气泡内容：深色胶囊 + 白色文字；错误态用红色文字 */
  @Builder
  dockToastBubble() {
    Column() {
      Text(this.dockToast)
        .fontSize(12.5)
        .lineHeight(18)
        .fontColor(this.dockToastRed ? '#FFB3AE' : '#FFFFFF')
        .maxLines(4)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .constraintSize({ maxWidth: 280 })
    .padding({ left: 14, right: 14, top: 9, bottom: 9 })
    .backgroundColor('rgba(24,26,32,0.94)')
    .borderRadius(14)
    .shadow({ radius: 12, color: 'rgba(0,0,0,0.28)', offsetX: 0, offsetY: 4 })
  }

  @Builder
  unsupportedBody() {
    Column({ space: 8 }) {
      Text('主机未启用 DS-Bot')
        .fontSize(17)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.ink())
      Text('在电脑上安装并启用官方 DS-Bot 插件后，这里会显示 Bot 团队。')
        .fontSize(15)
        .fontColor(this.subColor())
        .textAlign(TextAlign.Center)
    }
    .layoutWeight(1)
    .width('100%')
    .justifyContent(FlexAlign.Center)
    .padding(30)
  }

  build() {
    HdsNavDestination() {
      Stack({ alignContent: Alignment.Bottom }) {
        Column() {
          if (!this.state.supported) {
            this.unsupportedBody()
          } else {
            // 时间线视口：底边裁到输入框底边（对齐工作模式）：正文从输入框玻璃后面滚过、
            // 到输入框底部直接消失；视口下方不再铺任何遮罩/渐隐层。
            Stack({ alignContent: Alignment.Bottom }) {
            List({ scroller: this.scroller }) {
              // 顶部让位：状态栏 + 原生标题栏（内容从标题栏下滚过）
              ListItem() {
                Column()
                  .width('100%')
                  // 64 + safeTop：与工作模式会话页（64 + topSafe）完全一致
                  .height(this.topInset() + TITLE_BAR_HEIGHT + 8)
              }

              if (this.state.hasEarlier) {
                ListItem() {
                  this.earlierRow()
                }
              }

              ForEach(this.state.messages, (message: BotChatMessage) => {
                ListItem() {
                  this.messageRow(message)
                }
              }, (message: BotChatMessage) => message.id + '|' + message.text.length.toString()
                + '|' + (message.streaming ? '1' : '0') + '|' + (message.delivery ?? '')
                + '|' + message.images.length.toString() + '|' + message.files.length.toString()
                + '|' + message.questionAnswers.length.toString())

              // 审批回执：提交成功后审批卡消失，这里显示「已允许一次/已拒绝」玻璃小条（8s 自动消失）
              if (this.approvalDoneText.length > 0 && this.pendingApproval() === null) {
                ListItem() {
                  Row() {
                    this.approvalResultChip()
                  }
                  .width('100%')
                  .padding({ left: DOCK_SIDE, right: DOCK_SIDE })
                }
              }

              // 待处理交互卡：时间线内（§5.1 / §5.2）
              if (this.pendingApproval() !== null) {
                ListItem() {
                  Row() {
                    this.approvalCard(this.pendingApproval() as BotInteraction)
                  }
                  .width('100%')
                  .padding({ left: DOCK_SIDE, right: DOCK_SIDE })
                  .alignItems(VerticalAlign.Top)
                }
              }
              if (this.pendingQuestion() !== null) {
                ListItem() {
                  Row() {
                    this.questionCard(this.pendingQuestion() as BotInteraction)
                  }
                  .width('100%')
                  .padding({ left: DOCK_SIDE, right: DOCK_SIDE })
                  .alignItems(VerticalAlign.Top)
                }
              }

              if (this.showLiveWork()) {
                ListItem() {
                  this.liveWorkRow()
                }
              }

              if (this.state.messages.length === 0 && this.state.historyLoading) {
                ListItem() {
                  Column() {
                    LoadingProgress()
                      .width(22)
                      .height(22)
                      .color(this.botBlue())
                    Text('正在读取聊天…')
                      .fontSize(12.5)
                      .fontColor(this.subColor())
                      .margin({ top: 8 })
                  }
                  .width('100%')
                  .padding({ top: 40, bottom: 40 })
                  .justifyContent(FlexAlign.Center)
                }
              }

              // 末尾留白：滚到底时最后一条消息停在输入框上沿（不会缩到输入框底部）；
              // 展开态叠加弹窗卡实测高度（胶囊已卸载、卡浮在 dock 位，留白要盖过卡顶）
              ListItem() {
                Column()
                  .width('100%')
                  .height(this.inputSheetOpen
                    ? this.dockHeight + this.expandedCardH + 8
                    : this.dockHeight + 8)
              }
            }
            .width('100%')
            .height('100%')
            .scrollBar(BarState.Off)
            .edgeEffect(EdgeEffect.Spring)
            .onReachStart(() => {
              if (this.state.hasEarlier && !this.state.historyLoading) {
                BotStore.get().loadEarlier();
              }
            })
            .onTouch((event: TouchEvent) => {
              if (event.type === TouchType.Down) {
                this.listTouching = true;
                this.lastUserScrollAt = Date.now();
                this.chromeGestureSwitches = 0;
              } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
                this.listTouching = false;
                this.lastUserScrollAt = Date.now();
              }
            })
            .onScroll((scrollOffset: number, state: ScrollState) => {
              const delta: number = scrollOffset - this.lastScrollYOffset;
              this.lastScrollYOffset = scrollOffset;
              // 程序化贴底（首屏/新消息）不算用户滚动：不触发顶栏/输入区收放，避免首屏就隐藏顶栏、冒出「回到底部」
              if (Date.now() < this.programScrollUntil) {
                return;
              }
              // 偏移被重建/换会话重置时会出现大跳变，直接当程序化变化丢弃
              if (Math.abs(delta) > 200) {
                return;
              }
              this.lastUserScrollAt = Date.now();
              this.applyScrollChrome(delta);
            })
            .onScrollStop(() => {
              // 滚动停下：确实在底部就把顶栏/输入区都恢复（与工作模式一致）
              let atEnd: boolean = false;
              try {
                atEnd = this.scroller.isAtEnd();
              } catch (err) {
                atEnd = false;
              }
              if (atEnd) {
                this.chromeTopHidden = false;
                this.chromeDockHidden = false;
                this.chromeScrollDir = 0;
                this.chromeScrollAccum = 0;
              }
              this.chromeGestureSwitches = 0;
            })
            .onScrollIndex((_start: number, _end: number) => {
              // 用真实滚动位置判断是否在底部：在底部 → 恢复跟随；手指拖着离开底部 → 关掉跟随（显示「回到底部」）
              let atEnd: boolean = false;
              try {
                atEnd = this.scroller.isAtEnd();
              } catch (err) {
                atEnd = false;
              }
              if (this.state.messages.length > 0 && atEnd) {
                this.autoStick = true;
              } else if (this.listTouching) {
                this.autoStick = false;
              }
            })
            }
            .width('100%')
            .height('100%')
            // 不裁底：正文一直铺到屏幕底部、从输入条玻璃后面透过去
            //（展开输入是浮在胶囊上的弹窗，不占页内高度，正文照样从胶囊玻璃后面滚过）
          }
        }
        .width('100%')
        .height('100%')
        .backgroundColor(this.pageBg())
        .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])

        if (this.state.supported && !this.autoStick && this.state.messages.length > 0) {
          // 回到底部：与工作模式同款（40 玻璃圆钮 + 下箭头），中心与右下角蓝色主按钮对齐（见 scrollBottomRightInset）
          Row() {
            // 背板换成 HdsGlassSurface 沉浸玻璃（弃用旧自绘 nativeGlassBackplate + shadow）；
            // Button 放玻璃内容里，按压有 Q 弹 + 流光
            HdsGlassSurface() {
              Button({ type: ButtonType.Circle }) {
                Row()
                  .width(8)
                  .height(8)
                  .border({
                    width: { right: 1.8, bottom: 1.8 },
                    color: this.isDark ? 'rgba(255,255,255,0.86)' : 'rgba(16,19,24,0.72)'
                  })
                  .rotate({ angle: 45 })
                  .translate({ y: -1.5 })
              }
              .width(40)
              .height(40)
              .buttonStyle(ButtonStyleMode.NORMAL)
              .backgroundColor('#00000000')
              .stateEffect(false)
              .onClick(() => {
                this.autoStick = true;
                this.programScrollUntil = Date.now() + 400;
                this.scroller.scrollEdge(Edge.Bottom);
              })
            }
          }
          .width('100%')
          // 横向：与蓝色主按钮同列（智感握姿镜像时主圆钮在左，按钮跟着挪到左侧）
          .padding({
            bottom: this.inputSheetOpen
              ? this.dockHeight + this.expandedCardH + 10
              : this.dockHeight + 10,
            right: this.gripMirror() ? 0 : this.scrollBottomRightInset(),
            left: this.gripMirror() ? this.scrollBottomRightInset() : 0
          })
          .justifyContent(this.gripMirror() ? FlexAlign.Start : FlexAlign.End)
        }

        if (this.state.supported) {
          // 输入区随滚动收放（对齐工作模式）：手指下滑往回翻时收起，上滑/到底恢复
          Column() {
            this.composerDock()
          }
          .width('100%')
          .opacity(this.chromeDockHidden ? 0 : 1)
          .translate({ y: this.chromeDockHidden ? 160 : 0 })
          .hitTestBehavior(this.chromeDockHidden ? HitTestMode.None : HitTestMode.Default)
          .animation({ duration: 130, curve: Curve.EaseOut })
        }
        // 不再叠任何底部遮罩/渐变层：工作模式对话页的底边是「时间线直接裁到输入框底边」，
        // 正文从玻璃后面滚过、到输入框底部消失，没有额外的渐隐遮罩（ConversationPage.bottomFadeOverlay
        // 只定义了但并未渲染）。之前这里加过一层 44vp 渐变，看起来就是「输入框底部有一层灰罩」。

        // 长按语音全屏特效（与工作模式同一套 VoiceRipplePanel：画布光晕 + 粒子波形 + 状态文案）。
        // 必须放在 composerDock 之后：Stack 里后面的兄弟节点在上层，否则会被输入条压住。
        // 只在录音期间挂载 —— 空闲时若常驻一层全屏容器，即使 hitTestBehavior(None)
        // 在部分版本上仍会吃掉页面的点击/滑动手势。
        // 语音浮层：波纹特效 + 中间实时文字卡（录音中/识别中），不拦触摸（手指仍压在输入条上）
        if (this.voiceRecording || this.voicePhase === 'transcribing') {
          Stack({ alignContent: Alignment.Center }) {
            VoiceRipplePanel({
              visible: true,
              cancelArmed: this.voiceCancelArmed,
              isDark: this.isDark,
              status: this.voiceStatus,
              readLevel: (): number => this.dictation.level()
            })
              .width('100%')
              .height('100%')
            this.voiceHud()
          }
          .width('100%')
          .height('100%')
          .hitTestBehavior(HitTestMode.None)
        }

        // 图片预览：独立 1×1 透明锚点（根节点已被角色弹窗占用 bindSheet，同节点只能挂一个）
        Column()
          .width(1)
          .height(1)
          .opacity(0.01)
          .bindSheet($$this.previewOpen, this.imagePreviewSheet(), {
            height: '82%',
            dragBar: false,
            showClose: false,
            preferType: SheetType.BOTTOM,
            backgroundColor: immersiveSheetSupported() ? Color.Transparent : sheetFallbackColor(this.isDark),
            systemMaterial: sheetSystemMaterial(this.isDark)
          })

        // 交付文件预览：1×1 透明锚点，用系统半模态承载（原生玻璃材质，与图片预览同一套）。
        // ArkUI 一个节点只能挂一个 bindSheet，所以单独放在这个节点上。
        Column()
          .width(1)
          .height(1)
          .opacity(0.01)
          .bindSheet($$this.filePreviewOpen, this.filePreviewSheet(), {
            // PDF 需要更大的阅读面积：弹窗拉高到 94%，其它类型维持 78%
          height: this.filePreviewIsPdf ? '94%' : (this.filePreviewIsHtml ? '92%' : '78%'),
            dragBar: true,
            showClose: false,
            preferType: SheetType.BOTTOM,
            backgroundColor: immersiveSheetSupported() ? Color.Transparent : sheetFallbackColor(this.isDark),
            systemMaterial: sheetSystemMaterial(this.isDark),
            onDisappear: () => {
              this.filePreviewLocalPath = '';
              this.filePreviewText = '';
              this.filePreviewError = '';
              if (this.filePreviewIsPdf) {
                try {
                  this.pdfController.releaseDocument();
                } catch (ignored) {
                }
                this.filePreviewIsPdf = false;
              }
              this.filePreviewIsHtml = false;
              this.filePreviewIsWeb = false;
              this.filePreviewHtmlUrl = '';
            }
          })
      }
      .width('100%')
      .height('100%')
      .backgroundColor(this.pageBg())
      .onAreaChange((_old: Area, next: Area) => {
        const width: number = Number(next.width);
        if (width > 0 && Math.abs(width - this.pageW) > 1) {
          this.pageW = width;
        }
      })
    }
    // 原生标题栏：内容从标题栏下滚过时系统渐变模糊 + 沉浸光感材质（与工作模式会话页同一套）
    .titleBar({
      avoidLayoutSafeArea: true,
      content: { stackBuilder: (): void => { this.nativeTitleBar() } },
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
    .hideBackButton(true)
    .bindToScrollable([this.scroller])
    .backgroundColor(this.pageBg())
    .onShown(() => {
      // 从设置等二级页返回时那些页面把键盘避让改成 NONE；这里恢复 RESIZE
      try {
        this.getUIContext().setKeyboardAvoidMode(KeyboardAvoidMode.RESIZE);
      } catch (ignored) {
      }
      this.liveClock = Date.now();
      this.ensureLiveTimer();
      // 进聊天页也补一次头像（页面栈进入时首页的 onShown 可能不再触发）
      BotStore.get().forceAvatars();
      this.autoStick = true;
      // 进入聊天页：先复位顶栏/输入区收放状态（避免带着上一页/首屏误判的隐藏态进来）
      this.chromeTopHidden = false;
      this.chromeDockHidden = false;
      this.chromeScrollAccum = 0;
      this.chromeScrollDir = 0;
      this.chromeGestureSwitches = 0;
      this.programScrollUntil = Date.now() + 600;
      setTimeout(() => {
        try {
          this.programScrollUntil = Date.now() + 400;
          this.scroller.scrollEdge(Edge.Bottom);
        } catch (error) {
        }
      }, 60);
    })
    .onHidden(() => {
      this.stopLiveTimer();
    })
    // 角色弹窗挂在根节点上：和首页 Chief 卡同一个组件、同一套样式，就地弹出
    // 注意：ArkUI 一个节点只能挂一个 bindSheet。图片预览以前也挂在这个根节点上，
    // 结果被下面的角色弹窗顶掉 → 点回复里的图片完全没反应。现在挪到独立 1×1 锚点。
    .bindSheet($$this.roleSheetOpen, this.roleSheet(), {
      height: '92%',
      dragBar: false,
      showClose: false,
      preferType: SheetType.BOTTOM,
      backgroundColor: immersiveSheetSupported() ? Color.Transparent : sheetFallbackColor(this.isDark),
      systemMaterial: sheetSystemMaterial(this.isDark)
    })
  }

  @Builder
  roleSheet() {
    BotRoleSheet({
      botId: this.roleBotId,
      onClose: () => {
        this.roleSheetOpen = false;
      }
    })
  }
}

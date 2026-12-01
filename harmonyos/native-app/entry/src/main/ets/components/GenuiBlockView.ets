/**
 * GenUI 离线 WebView 渲染组件（HarmonyOS ArkWeb）。
 *
 * 与 iOS GenuiBlockView.swift / Android GenuiWebView 使用完全相同的内置资产与桥协议：
 *   - 页面：entry/src/main/resources/rawfile/genui/genui.html
 *     （genui-bridge.js / echarts-core.js / icons.js / standalone-runtime.js 同目录，离线可用）
 *   - JS → 原生：window.AndroidGenui.post(name, text, renderId)，name 取值 action / resize / error
 *       * action：text 是 {version, action, payload} 的 JSON 字符串，这里不解析、原样回调给调用方
 *       * resize：text 是内容高度（CSS 像素）
 *       * error：页面渲染失败
 *   - 原生 → JS：window.renderGenui(payloadJson, theme, renderId, interactive)
 *       payloadJson 必须是 JSON 编码后的字符串（JSON.stringify(rawJson)，不能直接拼原始 JSON）；
 *       theme 为 "dark" / "light"；renderId 为递增正整数；interactive 为布尔。
 *     另有增量同步接口：window.setGenuiTheme(theme) / window.setGenuiFontScale(number) /
 *     window.setGenuiInteractive(bool)。
 *
 * 设计要点：
 *   - 页面只加载一次；主题 / 字号 / 可交互变化全部走增量同步，不整页 reload（避免闪烁与内容丢失）。
 *   - 内容变化（segmentId 或 rawJson 变化）时 activeRenderId 自增后再调 renderGenui，
 *     迟到消息按 renderId 丢弃；组件销毁时 activeRenderId 同样自增（与 iOS dismantleUIView 一致）。
 *   - 高度由页面 ResizeObserver 量出的内容高度驱动：ArkWeb 的 Web 组件宽高单位是 vp，
 *     页面 viewport 为 width=device-width, initial-scale=1 时 CSS 布局视口宽度等于组件 vp 宽度，
 *     因此 1 CSS px = 1 vp（iOS 直接按 pt、Android 直接按 dp 使用同一 resize 值），不能再用 px2vp
 *     二次换算（会按屏幕密度再除一次，高度只剩约 1/3）。容器高度 = 内容高度，禁止内部滚动。
 *   - 页面失败 / bridge error / 渲染脚本失败 → onFailed，由调用方回退 markdown 渲染。
 */
import { webview } from '@kit.ArkWeb';
import { BusinessError } from '@kit.BasicServicesKit';
import { Logger } from 'nativecore';

/** 首帧占位高度（vp）：收到页面 resize 前按此高度占位（与 iOS/Android 的 72 一致） */
const GENUI_INITIAL_HEIGHT_VP: number = 72;
/** 内容高度上限（vp），超过即按失败处理（与 iOS 的 20000 上限一致） */
const GENUI_MAX_HEIGHT_VP: number = 20000;
/** 亚像素取整的安全余量（vp）：避免 Math.ceil 后仍差一点把最后一行裁掉 */
const GENUI_HEIGHT_SAFETY_VP: number = 1;
/** 高度变化小于该阈值不刷新，避免布局抖动（与 iOS 的 0.5 一致） */
const GENUI_HEIGHT_EPSILON_VP: number = 0.5;
/** action JSON 最大字符数（与 iOS/Android 的 16384 上限一致） */
const GENUI_MAX_ACTION_LENGTH: number = 16384;
/** contentVersion 为 sha256 的 64 位十六进制字符串 */
const GENUI_CONTENT_VERSION_LENGTH: number = 64;
/** 字号缩放范围（genui-bridge.js 内部同样 clamp 到 [0.8, 2]） */
const GENUI_FONT_SCALE_MIN: number = 0.8;
const GENUI_FONT_SCALE_MAX: number = 2;
/** GenUI 卡片圆角（与 genui.html 里 #genui-root 的 16px 一致） */
const GENUI_CARD_RADIUS_VP: number = 16;

/** JS → 原生 post 的转发签名 */
type GenuiPostHandler = (name: string, text: string, renderId: number) => void;

/**
 * 注入网页的 window.AndroidGenui 对象。
 * ArkWeb 的 javaScriptProxy 只把方法暴露给 JS；内部通过 setHandler 挂到当前组件实例上，
 * 这样每个 GenuiBlockView（每个 Web 组件）都有独立的桥，不会串块。
 */
class GenuiAndroidBridge {
  private handler: GenuiPostHandler | null = null;

  setHandler(handler: GenuiPostHandler | null): void {
    this.handler = handler;
  }

  /** genui-bridge.js: window.AndroidGenui.post(name, text, renderId) */
  post(name: string, text: string, renderId: number): void {
    const handler: GenuiPostHandler | null = this.handler;
    if (handler === null) {
      return;
    }
    try {
      handler(name, text, renderId);
    } catch (error) {
      // 桥回调里的异常不能抛回 ArkWeb 的 JS 调用栈
      Logger.error('[GenUI] bridge post failed: ' + JSON.stringify(error));
    }
  }
}

@Component
export struct GenuiBlockView {
  /** 内容块 id（action / onHeight / onFailed 回调带回） */
  @Require @Prop @Watch('onContentChanged') segmentId: string = '';
  /** dsh-genui artifact 的原始 JSON 字符串 */
  @Require @Prop @Watch('onContentChanged') rawJson: string = '';
  /** artifact 的 contentVersion（sha256），action 回调时带上 */
  @Require @Prop contentVersion: string = '';
  /** 内容是否可交互（false 时页面锁死所有点击） */
  @Prop @Watch('onAppearanceChanged') interactive: boolean = false;
  /** 是否深色主题 */
  @Prop @Watch('onAppearanceChanged') isDark: boolean = false;
  /** 字号缩放（跟随系统/应用设置），默认 1 */
  @Prop @Watch('onAppearanceChanged') fontScale: number = 1;

  /** 用户操作回调：blockId、contentVersion、action JSON 字符串（原样转发） */
  onAction: (blockId: string, contentVersion: string, actionJson: string) => void =
    (blockId: string, contentVersion: string, actionJson: string) => {};
  /** 内容高度变化回调（vp）：调用方可用于滚动定位等 */
  onHeight: (blockId: string, heightVp: number) => void = (blockId: string, heightVp: number) => {};
  /** 渲染失败回调：调用方应回退 markdown 渲染 */
  onFailed: (blockId: string) => void = (blockId: string) => {};

  /** 容器高度（vp）：初始 72，跟随页面 resize 更新 */
  @State heightVp: number = GENUI_INITIAL_HEIGHT_VP;

  private controller: webview.WebviewController = new webview.WebviewController();
  private bridge: GenuiAndroidBridge = new GenuiAndroidBridge();
  /** 渲染轮次号：每次 renderGenui 与组件销毁时自增，用于丢弃迟到消息 */
  private activeRenderId: number = 0;
  private pageReady: boolean = false;
  private failed: boolean = false;
  private destroyed: boolean = false;
  private renderedOnce: boolean = false;
  private renderedSegmentId: string = '';
  private renderedRawJson: string = '';
  private renderedTheme: string = '';
  private renderedFontScale: number = -1;
  private renderedInteractiveSet: boolean = false;
  private renderedInteractive: boolean = false;
  private lastReportedHeightVp: number = GENUI_INITIAL_HEIGHT_VP;

  aboutToAppear(): void {
    this.bridge.setHandler((name: string, text: string, renderId: number): void => {
      this.handleBridgePost(name, text, renderId);
    });
  }

  aboutToDisappear(): void {
    this.destroyed = true;
    // 组件销毁后，页面再发来的 resize/action/error 一律丢弃（与 iOS dismantleUIView 一致）
    this.activeRenderId += 1;
    this.bridge.setHandler(null);
  }

  /** 内容变化（切 block / streaming 增量内容）：重置高度与失败态后重新渲染 */
  onContentChanged(): void {
    if (this.destroyed) {
      return;
    }
    this.failed = false;
    this.resetHeight();
    this.syncIfReady();
  }

  /** 主题 / 字号 / 可交互变化：已渲染则增量同步，不 reload 页面 */
  onAppearanceChanged(): void {
    if (this.destroyed) {
      return;
    }
    this.syncIfReady();
  }

  private resetHeight(): void {
    this.lastReportedHeightVp = GENUI_INITIAL_HEIGHT_VP;
    if (this.heightVp !== GENUI_INITIAL_HEIGHT_VP) {
      this.heightVp = GENUI_INITIAL_HEIGHT_VP;
    }
  }

  private syncIfReady(): void {
    if (this.destroyed || !this.pageReady || this.failed) {
      return;
    }
    if (this.renderedOnce && this.renderedSegmentId === this.segmentId &&
      this.renderedRawJson === this.rawJson) {
      this.syncInPlace();
      return;
    }
    this.renderBlock();
  }

  /**
   * 调 window.renderGenui(payloadJson, theme, renderId, interactive) 渲染当前内容。
   * payloadJson 用 JSON.stringify(rawJson) 编码成 JS 字符串字面量（genui-bridge 侧再 JSON.parse）。
   */
  private renderBlock(): void {
    if (this.destroyed || !this.pageReady || this.failed) {
      return;
    }
    if (this.segmentId.length === 0 || this.rawJson.length === 0) {
      return;
    }
    let payloadJson: string = '';
    try {
      payloadJson = JSON.stringify(this.rawJson);
    } catch (error) {
      Logger.error('[GenUI] payload encode failed: ' + JSON.stringify(error));
      this.fail();
      return;
    }
    this.activeRenderId += 1;
    const renderId: number = this.activeRenderId;
    const theme: string = this.isDark ? 'dark' : 'light';
    const scale: number = this.clampedFontScale();
    const interactiveFlag: string = this.interactive ? 'true' : 'false';
    // 先记录本轮参数：同一帧内 props 连续变化时不会重复渲染同一份内容
    this.renderedOnce = true;
    this.renderedSegmentId = this.segmentId;
    this.renderedRawJson = this.rawJson;
    this.renderedTheme = theme;
    this.renderedFontScale = scale;
    this.renderedInteractive = this.interactive;
    this.renderedInteractiveSet = true;
    const script: string = '(function(){' +
      // 容器高度=内容高度，页面自身不能再滚动（外部列表负责滚动）
      'try{document.documentElement.style.overflow="hidden";document.body.style.overflow="hidden";}catch(e){}' +
      'if(typeof window.renderGenui!=="function")return "missing";' +
      // 渲染前先同步主题与字号，避免先按默认值排版再抖动
      'if(typeof window.setGenuiTheme==="function")window.setGenuiTheme("' + theme + '");' +
      'if(typeof window.setGenuiFontScale==="function")window.setGenuiFontScale(' + scale.toFixed(4) + ');' +
      'if(typeof window.setGenuiInteractive==="function")window.setGenuiInteractive(' + interactiveFlag + ');' +
      'var ok=window.renderGenui(' + payloadJson + ',"' + theme + '",' + renderId + ',' + interactiveFlag + ');' +
      'return ok===true?"ok":"failed";' +
      '})()';
    try {
      this.controller.runJavaScript(script, (error: BusinessError, result: string) => {
        if (this.destroyed || renderId !== this.activeRenderId) {
          // 组件已销毁或已发起新一轮渲染：迟到结果直接丢弃
          return;
        }
        if (error) {
          Logger.error('[GenUI] renderGenui threw: ' + JSON.stringify(error));
          this.fail();
          return;
        }
        if (result !== 'ok') {
          // 页面运行时缺失 / mount 抛错（genui-bridge 此时也会先 post error，两条路径都走 onFailed）
          Logger.error('[GenUI] renderGenui rejected, result=' + result);
          this.fail();
        }
      });
    } catch (error) {
      Logger.error('[GenUI] runJavaScript threw: ' + JSON.stringify(error));
      this.fail();
    }
  }

  /** 主题 / 字号 / 可交互的增量同步（页面不 reload） */
  private syncInPlace(): void {
    if (this.destroyed || this.failed || !this.renderedOnce) {
      return;
    }
    const theme: string = this.isDark ? 'dark' : 'light';
    if (this.renderedTheme !== theme) {
      this.renderedTheme = theme;
      this.runInPlaceScript('if(typeof window.setGenuiTheme==="function")window.setGenuiTheme("' +
        theme + '");');
    }
    const scale: number = this.clampedFontScale();
    if (Math.abs(this.renderedFontScale - scale) >= 0.001) {
      this.renderedFontScale = scale;
      this.runInPlaceScript('if(typeof window.setGenuiFontScale==="function")window.setGenuiFontScale(' +
        scale.toFixed(4) + ');');
    }
    if (this.renderedInteractiveSet && this.renderedInteractive !== this.interactive) {
      this.renderedInteractive = this.interactive;
      this.runInPlaceScript('if(typeof window.setGenuiInteractive==="function")window.setGenuiInteractive(' +
        (this.interactive ? 'true' : 'false') + ');');
    }
  }

  private runInPlaceScript(script: string): void {
    try {
      this.controller.runJavaScript(script, (error: BusinessError) => {
        if (error && !this.destroyed) {
          Logger.error('[GenUI] in-place sync failed: ' + JSON.stringify(error));
        }
      });
    } catch (error) {
      Logger.error('[GenUI] in-place sync threw: ' + JSON.stringify(error));
    }
  }

  private handleBridgePost(name: string, text: string, renderId: number): void {
    if (this.destroyed || this.failed) {
      return;
    }
    // 只接受当前这一轮渲染的消息：旧页面 / 重渲染后迟到的消息按 renderId 丢弃
    if (renderId !== this.activeRenderId || this.activeRenderId <= 0) {
      return;
    }
    if (name === 'resize') {
      this.handleResize(text);
      return;
    }
    if (name === 'action') {
      this.handleAction(text);
      return;
    }
    if (name === 'error') {
      this.fail();
    }
  }

  private handleResize(text: string): void {
    const cssHeight: number = Number(text);
    if (!Number.isFinite(cssHeight) || cssHeight <= 0) {
      // 非法值保持默认 72vp，不打断渲染
      return;
    }
    if (cssHeight > GENUI_MAX_HEIGHT_VP) {
      this.fail();
      return;
    }
    const heightVp: number = this.heightCssToVp(cssHeight);
    if (Math.abs(heightVp - this.lastReportedHeightVp) < GENUI_HEIGHT_EPSILON_VP) {
      return;
    }
    this.lastReportedHeightVp = heightVp;
    this.heightVp = heightVp;
    this.onHeight(this.segmentId, heightVp);
  }

  /**
   * CSS 像素高度 → vp（1:1）。见文件头注释：ArkWeb 中该换算就是恒等映射，
   * 这里只做向上取整 + 1vp 安全余量 + 上限钳制，不再调 px2vp。
   */
  private heightCssToVp(cssHeight: number): number {
    const rounded: number = Math.ceil(cssHeight) + GENUI_HEIGHT_SAFETY_VP;
    return Math.min(GENUI_MAX_HEIGHT_VP, Math.max(1, rounded));
  }

  private handleAction(actionJson: string): void {
    // 非交互 / 非法 action 一律丢弃（与 iOS 的 onAction 校验一致）
    if (!this.interactive || this.segmentId.length === 0) {
      return;
    }
    if (actionJson.length === 0 || actionJson.length > GENUI_MAX_ACTION_LENGTH) {
      return;
    }
    if (this.contentVersion.length !== GENUI_CONTENT_VERSION_LENGTH) {
      return;
    }
    this.onAction(this.segmentId, this.contentVersion, actionJson);
  }

  private fail(): void {
    if (this.failed || this.destroyed) {
      return;
    }
    this.failed = true;
    Logger.error('[GenUI] block render failed, blockId=' + this.segmentId);
    this.onFailed(this.segmentId);
  }

  private clampedFontScale(): number {
    const scale: number = Number(this.fontScale);
    if (!Number.isFinite(scale) || scale <= 0) {
      return 1;
    }
    return Math.min(GENUI_FONT_SCALE_MAX, Math.max(GENUI_FONT_SCALE_MIN, scale));
  }

  /** 页面加载完成：重置渲染记录并渲染当前内容 */
  private onPageLoaded(): void {
    if (this.destroyed) {
      return;
    }
    this.pageReady = true;
    this.renderedOnce = false;
    this.renderedSegmentId = '';
    this.renderedRawJson = '';
    this.renderedTheme = '';
    this.renderedFontScale = -1;
    this.renderedInteractiveSet = false;
    this.renderBlock();
  }

  /** 页面开始加载 / reload：重置失败态，等 onPageEnd 再渲染（reload 后页面 JS 状态已丢失） */
  private onPageBegun(): void {
    if (this.destroyed) {
      return;
    }
    this.pageReady = false;
    this.renderedOnce = false;
    this.failed = false;
    this.resetHeight();
  }

  /** 资源加载失败：主框架或 GenUI 资产失败都视为整块失败（其余子资源错误忽略） */
  private handleResourceError(isMainFrame: boolean, url: string): void {
    if (isMainFrame || url.indexOf('genui') >= 0) {
      this.fail();
    }
  }

  /** 只放行 $rawfile 的 genui.html 自身；页面内的链接跳转一律拦截（与 iOS 的 decidePolicyFor 一致） */
  private shouldBlockNavigation(url: string): boolean {
    if (url.length === 0) {
      return false;
    }
    return url.indexOf('genui.html') < 0;
  }

  build() {
    Column() {
      Web({ src: $rawfile('genui/genui.html'), controller: this.controller, incognitoMode: true })
        .width('100%')
        .height('100%')
        // 透明背景：深色主题下不能出现白底闪屏
        .backgroundColor(Color.Transparent)
        .javaScriptAccess(true)
        .fileAccess(true)
        .domStorageAccess(false)
        .zoomAccess(false)
        // 页面自己按 isDark 切换主题（data-theme），关掉 ArkWeb 的自动深色反色
        .darkMode(WebDarkMode.Off)
        .forceDarkAccess(false)
        // 禁止内部滚动/回弹：高度=内容高度，滚动交给外层列表
        .overScrollMode(OverScrollMode.NEVER)
        .metaViewport(true)
        .overviewModeAccess(false)
        .javaScriptProxy({
          object: this.bridge,
          name: 'AndroidGenui',
          methodList: ['post'],
          controller: this.controller
        })
        .onPageBegin((event) => {
          this.onPageBegun();
        })
        .onPageEnd((event) => {
          this.onPageLoaded();
        })
        .onErrorReceive((event) => {
          try {
            this.handleResourceError(event.request.isMainFrame(), event.request.getRequestUrl());
          } catch (error) {
            this.fail();
          }
        })
        .onHttpErrorReceive((event) => {
          try {
            this.handleResourceError(event.request.isMainFrame(), event.request.getRequestUrl());
          } catch (error) {
            this.fail();
          }
        })
        .onRenderExited((event) => {
          // 渲染进程异常退出：页面已不可用，交给调用方回退 markdown
          this.fail();
        })
        .onLoadIntercept((event) => {
          try {
            return this.shouldBlockNavigation(event.data.getRequestUrl());
          } catch (error) {
            return true;
          }
        })
    }
    .width('100%')
    .height(this.heightVp)
    .clip(true)
    .borderRadius(GENUI_CARD_RADIUS_VP)
    .backgroundColor(Color.Transparent)
  }
}

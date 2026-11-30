import { LengthMetricsUnit, window } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { taskpool } from '@kit.ArkTS';
import { prepareBrandFlow } from '../core/BrandFlowWorker';
import { WHALE_PIXELS_IOS } from '../core/WhalePixelsIOS';
import { WHALE_PIXELS_PAD } from '../core/WhalePixelsPad';
import { renderBrandFlow } from '../core/BrandFlow';

/**
 * 首页深海鲸鱼背景：移植 dsh-mobile/harmonyApp 的 BrandBackground，按性能分层绘制。
 *
 * 分层原因：原实现每帧重绘「流体 + 约 400 条网格线 + 2000 个点阵 + 两层渐变」，
 * 实测 CPU 持续 ~100%。这里拆成两层 ——
 *   · 底层 Canvas：流体光带 + 技术网格（只在尺寸/安全区变化时重绘一次）
 *   · 上层 Canvas：鲸鱼点阵（200ms 逐帧重绘，仅 ~2000 个圆角点）
 * 底部压暗与 settle 用静态渐变组件，完全不参与重绘。
 * 流体光带只在首次渲染一次（周期性重算 fbm 噪声会把 CPU 从 ~15% 推到 ~75%）。
 */
interface Pixel { x: number; y: number; luminance: number; edge: number; phase: number; light: number; bucket: number; }

@Component
export struct OceanBackground {
  @Prop @Watch('restart') active: boolean = true;
  @Prop @Watch('restart') reduceMotion: boolean = false;
  @StorageLink('homeAnimationEnabled') @Watch('restart') homeAnimationEnabled: boolean = true;
  @StorageLink('appLifecycle') @Watch('restart') appLifecycle: string = 'foreground';
  @StorageLink('homePageVisible') @Watch('restart') homePageVisible: boolean = true;

  @State private revealed: boolean = false;
  private bg: CanvasRenderingContext2D = new CanvasRenderingContext2D(new RenderingContextSettings(true));
  private whale: CanvasRenderingContext2D = new CanvasRenderingContext2D(new RenderingContextSettings(true));

  private pixels: Pixel[] = [];
  /** 是否使用 iPad 构图（短边 >= 600vp，对齐 iOS HarnessBackgroundStyle.resolve） */
  private padStyle: boolean = false;
  private drawOrder: Pixel[] = [];
  private bucketColors: string[] = [];
  private bucketAlphas: number[] = [];
  private canvasWidth: number = 0;
  private canvasHeight: number = 0;
  private tick: number = -1;
  /** 是否已经启动过一次（首帧需要同步画，不能延后） */
  private startedOnce: boolean = false;
  private bgFrame: number = 0;
  private phase: number = 0;
  private bgReady: boolean = false;
  private whaleReady: boolean = false;
  private flow?: ImageBitmap = undefined;
  private flowBusy: boolean = false;
  private flowLogged: boolean = false;
  private initialLogged: boolean = false;
  private flowRevision: number = 0;
  /** 生成流体位图时用的相位：首帧同步图与随后那张异步图必须用同一个相位，否则看起来就是「光带跳了一下」 */
  private flowPhase: number = 0;
  /** 首张异步流体是否已经对齐；之后每次更新才跟着 this.phase 走（光带动效） */
  private flowSynced: boolean = false;
  /** 当前这张流体位图渲染时用的相位：暂停/回到首页时用它对齐 flowPhase，
   *  否则下一张异步位图会按「已经前进过」的相位重生，光带看起来跳了一下、不在原来的位置。 */
  private flowRenderedPhase: number = 0;
  /** 静态背景层（网格/点阵/压暗）预渲染位图：尺寸变化才重建，其余时间每帧只贴图 */
  private backdrop?: ImageBitmap = undefined;
  private backdropW: number = 0;
  private backdropH: number = 0;
  /** 当前位图是按宽屏构图还是手机竖构图渲染的：只有这类变化才需要重画 */
  private flowWide: boolean = false;
  private alive: boolean = false;
  private topInset: number = 0;
  private bottomInset: number = 0;
  private systemBottom: number = 0;
  private navigationBottom: number = 0;
  private hostWindow?: window.Window;
  private avoidChanged: (value: window.AvoidAreaOptions) => void = value => this.avoidArea(value.type, value.area);

  aboutToAppear(): void {
    this.alive = true;
    const context = this.getUIContext().getHostContext();
    if (!context) {
      return;
    }
    window.getLastWindow(context as common.UIAbilityContext).then((host: window.Window) => {
      if (!this.alive) {
        return;
      }
      this.hostWindow = host;
      host.on('avoidAreaChange', this.avoidChanged);
      this.avoidArea(window.AvoidAreaType.TYPE_SYSTEM, host.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM));
      this.avoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR, host.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR));
    }).catch(() => {
    });
  }

  aboutToDisappear(): void {
    this.alive = false;
    try {
      this.hostWindow?.off('avoidAreaChange', this.avoidChanged);
    } catch (ignored) {
    }
    this.hostWindow = undefined;
    this.bgReady = false;
    this.whaleReady = false;
    clearInterval(this.tick);
    this.tick = -1;
    this.flow?.close();
    this.flow = undefined;
    this.backdrop?.close();
    this.backdrop = undefined;
    this.backdropW = 0;
    this.backdropH = 0;
  }

  private avoidArea(type: window.AvoidAreaType, area: window.AvoidArea): void {
    let top: number = this.topInset;
    if (type === window.AvoidAreaType.TYPE_SYSTEM) {
      top = this.getUIContext().px2vp(area.topRect.height);
      this.systemBottom = this.getUIContext().px2vp(area.bottomRect.height);
    } else if (type === window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR) {
      this.navigationBottom = this.getUIContext().px2vp(area.bottomRect.height);
    } else {
      return;
    }
    const bottom: number = Math.max(this.systemBottom, this.navigationBottom);
    if (top === this.topInset && bottom === this.bottomInset) {
      return;
    }
    this.topInset = top;
    this.bottomInset = bottom;
    // 安全区只记录数值，跟流体位图无关（光带是按画布宽高比整张铺满的）。
    // 以前这里会 close 掉位图再重画：系统区和导航条的 avoidArea 回调各来一次，
    // 首屏就会出现两次「光带位置变了」，而且每次都要等异步图重新生成。
  }

  /** 首帧同步渲染一张低分辨率流体：保证启动第一帧就有光带，不出现「晚出来」 */
  private buildInitialFlow(): ImageBitmap | undefined {
    const w: number = 180;
    // 尺寸未知（onReady 先于 onAreaChange）时不要渲染：aspect 会算出 0/Infinity，白跑一次还会闪
    if (this.canvasWidth <= 0 || this.canvasHeight <= 0) {
      return undefined;
    }
    const wide: boolean = this.canvasWidth / Math.max(1, this.canvasHeight) > 0.95;
    // 宽屏按手机竖构图渲染，再由绘制层等比放大 —— 这样平板上的光带就是手机光带的放大版
    const artAspect: number = wide ? 0.46 : this.canvasWidth / Math.max(1, this.canvasHeight);
    const h: number = Math.max(1, Math.round(w / artAspect));
    try {
      const aspect: number = artAspect;
      const buffer = renderBrandFlow(w, h, aspect, this.flowPhase, false);
      const offscreen = new OffscreenCanvas(w, h, LengthMetricsUnit.PX);
      const ctx = offscreen.getContext('2d');
      ctx.putImageData(new ImageData(w, h, new Uint8ClampedArray(buffer), LengthMetricsUnit.PX), 0, 0);
      this.flowWide = wide;
      this.flowRenderedPhase = this.flowPhase;
      if (!this.initialLogged) {
        this.initialLogged = true;
        console.info('OCEAN flow initial ' + w + 'x' + h + ' phase=' + this.flowPhase.toFixed(2));
      }
      return offscreen.transferToImageBitmap();
    } catch (err) {
      return undefined;
    }
  }

  /** 流体光带：只渲染一次（低分辨率 TaskPool 渲染后放大） */
  private async updateFlow(): Promise<void> {
    if (!this.active || this.flowBusy || this.canvasWidth <= 0 || this.canvasHeight <= 0) {
      return;
    }
    const totalH: number = this.canvasHeight;
    const wide: boolean = this.canvasWidth / Math.max(1, totalH) > 0.95;
    const aspect: number = wide ? 0.46 : this.canvasWidth / Math.max(1, totalH);
    const fw: number = 300;
    const fh: number = Math.max(1, Math.min(720, Math.round(fw / aspect)));
    const revision: number = this.flowRevision;
    // 记下这次渲染用的相位，位图落地后据此对齐（暂停恢复时不再跳位）
    const renderPhase: number = this.flowPhase;
    this.flowBusy = true;
    try {
      const buffer = await taskpool.execute(
        new taskpool.Task(prepareBrandFlow, fw, fh, aspect, renderPhase, false)) as ArrayBuffer;
      if (!this.alive || revision !== this.flowRevision) {
        return;
      }
      const offscreen = new OffscreenCanvas(fw, fh, LengthMetricsUnit.PX);
      const ctx = offscreen.getContext('2d');
      ctx.putImageData(new ImageData(fw, fh, new Uint8ClampedArray(buffer), LengthMetricsUnit.PX), 0, 0);
      const next: ImageBitmap = offscreen.transferToImageBitmap();
      this.flow?.close();
      this.flow = next;
      this.flowSynced = true;
      this.flowRenderedPhase = renderPhase;
      this.flowWide = wide;
      if (!this.flowLogged) {
        this.flowLogged = true;
        console.info('OCEAN flow ready ' + fw + 'x' + fh);
      }
      if (this.bgReady) {
        this.drawBackground();
      }
    } catch (err) {
      if (!this.flowLogged) {
        this.flowLogged = true;
        console.info('OCEAN flow failed ' + JSON.stringify(err));
      }
    } finally {
      this.flowBusy = false;
    }
  }

  /** 预渲染静态背景层（网格/点阵/压暗，透明底）：尺寸变化才重建，其余时间直接贴图。 */
  private ensureBackdrop(): void {
    if (this.backdrop !== undefined && this.backdropW === this.canvasWidth && this.backdropH === this.canvasHeight) {
      return;
    }
    const w: number = this.canvasWidth;
    const h: number = this.canvasHeight;
    if (w <= 0 || h <= 0) {
      return;
    }
    try {
      const off: OffscreenCanvas = new OffscreenCanvas(w, h);
      const ctx: OffscreenCanvasRenderingContext2D | null = off.getContext('2d');
      if (ctx === undefined || ctx === null) {
        return;
      }
      ctx.clearRect(0, 0, w, h);
      this.paintBackdropOverlay(ctx, w, h);
      this.backdrop?.close();
      this.backdrop = off.transferToImageBitmap();
      this.backdropW = w;
      this.backdropH = h;
    } catch (err) {
      this.backdrop = undefined;
    }
  }

  /** 静态背景层内容（透明底：网格线 + 稀疏亮点 + 向下收敛的暗层）。 */
  private paintBackdropOverlay(ctx: OffscreenCanvasRenderingContext2D, w: number, totalH: number): void {
    ctx.strokeStyle = 'rgba(255,255,255,0.043)';
    ctx.lineWidth = .55;
    const spacing: number = Math.min(w, totalH) >= 600
      ? Math.min(64, Math.max(42, Math.min(w, totalH) / 16)) : 42;
    for (let x = 0; x < w; x += spacing) {
      ctx.beginPath();
      ctx.moveTo(x, 0);
      ctx.lineTo(x, totalH);
      ctx.stroke();
    }
    for (let y = 0; y < totalH; y += spacing) {
      ctx.beginPath();
      ctx.moveTo(0, y);
      ctx.lineTo(w, y);
      ctx.stroke();
    }
    for (let row = 0; row <= Math.ceil(totalH / spacing); row++) {
      for (let column = 0; column <= Math.ceil(w / spacing); column++) {
        if ((row * 11 + column * 7) % 13 === 0) {
          ctx.fillStyle = 'rgba(255,255,255,0.085)';
          ctx.fillRect(column * spacing - 1.1, row * spacing - 1.1, 2.2, 2.2);
        }
      }
    }

    // iOS HarnessTechnicalGrid：网格用线性渐变 mask 自上而下淡出
    //   stops: white 0.8 @0 → white @0.56 → clear @1
    // 这里用 destination-out 在预渲染位图上擦出同样的淡出效果（以前是盖一层 navy，颜色发闷）。
    ctx.globalCompositeOperation = 'destination-out';
    const gridFade = ctx.createLinearGradient(0, 0, 0, totalH);
    gridFade.addColorStop(0, 'rgba(0,0,0,0.20)');
    gridFade.addColorStop(0.56, 'rgba(0,0,0,0)');
    gridFade.addColorStop(1, 'rgba(0,0,0,1)');
    ctx.fillStyle = gridFade;
    ctx.fillRect(0, 0, w, totalH);
    ctx.globalCompositeOperation = 'source-over';
  }

  /** 底层：流体 + 网格（静态，仅在尺寸/安全区变化时重绘） */
  private drawBackground(): void {
    const ctx: CanvasRenderingContext2D = this.bg;
    const w: number = this.canvasWidth;
    const h: number = this.canvasHeight;
    if (w <= 0 || h <= 0) {
      return;
    }
    const totalH: number = h;
    ctx.clearRect(0, 0, w, h);
    ctx.save();

    const wide: boolean = w / Math.max(1, h) > 0.95;
    if (wide && this.flow) {
      // 平板：不重画构图，直接把手机那套流体光带「等比放大」铺满（cover）
      // 手机是竖构图（aspect≈0.46），放大后就是 iPad 上那种大弧度宽光带
      const fw: number = 300;
      const fh: number = Math.max(1, Math.round(fw / 0.46));
      const scale: number = Math.max(w / fw, totalH / fh);
      const dw: number = fw * scale;
      const dh: number = fh * scale;
      ctx.imageSmoothingEnabled = true;
      ctx.drawImage(this.flow, (w - dw) / 2, (totalH - dh) / 2, dw, dh);
    } else if (this.flow) {
      ctx.imageSmoothingEnabled = true;
      ctx.drawImage(this.flow, 0, 0, w, totalH);
      ctx.globalAlpha = 1;
    } else {
      const glow = ctx.createRadialGradient(w * .46, totalH * .28, 0, w * .46, totalH * .28, Math.max(w, totalH) * .82);
      glow.addColorStop(0, '#234B79');
      glow.addColorStop(.48, '#101F3B');
      glow.addColorStop(1, '#010510');
      ctx.fillStyle = glow;
      ctx.fillRect(0, 0, w, totalH);
      // 流体位图就绪前的静态近似：右下角暖光带，避免「光带晚出现」的视觉跳变
      const warm = ctx.createRadialGradient(w * 1.02, totalH * 0.96, 0, w * 1.02, totalH * 0.96, Math.max(w, totalH) * 0.42);
      warm.addColorStop(0, 'rgba(238,216,170,0.14)');
      warm.addColorStop(1, 'rgba(238,216,170,0)');
      ctx.fillStyle = warm;
      ctx.fillRect(0, 0, w, totalH);
    }

    // 网格 / 点阵 / 压暗层：预渲染成一张透明位图后按帧直接贴图。
    // 以前每次重画背景都要逐条画几十条线 + 上百个点，返回首页恢复时这笔开销就变成了掉帧。
    this.ensureBackdrop();
    if (this.backdrop !== undefined) {
      ctx.drawImage(this.backdrop, 0, 0, w, totalH);
    }
    ctx.restore();
  }

  /** 上层：鲸鱼点阵（逐帧，仅绘制点） */
  private drawWhale(): void {
    const ctx: CanvasRenderingContext2D = this.whale;
    const w: number = this.canvasWidth;
    const h: number = this.canvasHeight;
    if (w <= 0 || h <= 0 || this.pixels.length === 0) {
      return;
    }
    const totalH: number = h;
    ctx.clearRect(0, 0, w, h);
    ctx.save();

    // 构图规则与 iOS HarnessBackgroundComposition 完全一致
    let square: number = 0;
    let cx: number = 0;
    let cy: number = 0;
    let baseDot: number = 0;
    let driftXBase: number = 0;
    let driftYBase: number = 0;
    let motionScale: number = 1;
    if (this.padStyle) {
      const aspect: number = w / Math.max(1, totalH);
      const wideProgress: number = Math.min(1, Math.max(0, (aspect - 0.65) / 0.75));
      // 参考实机观感：平板也把鲸鱼放大到接近铺满（iOS 0.82 的构图在大屏上偏小）
      square = Math.min(Math.max(w * 1.15, totalH * 0.48), totalH * 1.12) * 1.02;
      cx = w * (0.55 + 0.05 * wideProgress);
      cy = totalH * (0.34 + 0.12 * wideProgress);
      motionScale = Math.min(2, Math.max(1, square / 460));
      driftXBase = 1.8;
      driftYBase = 1.7;
      baseDot = Math.min(2.2, Math.max(0.8, square / 420));
    } else {
      square = Math.max(w * 1.15, totalH * 0.48);
      cx = w * 0.55;
      cy = totalH * 0.34;
      baseDot = Math.max(1.45, square / 220);
      driftXBase = 2.8;
      driftYBase = 2.6;
    }
    // 鲸鱼轮廓以中心为基准横向舒展 8%（iOS 同款）
    const whaleWidth: number = square * 1.08;
    const t: number = this.reduceMotion ? 0 : this.phase;
    try {
      ctx.globalCompositeOperation = 'screen';
    } catch (err) {
      // 部分版本不支持 screen，退化为正常混合
    }

    // 按 bucket 排序后一次性分组填充：fillStyle/globalAlpha 每帧只切换 ~18 次
    let currentBucket: number = -1;
    let pathOpen: boolean = false;
    for (let i = 0; i < this.drawOrder.length; i++) {
      const pixel: Pixel = this.drawOrder[i];
      if (pixel.bucket !== currentBucket) {
        if (pathOpen) {
          ctx.fill();
        }
        currentBucket = pixel.bucket;
        ctx.fillStyle = this.bucketColors[currentBucket];
        ctx.globalAlpha = Math.min(1, Math.max(0, this.bucketAlphas[currentBucket] *
          (0.90 + 0.10 * Math.sin(t * 1.5 + pixel.x * 15 + pixel.y * 9))));
        ctx.beginPath();
        pathOpen = true;
      }
      const tail: number = this.smoothstep(0.54, 0.94, pixel.x);
      const edgeDrift: number = 0.35 + 0.65 * pixel.edge;
      const pphase: number = pixel.phase;
      const driftX: number = Math.sin(t * 0.50 + pphase * 0.53) * driftXBase * edgeDrift * motionScale;
      const driftY: number = Math.cos(t * 0.42 + pphase * 0.71) * driftYBase * edgeDrift * motionScale;
      const tailWave: number = Math.sin(t * 1.10 - pixel.x * 7.0) * 7.0 * tail * motionScale;
      const dotSize: number = baseDot * (0.72 + pixel.luminance * 0.58);
      const x: number = cx + (pixel.x - 0.5) * whaleWidth + driftX;
      const y: number = cy + (pixel.y - 0.5) * square + driftY + tailWave;
      // 与 iOS 一致用圆点（iOS 是 dotSize*0.18 圆角的圆角矩形 + 轻微模糊），
      // 方点在大屏上会显得很「网格化」
      const r: number = dotSize / 2;
      ctx.moveTo(x + r, y);
      ctx.arc(x, y, r, 0, Math.PI * 2);
    }
    if (pathOpen) {
      ctx.fill();
    }
    ctx.globalAlpha = 1;
    try {
      ctx.globalCompositeOperation = 'source-over';
    } catch (err) {
    }
    ctx.restore();
  }

  private smoothstep(a: number, b: number, value: number): number {
    const x: number = Math.max(0, Math.min(1, (value - a) / (b - a)));
    return x * x * (3 - 2 * x);
  }

  private sample(): void {
    // 平板/大窗口用 100x100 细密粒子（对齐 iOS WhaleParticleMask.particles(for:)）
    this.padStyle = Math.min(this.canvasWidth, this.canvasHeight) >= 600;
    const source: number[][] = this.padStyle ? WHALE_PIXELS_PAD : WHALE_PIXELS_IOS;
    this.pixels = source.map((point: number[]): Pixel => ({
      x: point[0], y: point[1], luminance: point[2], edge: point[3],
      phase: point[4], light: point[5], bucket: 0
    }));
    // 把颜色/透明度量化成有限几档：绘制时可合并成 ~18 次 Path 填充，CPU 大幅下降
    const colorLut: string[] = [];
    const alphaLut: number[] = [];
    this.pixels.forEach((pixel: Pixel) => {
      const lightLevel: number = Math.min(5, Math.max(0, Math.floor(pixel.light * 6)));
      const lumLevel: number = Math.min(2, Math.max(0, Math.floor(pixel.luminance * 3)));
      const bucket: number = lightLevel * 3 + lumLevel;
      pixel.bucket = bucket;
      if (colorLut[bucket] === undefined) {
        const light: number = (lightLevel + 0.5) / 6;
        const lum: number = (lumLevel + 0.5) / 3;
        colorLut[bucket] = 'rgb(' + Math.round((0.73 + 0.15 * light) * 255) + ',' +
          Math.round((0.79 + 0.12 * light) * 255) + ',' + Math.round((0.92 + 0.08 * light) * 255) + ')';
        // 与 iOS 一致：单个粒子 alpha=(0.10+lum*0.38)，整层再乘 0.56
        alphaLut[bucket] = (0.10 + lum * 0.38) * 0.56;
      }
    });
    this.bucketColors = colorLut;
    this.bucketAlphas = alphaLut;
    this.drawOrder = this.pixels.slice().sort((a: Pixel, b: Pixel) => a.bucket - b.bucket);
  }

  private restart(): void {
    clearInterval(this.tick);
    this.tick = -1;
    if (!this.whaleReady) {
      return;
    }
    if (!this.isAnimating()) {
      // 静态模式：立刻画一帧（设置页关闭动画 / 后台 / 系统减少动效）
      if (this.flow !== undefined) {
        this.flowPhase = this.flowRenderedPhase;
      }
      this.drawWhale();
      if (!this.flow) {
        this.updateFlow();
      }
      this.drawBackground();
      return;
    }
    // 从二级页/后台恢复：动画立刻接着跑（鲸鱼逐帧），但**不做首次全屏背景重绘**，
    // 流体异步位图也推迟几拍再更新 —— 这两个是整页掉帧的主要来源。
    // Canvas 表面在页面被盖住期间是保留的，不需要重建整张背景；等第一张新流体到齐再重画。
    const resuming: boolean = this.startedOnce;
    if (this.flow !== undefined) {
      this.flowPhase = this.flowRenderedPhase;
    }
    this.drawWhale();
    if (this.flow === undefined) {
      this.updateFlow();
    } else if (!resuming && this.bgReady) {
      // 首次挂载/尺寸变化：必须同步画一次底
      this.drawBackground();
    }
    let last: number = Date.now();
    // 恢复时把背景重绘推迟到 7 拍之后（约 460ms），转场期间主线程只跑鲸鱼点阵；
    // 首次挂载从 0 开始，尽快把流体换上。
    this.bgFrame = resuming ? 1 : 0;
    this.startedOnce = true;
    this.tick = setInterval(() => {
      if (!this.alive) {
        return;
      }
      const now: number = Date.now();
      const delta: number = (now - last) / 1000;
      last = now;
      if (!this.isAnimating()) {
        return;
      }
      this.phase = (this.phase + delta) % 4096;
      if (this.flowSynced) {
        this.flowPhase = (this.flowPhase + delta) % 4096;
      }
      // 省电：鲸鱼 15fps，流体约 2fps
      this.drawWhale();
      this.bgFrame = (this.bgFrame + 1) % 8;
      if (this.bgFrame === 0) {
        this.updateFlow();
      }
    }, 66);
  }

  private isAnimating(): boolean {
    return this.alive && this.active && this.homeAnimationEnabled && !this.reduceMotion &&
      this.appLifecycle === 'foreground' && this.homePageVisible;
  }

  build() {
    Stack() {
      // 底层：流体 + 网格（静态，画一次）
      Canvas(this.bg)
        .width('100%')
        .height('100%')
        .onReady(() => {
          this.bgReady = true;
          if (!this.flow && this.canvasWidth > 0) {
            this.flow = this.buildInitialFlow();
          }
          this.drawBackground();
          this.updateFlow();
        })
        .hitTestBehavior(HitTestMode.None)
        .accessibilityLevel('no')

      // 上层：鲸鱼点阵（200ms 逐帧）
      Canvas(this.whale)
        .width('100%')
        .height('100%')
        .onReady(() => {
          this.whaleReady = true;
          this.sample();
          this.drawWhale();
          this.restart();
        })
        .hitTestBehavior(HitTestMode.None)
        .accessibilityLevel('no')

      // 底部压暗（静态）
      Column()
        .width('100%')
        .height('100%')
        .linearGradient({
          angle: 180,
          colors: [['rgba(6,23,43,0)', 0], ['rgba(6,23,43,0.12)', 0.5], ['rgba(0,0,0,0.58)', 1]]
        })
        .hitTestBehavior(HitTestMode.None)

    }
    .width('100%')
    .height('100%')
    .onAreaChange((_before: Area, area: Area) => {
      const w: number = Number(area.width);
      const h: number = Number(area.height);
      if (w === this.canvasWidth && h === this.canvasHeight) {
        return;
      }
      this.canvasWidth = w;
      this.canvasHeight = h;
      const wideNow: boolean = w / Math.max(1, h) > 0.95;
      // 只有「构图类别」变了（手机竖构图 ⇄ 平板宽构图）或还没有位图时才重画；
      // 安全区/键盘带来的尺寸微调保留原位图即可 —— 绘制层本来就是等比铺满，重画反而会让光带跳位。
      if (this.flow === undefined || wideNow !== this.flowWide) {
        this.flowRevision++;
        this.flow?.close();
        this.flow = undefined;
        this.flowSynced = false;
        // 尺寸确定后立刻同步生成一张流体，保证第一次可见就是完整背景
        this.flow = this.buildInitialFlow();
      }
      if (this.whaleReady) {
        this.sample();
        this.drawWhale();
      }
      if (this.bgReady) {
        this.drawBackground();
      }
      if (!this.revealed) {
        this.revealed = true;
      }
      this.updateFlow();
    })
    .backgroundColor('#05101f')
  }
}

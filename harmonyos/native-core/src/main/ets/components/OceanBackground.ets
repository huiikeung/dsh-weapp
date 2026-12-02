import { WHALE_PIXELS_IOS } from '../core/WhalePixelsIOS';
import { WHALE_PIXELS_PAD } from '../core/WhalePixelsPad';
import { FLOW_LOOP_FRAMES, PAD_FLOW_LOOP_FRAMES } from '../core/FlowLoopFrames';
import { batteryInfo, power } from '@kit.BasicServicesKit';

/**
 * 首页深海鲸鱼背景：严格对齐 iOS dsh-mobile HarnessAnimatedBackground（工作模式 navy）。
 *
 * 分层（与 iOS ZStack 顺序一致）：
 *   · 流体光带：离线渲染循环帧（scripts/generate-flow-frames.py，精确移植 HarnessBackground.metal
 *     + 实机校准 1.85x 曝光），ImageAnimator 原生播放（250ms/帧 = 实时速度，不占 JS 线程）
 *   · 技术网格：预渲染透明位图，尺寸变化才重建
 *   · 鲸鱼点阵：iOS 同款方形点（roundedRect≈rect）、96 档颜色量化、整层 0.56 不透明度 + Screen 混合
 *   · 底部压暗渐变：clear → navy 12% → black 58%
 * 手机用 flow_loop（200×432 竖构图光弧），平板/大窗口（短边 >= 600vp，对齐 iOS
 * HarnessBackgroundStyle.resolve）用 pad_loop（240×240，harnessPadRibbons 宽幅光弧），均按 cover 铺满。
 */
interface Pixel { x: number; y: number; luminance: number; edge: number; phase: number; light: number; bucket: number; }

const PHONE_ART_ASPECT: number = 200 / 432;
const PAD_ART_ASPECT: number = 1.0;

@Component
export struct OceanBackground {
  @Prop @Watch('restart') active: boolean = true;
  /** false：外部（NativeFluidLayer XComponent）已提供原生实时流体层，隐藏帧动画并透出底层 */
  @Prop includeFluid: boolean = true;
  @Prop @Watch('restart') reduceMotion: boolean = false;
  @StorageLink('homeAnimationEnabled') @Watch('restart') homeAnimationEnabled: boolean = true;
  @StorageLink('appLifecycle') @Watch('restart') appLifecycle: string = 'foreground';
  @StorageLink('homePageVisible') @Watch('restart') homePageVisible: boolean = true;

  @State private powerSave: boolean = false;
  /** 系统电源模式（省电 601 / 超级省电 603 / 自定义省电 650）：与原生流体层同一套判定 */
  private systemPowerSave: boolean = false;
  /** 流体循环播放状态（ImageAnimator 原生逐帧，暂停时不占 CPU） */
  @State private flowPlaying: boolean = false;
  /** 平板/大窗口构图（短边 >= 600vp）：切换 pad 帧集与鲸鱼 pad 构图 */
  @State private padLayout: boolean = false;
  /** 流体帧显示尺寸：按帧画幅比例 cover 铺满画布（不拉伸） */
  @State private flowW: number = 0;
  @State private flowH: number = 0;
  private whaleDrawnW: number = 0;
  private whaleDrawnH: number = 0;
  private bg: CanvasRenderingContext2D = new CanvasRenderingContext2D(new RenderingContextSettings(true));
  private whale: CanvasRenderingContext2D = new CanvasRenderingContext2D(new RenderingContextSettings(true));

  private pixels: Pixel[] = [];
  private drawOrder: Pixel[] = [];
  private bucketColors: string[] = [];
  private bucketAlphas: number[] = [];
  private canvasWidth: number = 0;
  private canvasHeight: number = 0;
  private tick: number = -1;
  private bgReady: boolean = false;
  private whaleReady: boolean = false;
  /** 静态背景层（网格/点阵）预渲染位图：尺寸变化才重建，其余时间每帧只贴图 */
  private backdrop?: ImageBitmap = undefined;
  private backdropW: number = 0;
  private backdropH: number = 0;
  private alive: boolean = false;
  private phase: number = 0;

  aboutToAppear(): void {
    this.alive = true;
  }

  aboutToDisappear(): void {
    this.alive = false;
    this.bgReady = false;
    this.whaleReady = false;
    clearInterval(this.tick);
    this.tick = -1;
    this.backdrop?.close();
    this.backdrop = undefined;
    this.backdropW = 0;
    this.backdropH = 0;
  }

  /** 预渲染静态背景层（网格/点阵，透明底）：尺寸变化才重建，其余时间直接贴图。 */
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

  /** 静态背景层内容（透明底：网格线 + 稀疏亮点，iOS HarnessTechnicalGrid 同参数）。 */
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

  /** 底层：网格（静态，仅在尺寸变化时重绘） */
  private drawBackground(): void {
    const ctx: CanvasRenderingContext2D = this.bg;
    const w: number = this.canvasWidth;
    const h: number = this.canvasHeight;
    if (w <= 0 || h <= 0) {
      return;
    }
    ctx.clearRect(0, 0, w, h);
    ctx.save();
    this.ensureBackdrop();
    if (this.backdrop !== undefined) {
      ctx.drawImage(this.backdrop, 0, 0, w, h);
    }
    ctx.restore();
  }

  /** 上层：鲸鱼点阵（iOS HarnessWhaleField 逐粒子公式；10fps 重绘，仅 ~2000-5000 个方形点） */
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
    if (this.padLayout) {
      const aspect: number = w / Math.max(1, totalH);
      const wideProgress: number = Math.min(1, Math.max(0, (aspect - 0.65) / 0.75));
      square = Math.min(Math.max(w * 1.15, totalH * 0.48), totalH * 1.12) * 0.82;
      cx = w * (0.55 + 0.05 * wideProgress);
      cy = totalH * (0.34 + 0.12 * wideProgress);
      motionScale = Math.min(2, Math.max(1, square / 460));
      driftXBase = 1.8;
      driftYBase = 1.7;
      baseDot = Math.min(2.4, Math.max(0.8, square / 360));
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

    // 按 bucket 排序后分组填充：fillStyle/globalAlpha 每帧只切换 ~96 次（12 档光照 × 8 档亮度）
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
        // iOS shimmer：alpha = (0.10 + lum*0.38) * (0.90 + 0.10*sin(t*1.5 + x*15 + y*9))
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
      // iOS 用 dotSize*0.18 圆角的圆角矩形（方形点），粒径 2-4vp 时圆角为亚像素，rect 视觉等价
      ctx.rect(x - dotSize * 0.5, y - dotSize * 0.5, dotSize, dotSize);
    }
    if (pathOpen) {
      ctx.fill();
    }
    ctx.globalAlpha = 1;
    ctx.restore();
  }

  private smoothstep(a: number, b: number, value: number): number {
    const x: number = Math.max(0, Math.min(1, (value - a) / (b - a)));
    return x * x * (3 - 2 * x);
  }

  private sample(): void {
    // 平板/大窗口用 100x100 细密粒子（对齐 iOS WhaleParticleMask.particles(for:)）
    const source: number[][] = this.padLayout ? WHALE_PIXELS_PAD : WHALE_PIXELS_IOS;
    this.pixels = source.map((point: number[]): Pixel => ({
      x: point[0], y: point[1], luminance: point[2], edge: point[3],
      phase: point[4], light: point[5], bucket: 0
    }));
    // 颜色/透明度量化：12 档光照 × 8 档亮度 = 96 档（iOS 逐粒子精确色，量化误差 <= 0.04，视觉不可辨）
    const colorLut: string[] = [];
    const alphaLut: number[] = [];
    this.pixels.forEach((pixel: Pixel) => {
      const lightLevel: number = Math.min(11, Math.max(0, Math.floor(pixel.light * 12)));
      const lumLevel: number = Math.min(7, Math.max(0, Math.floor(pixel.luminance * 8)));
      const bucket: number = lightLevel * 8 + lumLevel;
      pixel.bucket = bucket;
      if (colorLut[bucket] === undefined) {
        const light: number = (lightLevel + 0.5) / 12;
        const lum: number = (lumLevel + 0.5) / 8;
        colorLut[bucket] = 'rgb(' + Math.round((0.73 + 0.15 * light) * 255) + ',' +
          Math.round((0.79 + 0.12 * light) * 255) + ',' + Math.round((0.92 + 0.08 * light) * 255) + ')';
        // iOS：alpha = 0.10 + lum*0.38（整层 0.56 不透明度由 Canvas .opacity(0.56) 承担）
        alphaLut[bucket] = 0.10 + lum * 0.38;
      }
    });
    this.bucketColors = colorLut;
    this.bucketAlphas = alphaLut;
    this.drawOrder = this.pixels.slice().sort((a: Pixel, b: Pixel) => a.bucket - b.bucket);
  }

  /** 低电量（<=20% 且未充电）：首页光带/鲸鱼静止，功耗降到静态壁纸水平 */
  private refreshPowerSave(): void {
    try {
      const soc: number = batteryInfo.batterySOC;
      const charging: boolean = batteryInfo.chargingStatus === batteryInfo.BatteryChargeState.ENABLE
        || batteryInfo.chargingStatus === batteryInfo.BatteryChargeState.FULL;
      this.powerSave = soc > 0 && soc <= 20 && !charging;
    } catch (err) {
      this.powerSave = false;
    }
    // 跟随系统的省电 / 超级省电 / 自定义省电
    try {
      const mode: number = power.getPowerMode();
      this.systemPowerSave = mode === 601 || mode === 603 || mode === 650;
    } catch (err) {
      this.systemPowerSave = false;
    }
  }

  private restart(): void {
    this.refreshPowerSave();
    clearInterval(this.tick);
    this.tick = -1;
    const animating: boolean = this.isAnimating();
    this.flowPlaying = animating;
    if (this.whaleDrawnW !== this.canvasWidth || this.whaleDrawnH !== this.canvasHeight) {
      if (this.whaleReady) {
        this.sample();
        this.drawWhale();
        this.whaleDrawnW = this.canvasWidth;
        this.whaleDrawnH = this.canvasHeight;
      }
    }
    if (!animating || !this.whaleReady) {
      return;
    }
    // 鲸鱼逐帧：尾巴摆动 + 点阵光影闪烁（约 10fps，仅约 2000-5000 个点，开销很小）
    let last: number = Date.now();
    let powerTick: number = 0;
    this.tick = setInterval(() => {
      if (!this.alive) {
        return;
      }
      if (!this.isAnimating()) {
        clearInterval(this.tick);
        this.tick = -1;
        this.flowPlaying = false;
        return;
      }
      const now: number = Date.now();
      const delta: number = (now - last) / 1000;
      last = now;
      this.phase = (this.phase + delta) % 4096;
      this.drawWhale();
      powerTick++;
      if (powerTick % 100 === 0) {
        this.refreshPowerSave();
      }
    }, 100);
  }

  private isAnimating(): boolean {
    return this.alive && this.active && this.homeAnimationEnabled && !this.reduceMotion &&
      this.appLifecycle === 'foreground' && this.homePageVisible && !this.powerSave && !this.systemPowerSave;
  }

  build() {
    Stack() {
      // 底层：流体光带——离线渲染好的循环帧，由 ImageAnimator 原生播放（不占 JS 主线程）。
      // 帧画幅与画布不同比时按 cover 铺满（等比放大居中，不拉伸光弧）
      if (this.includeFluid) {
        Stack() {
          ImageAnimator()
            .images(this.padLayout ? PAD_FLOW_LOOP_FRAMES : FLOW_LOOP_FRAMES)
            .iterations(-1)
            .width(this.flowW > 0 ? this.flowW : '100%')
            .height(this.flowH > 0 ? this.flowH : '100%')
            .state(this.flowPlaying ? AnimationStatus.Running : AnimationStatus.Paused)
            .hitTestBehavior(HitTestMode.None)
            .accessibilityLevel('no')
        }
        .width('100%')
        .height('100%')
      }

      // 网格层（静态，画一次）
      Canvas(this.bg)
        .width('100%')
        .height('100%')
        .onReady(() => {
          this.bgReady = true;
          this.drawBackground();
        })
        .hitTestBehavior(HitTestMode.None)
        .accessibilityLevel('no')

      // 上层：鲸鱼点阵。iOS 同款整层 0.56 不透明度 + Screen 混合（work 模式），
      // 点为方形（roundedRect），与流体光带 screen 叠加后透出深海底色
      Canvas(this.whale)
        .width('100%')
        .height('100%')
        .opacity(0.56)
        .blendMode(BlendMode.SCREEN)
        .onReady(() => {
          this.whaleReady = true;
          this.sample();
          this.drawWhale();
          this.whaleDrawnW = this.canvasWidth;
          this.whaleDrawnH = this.canvasHeight;
          this.restart();
        })
        .hitTestBehavior(HitTestMode.None)
        .accessibilityLevel('no')

      // 底部压暗（iOS LinearGradient：clear → navy 12% → black 58%）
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
      // iOS HarnessBackgroundStyle.resolve：isPad || min(w,h) >= 600 → pad 构图
      this.padLayout = Math.min(w, h) >= 600;
      // 帧集画幅 cover 铺满：等比放大到完全覆盖画布，居中裁切
      const artAspect: number = this.padLayout ? PAD_ART_ASPECT : PHONE_ART_ASPECT;
      if (w / Math.max(1, h) >= artAspect) {
        this.flowW = w;
        this.flowH = w / artAspect;
      } else {
        this.flowW = h * artAspect;
        this.flowH = h;
      }
      if (this.whaleReady) {
        this.sample();
        this.drawWhale();
        this.whaleDrawnW = w;
        this.whaleDrawnH = h;
      }
      if (this.bgReady) {
        this.drawBackground();
      }
    })
    .backgroundColor(this.includeFluid ? '#061724' : Color.Transparent)
  }
}

import { BotLiveMark, MarkFrame, MarkLook, MarkPose, characterDef, drawMarkFrame, seedOf } from '../avatar/live';
import { MARGIN } from '../avatar/stage';

/**
 * 动态 Bot 头像（LiveMark）：平面头像之上叠加一层 Canvas，
 * 引擎（avatar/）就绪后接管绘制——转身、眨眼、弹跳、彩带；
 * 照片头像没有可转的模型，整体做平移/压缩/侧倾。
 * 静息时只显示平面头像（Canvas 隐藏），首帧动作后才亮起画布。
 */
@Component
export struct LiveMarkView {
  /** 外形 id（avatar/characters.ts 的 SHAPES 键） */
  @Prop @Watch('onInputs') shape: string = 'gumdrop';
  /** 配色（avatar/inks.ts 的颜色名或 #rrggbb） */
  @Prop @Watch('onInputs') color: string = 'gray';
  /** 头像自身边长（vp），画布向四周多出 MARGIN */
  @Prop @Watch('onInputs') markSize: number = 44;
  /** 引擎状态（markStateOf 的结果，如 idle / working / thinking / done） */
  @Prop @Watch('onInputs') state: string = 'idle';
  /** 静息时也眨眼 / 环顾 / 小动作（活跃档） */
  @Prop @Watch('onInputs') live: boolean = false;
  /** 平面头像：SVG = 角色平面图（画布就绪后接替），照片 = 整体移动 */
  @Prop @Watch('onInputs') image: string = '';
  /** 引擎种子的来源（Bot id），保证每台设备节奏一致 */
  @Prop @Watch('onInputs') seedKey: string = '';
  /** 是否在屏幕上（列表滚动出屏时暂停） */
  @Prop @Watch('onVisible') shown: boolean = true;
  @StorageProp('isDark') @Watch('onDark') dark: boolean = false;

  /** rest: 只显示平面头像；pose: 照片整体移动；shapes: 画布接管 */
  @State frameKind: string = 'rest';
  @State poseX: number = 0;
  @State poseY: number = 0;
  @State poseRoll: number = 0;
  @State poseSx: number = 1;
  @State poseSy: number = 1;

  private settings: RenderingContextSettings = new RenderingContextSettings(true);
  private ctx: CanvasRenderingContext2D = new CanvasRenderingContext2D(this.settings);
  private mark: BotLiveMark | null = null;
  private markKey: string = '';

  aboutToAppear(): void {
    this.rebuild();
  }

  aboutToDisappear(): void {
    this.mark?.destroy();
    this.mark = null;
  }

  /** 照片头像（非 SVG）：没有可转的模型，整体移动 */
  private photo(): boolean {
    return this.image.length > 0 && !this.image.startsWith('data:image/svg');
  }

  private makeKey(): string {
    return this.photo() ? `image:${this.image}` : `${this.shape}|${this.seedKey}`;
  }

  private rebuild(): void {
    this.mark?.destroy();
    this.mark = null;
    this.frameKind = 'rest';
    this.markKey = this.makeKey();
    const photo: boolean = this.photo();
    const def: object | null = photo ? null : characterDef(this.shape);
    const look: MarkLook = { shape: photo ? 'image' : this.shape, color: this.color };
    this.mark = new BotLiveMark({
      look: look,
      def: def,
      size: this.markSize,
      seed: seedOf(this.seedKey),
      live: this.live,
      state: this.state,
      turns: !photo && def !== null,
      visible: this.shown,
      onFrame: (frame: MarkFrame) => this.deliver(frame),
    });
  }

  /** 外形 / 头像 / 种子变了换一个 mark；颜色 / 尺寸 / 状态 / 档位原地更新 */
  private onInputs(): void {
    if (this.makeKey() !== this.markKey) {
      this.rebuild();
      return;
    }
    if (this.mark === null) {
      return;
    }
    const photo: boolean = this.photo();
    const def: object | null = photo ? null : characterDef(this.shape);
    this.mark.update(photo ? null : { shape: this.shape, color: this.color }, def,
      this.markSize, this.live, this.state);
  }

  private onVisible(): void {
    this.mark?.setVisible(this.shown);
  }

  /** 主题切换：换墨色重画一帧 */
  private onDark(): void {
    this.mark?.redraw();
  }

  private deliver(frame: MarkFrame): void {
    if (frame.kind === 'shapes') {
      this.frameKind = 'shapes';
      drawMarkFrame(this.ctx, frame, this.color, this.dark, this.markSize * (1 + 2 * MARGIN));
      return;
    }
    if (frame.kind === 'pose') {
      const pose: MarkPose | null = frame.pose;
      if (pose === null) {
        this.frameKind = 'rest';
        return;
      }
      this.frameKind = 'pose';
      this.poseX = pose.x;
      this.poseY = pose.y;
      this.poseRoll = pose.roll;
      this.poseSx = pose.sx;
      this.poseSy = pose.sy;
      return;
    }
    this.frameKind = 'rest';
  }

  build() {
    Stack() {
      if (this.image.length > 0) {
        Image(this.image)
          .width(this.markSize)
          .height(this.markSize)
          .objectFit(ImageFit.Contain)
          .translate({
            x: this.frameKind === 'pose' ? this.markSize * this.poseX / 100 : 0,
            y: this.frameKind === 'pose' ? this.markSize * this.poseY / 100 : 0
          })
          .rotate({
            angle: this.frameKind === 'pose' ? this.poseRoll : 0,
            centerX: '50%',
            centerY: '92%'
          })
          .scale({
            x: this.frameKind === 'pose' ? this.poseSx : 1,
            y: this.frameKind === 'pose' ? this.poseSy : 1,
            centerX: '50%',
            centerY: '92%'
          })
          .visibility(this.frameKind === 'shapes' ? Visibility.None : Visibility.Visible)
      }
      Canvas(this.ctx)
        .width(this.markSize * (1 + 2 * MARGIN))
        .height(this.markSize * (1 + 2 * MARGIN))
        .position({ x: -this.markSize * MARGIN, y: -this.markSize * MARGIN })
        .hitTestBehavior(HitTestMode.None)
        .visibility(this.frameKind === 'shapes' ? Visibility.Visible : Visibility.None)
    }
    .width(this.markSize)
    .height(this.markSize)
  }
}

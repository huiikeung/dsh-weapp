/**
 * EasyTier 三角动态标记（与 TailscaleMarkView 同类的「帧序列」动效）：
 *  未连接/启动中：三个顶点依次点亮 → 再从一点出发把三条边依次连上 → 短暂停住后重来；
 *  已连接：三角闭合 + 三个顶点全部实心；
 *  未启用：静态半透明三角轮廓。
 * 视口 48、顶点圆半径 4.4，按 markSize 缩放渲染。
 */
const ET_VIEWPORT: number = 48;
const ET_DOT_RADIUS: number = 4.4;
const ET_VERTEX_RADIUS: number = 13.2;
const ET_FRAME_MILLIS: number = 180;

/** 每帧点亮的顶点（0/1/2 = 上/右/左） */
const ET_DOT_FRAMES: number[][] = [
  [0], [1], [2], [0, 1, 2], [0, 1, 2], [0, 1, 2], [0, 1, 2], [0, 1, 2]
];
/** 每帧已连上的边（0=0→1, 1=1→2, 2=2→0） */
const ET_EDGE_FRAMES: number[][] = [
  [], [], [], [], [0], [0, 1], [0, 1, 2], [0, 1, 2]
];

@Component
export struct EasyTierMarkView {
  /** 是否已连上（ready） */
  @Prop @Watch('onFlagsChanged') connected: boolean = false;
  /** 是否已启用（开着但未 ready 时也播放动画） */
  @Prop @Watch('onFlagsChanged') engineEnabled: boolean = false;
  @Prop tint: string = 'rgba(255,255,255,0.85)';
  @Prop markSize: number = 18;
  /** 无论启用与否都播放动画（详情页顶部这类「一直是动图」的位置用） */
  @Prop animateAlways: boolean = false;
  @State frame: number = 0;
  private timer: number = -1;

  aboutToAppear(): void {
    this.syncTimer();
  }

  aboutToDisappear(): void {
    this.clearTimer();
  }

  onFlagsChanged(): void {
    this.syncTimer();
  }

  private clearTimer(): void {
    if (this.timer >= 0) {
      clearInterval(this.timer);
      this.timer = -1;
    }
  }

  private syncTimer(): void {
    this.clearTimer();
    if (this.connected) {
      // 已连接：定格在「三角闭合 + 三点全亮」
      return;
    }
    if (!this.engineEnabled && !this.animateAlways) {
      // 未启用且不要求常动：定格成半透明轮廓
      return;
    }
    this.timer = setInterval(() => {
      this.frame = (this.frame + 1) % ET_DOT_FRAMES.length;
    }, ET_FRAME_MILLIS);
  }

  private sizeScale(): number {
    return this.markSize / ET_VIEWPORT;
  }

  private dotSize(): number {
    return ET_DOT_RADIUS * 2 * this.sizeScale();
  }

  /** 三个顶点（等边三角形、顶点朝上） */
  private vertexX(index: number): number {
    const cx: number = ET_VIEWPORT / 2;
    const deg: number = index === 0 ? -90 : (index === 1 ? 30 : 150);
    return (cx + ET_VERTEX_RADIUS * Math.cos(deg * Math.PI / 180)) * this.sizeScale();
  }

  private vertexY(index: number): number {
    const cy: number = ET_VIEWPORT / 2;
    const deg: number = index === 0 ? -90 : (index === 1 ? 30 : 150);
    return (cy + ET_VERTEX_RADIUS * Math.sin(deg * Math.PI / 180)) * this.sizeScale();
  }

  private dotOffsetX(index: number): number {
    return this.vertexX(index) - ET_DOT_RADIUS * this.sizeScale();
  }

  private dotOffsetY(index: number): number {
    return this.vertexY(index) - ET_DOT_RADIUS * this.sizeScale();
  }

  /**
   * 三角字形在 markSize 方框里的垂直光学偏移：
   * 顶点在上方、底边两点在下方，字形实际中心比方框中心高约 3.3（48 视口单位），
   * 这里按实测上下边界算回偏移量，保证和 Tailscale 九点一样垂直居中。
   */
  private glyphOffsetY(): number {
    const scale: number = this.sizeScale();
    const radius: number = ET_DOT_RADIUS * scale;
    const top: number = this.vertexY(0) - radius;
    const bottom: number = Math.max(this.vertexY(1), this.vertexY(2)) + radius;
    return this.markSize / 2 - (top + bottom) / 2;
  }

  /** 本帧点亮的顶点：已连接全部点亮，未启用按第 3 帧（全暗轮廓）之外给全亮 */
  private litDots(): number[] {
    if (this.connected) {
      return [0, 1, 2];
    }
    if (!this.engineEnabled && !this.animateAlways) {
      return [0, 1, 2];
    }
    return ET_DOT_FRAMES[this.frame];
  }

  /** 本帧已连上的边 */
  private litEdges(): number[] {
    if (this.connected) {
      return [0, 1, 2];
    }
    if (!this.engineEnabled && !this.animateAlways) {
      return [0, 1, 2];
    }
    return ET_EDGE_FRAMES[this.frame];
  }

  private dotOpacity(index: number): number {
    if (!this.engineEnabled && !this.connected && !this.animateAlways) {
      return 0.32;
    }
    return this.litDots().indexOf(index) >= 0 ? 1 : 0.18;
  }

  private edgeOpacity(index: number): number {
    if (!this.engineEnabled && !this.connected && !this.animateAlways) {
      return 0.28;
    }
    return this.litEdges().indexOf(index) >= 0 ? 0.9 : 0;
  }

  @Builder
  edge(index: number) {
    Line()
      .startPoint([this.vertexX(index), this.vertexY(index)])
      .endPoint([this.vertexX((index + 1) % 3), this.vertexY((index + 1) % 3)])
      .stroke(this.tint)
      .strokeWidth(Math.max(1, 1.6 * this.sizeScale()))
      .opacity(this.edgeOpacity(index))
      // 边的显隐用 opacity 过渡，避免整块重排
      .animation({ duration: ET_FRAME_MILLIS - 40, curve: Curve.EaseOut })
  }

  @Builder
  dot(index: number) {
    Circle()
      .width(this.dotSize())
      .height(this.dotSize())
      .fill(this.tint)
      .opacity(this.dotOpacity(index))
      .animation({ duration: ET_FRAME_MILLIS - 40, curve: Curve.EaseOut })
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      Stack({ alignContent: Alignment.TopStart }) {
        this.edge(0)
        this.edge(1)
        this.edge(2)
      }
      .width(this.markSize)
      .height(this.markSize)

      Stack() {
        this.dot(0)
      }
      .width(this.dotSize())
      .height(this.dotSize())
      .position({ x: this.dotOffsetX(0), y: this.dotOffsetY(0) })

      Stack() {
        this.dot(1)
      }
      .width(this.dotSize())
      .height(this.dotSize())
      .position({ x: this.dotOffsetX(1), y: this.dotOffsetY(1) })

      Stack() {
        this.dot(2)
      }
      .width(this.dotSize())
      .height(this.dotSize())
      .position({ x: this.dotOffsetX(2), y: this.dotOffsetY(2) })
    }
    .width(this.markSize)
    .height(this.markSize)
    .translate({ y: this.glyphOffsetY() })
  }
}

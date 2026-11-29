import { curves, uiMaterial } from '@kit.ArkUI';
import { GLASS_LEVEL_DEFAULT, GLASS_LEVEL_KEY } from '../common/GlassMaterial';

/**
 * 沉浸光感玻璃底板（与输入条胶囊、顶栏圆钮、置底按钮同一套材质）。
 *
 * 普通组件在内容区挂 systemMaterial 不生效（日志 "Material inactive: out of scope"），
 * 只能借底部悬浮 TabBar 出材质。背板尺寸跟随内容实测值，形状按高度裁成胶囊
 * （radiusRatio = 0.5 → 半径取高度一半，矮条就是正圆）。
 *
 * 用普通 Tabs 而非 HdsTabs：HdsTabs 的 systemMaterialEffect（SystemMaterialParams）
 * 只有 materialType/materialLevel，开不了光感交互（interactive/lightEffect）；
 * Tabs 的 FloatingTabBarStyle.systemMaterial 接 uiMaterial.ImmersiveMaterial，
 * 才能开启按压弹性形变与手指流光跟随（点光源）。
 *
 * 光感交互的触发条件是「手指触摸到挂材质的组件」：材质 Tabs 必须参与命中测试，
 * 同时内容层用 HitTestMode.Transparent 放行——两层都收到触摸，
 * 点击照常走内容、形变与流光照常走材质。Tabs 保持 focusable(false) 不抢焦点。
 *
 * 整钮 Q 弹：光感材质的按压形变只作用在玻璃（边缘形变），内容在覆盖层不会跟着动，
 * 看起来就是「只有边框在动」。所以在根 Stack 上叠一层按压弹簧缩放（按压缩小、
 * 松手过冲回弹），玻璃和内容一起动。不加 clip——过冲瞬间玻璃会超出原 bounds，
 * 裁剪会把白边/高光裁掉（表现为「白边消失」）。
 *
 * 必须项：barBackgroundColor 置透明 —— TabBar 默认自带一层不透明底色，
 * 缺了圆/胶囊背后会露出带直角的深色方块。
 */
@Component
export struct HdsGlassSurface {
  @BuilderParam content: () => void;
  /** 圆角系数：0.5 = 半径取高度一半（胶囊/正圆） */
  @Prop radiusRatio: number = 0.5;
  /** 固定圆角（vp）：面板类（圆角矩形）用它，≥0 时优先于 radiusRatio */
  @Prop radiusVp: number = -1;
  /** 强制最透玻璃（ULTRA_THIN，不跟随设置档位）：大卡片不要毛玻璃感、只要光感交互时用 */
  @Prop ultraThin: boolean = false;
  /** 材质叠色（可选，非空时作为 materialColor 传给材质）：近透明白/墨色微调透明度 */
  @Prop materialTint: string = '';
  /** 材质档位（设置页可切，AppStorage 驱动，所有用本组件的地方一起变） */
  @StorageLink(GLASS_LEVEL_KEY) glassLevel: number = GLASS_LEVEL_DEFAULT;
  /** 内容实测尺寸（0 表示还没测到，先不画背板） */
  @State private boxW: number = 0;
  @State private boxH: number = 0;
  /**
   * 特效渲染面外扩（vp）：流光/形变只能在材质 Tabs 节点范围内渲染，
   * 节点齐平玻璃时，光一到玻璃左/右/底边缘就被节点边界齐平切掉（「两侧和底部被切割」）。
   * 四边外扩渲染面，玻璃条仍锚在原视觉位置：
   *   节点宽 = boxW + 2×sidePad、高 = boxH + renderPad + bottomPad，
   *   玻璃用 barSideMargin/barBottomMargin 推回原位，
   *   负 margin（四边）抵消布局占位——组件占地不变（14 处调用点零影响），
   *   但特效多出四周 pad 的渲染空间。
   */
  private renderPad: number = 16;
  private sidePad: number = 16;
  private bottomPad: number = 16;
  /** 按压中：驱动整钮（玻璃+内容）弹簧缩放，Q 弹 */
  @State private pressed: boolean = false;

  /**
   * 档位映射到材质厚薄（uiMaterial 没有 quality 档位，只有厚度样式）。
   * 玻璃要「透」：流畅/自适应用最透的 ULTRA_THIN，轻柔 THIN，
   * 精美保留最厚的 REGULAR（毛玻璃感最强）。
   */
  private materialStyle(): uiMaterial.ImmersiveStyle {
    if (this.ultraThin) {
      return uiMaterial.ImmersiveStyle.ULTRA_THIN;
    }
    if (this.glassLevel === 0) {
      return uiMaterial.ImmersiveStyle.REGULAR;
    }
    if (this.glassLevel === 1) {
      return uiMaterial.ImmersiveStyle.THIN;
    }
    return uiMaterial.ImmersiveStyle.ULTRA_THIN;
  }

  /** 沉浸材质实例：可选叠色（materialTint 非空时作为 materialColor 传入）。
   *  interactive（材质按压形变）+ lightEffect（手指流光）都开：
   *  按压 Q 弹的手感主要来自材质形变，关掉会「Q 弹没了」。 */
  private immersiveMaterial(): uiMaterial.ImmersiveMaterial {
    if (this.materialTint.length > 0) {
      return new uiMaterial.ImmersiveMaterial({
        style: this.materialStyle(),
        materialColor: this.materialTint,
        applyShadow: false,
        interactive: true,
        lightEffect: {},
      });
    }
    return new uiMaterial.ImmersiveMaterial({
      style: this.materialStyle(),
      applyShadow: false,
      interactive: true,
      lightEffect: {},
    });
  }

  @Builder
  emptyTab() {
    Column().width(1).height(1).opacity(0).hitTestBehavior(HitTestMode.None)
  }

  build() {
    Stack() {
      if (this.boxW >= 1 && this.boxH >= 1) {
        Tabs({ barPosition: BarPosition.End, index: 0 }) {
          TabContent() {
            Column().width(1).height(1).opacity(0).hitTestBehavior(HitTestMode.None)
          }
          .tabBar(this.emptyTab())
        }
        .barMode(BarMode.Fixed)
        .scrollable(false)
        // 小艺同款三条件：横向 + 底部 + 浮在内容之上（缺一材质不生效）
        .vertical(false)
        .barOverlap(true)
        .barFloatingStyle({
          adaptToHandedness: false,
          barSideMargin: this.sidePad,
          barBottomMargin: this.bottomPad,
          barWidth: { smallBarWidth: this.boxW, mediumBarWidth: this.boxW, largeBarWidth: this.boxW },
          // 玻璃上方留一块透明 mask 区：材质（流光/形变）的渲染面不止玻璃本身，
          // maskHeight 0 时特效一到玻璃边就被节点边界切断（黑边切割感）。
          // maskColor 全透明 → 区域存在但不可见，不额外叠一层看得见的渐变。
          maskHeight: 24,
          maskColor: '#00000000',
          systemMaterial: this.immersiveMaterial()
        })
        .barHeight(this.boxH)
        .width(this.boxW + this.sidePad * 2)
        // 节点四边比玻璃大 pad（玻璃条用 barSide/barBottomMargin 锚回原位，位置不变），
        // 负 margin 抵消多出的占位：Stack 实测尺寸仍是玻璃大小。
        .height(this.boxH + this.renderPad + this.bottomPad)
        .margin({
          top: -this.renderPad,
          left: -this.sidePad,
          right: -this.sidePad,
          bottom: -this.bottomPad
        })
        // TabBar 自带不透明底色：清掉，否则圆/胶囊背后会露出带直角的深色方块
        .barBackgroundColor('#00000000')
        // 材质节点要收到触摸才会触发光感交互（流光跟随/按压形变）；
        // 只拦事件不抢焦点，内容层的点击不受影响
        .hitTestBehavior(HitTestMode.Default)
        .focusable(false)
      }
      Column() {
        this.content()
      }
      // 放行触摸到材质层：点击走内容，光感交互走材质，两层同时收到
      .hitTestBehavior(HitTestMode.Transparent)
      .onAreaChange((_old: Area, next: Area) => {
        const nw: number = Number(next.width);
        const nh: number = Number(next.height);
        if (Math.abs(nw - this.boxW) >= 1) {
          this.boxW = nw;
        }
        if (Math.abs(nh - this.boxH) >= 1) {
          this.boxH = nh;
        }
      })
    }
    .alignContent(Alignment.Center)
    // 整钮 Q 弹：按压时玻璃与内容一起缩小，松手带过冲地弹回。
    // 不加 clip —— 弹回过冲（scale > 1）时玻璃白边/高光不能被裁掉。
    .scale({
      x: this.pressed ? 0.97 : 1,
      y: this.pressed ? 0.97 : 1,
    })
    .animation({ curve: curves.springCurve(0, 1, 320, 16) })
    .onTouch((event: TouchEvent) => {
      if (event.type === TouchType.Down) {
        this.pressed = true;
      } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
        this.pressed = false;
      }
    })
  }
}

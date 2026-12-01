import { curves } from '@kit.ArkUI';

/**
 * 自绘玻璃（Bot 首页卡片同款）+ 按压 Q 弹。
 *
 * 玻璃本体与 Bot 首页 chiefCard / 「与 X 聊聊」卡同一套：
 * 透明底 + backdropBlur(10) + 发丝描边 + 外层投影（投影只挂未裁剪的根节点，
 * 挂 clip 节点上会被裁掉）。首页恒为深海深色背景，默认用深色 token。
 *
 * 按压 Q 弹：根节点弹簧缩放（springCurve 过冲回弹），玻璃与内容一起动，
 * 根节点不加 clip（过冲瞬间白边/高光不能被裁）。
 *
 * 尺寸完全由内容决定：内容给 width('100%') 就撑满，不给就按内容收缩。
 * 注意：自定义组件实例不能链属性（margin 等），须用 Stack/Column 包裹后挂在包裹层。
 */
@Component
export struct PressLightGlass {
  @BuilderParam content: () => void;
  /** 圆角（vp）：卡片 21/19、圆钮 24.5、胶囊给 999（超出高度自动截半） */
  @Prop radiusVp: number = 21;
  /** 按压缩放（Q 弹幅度） */
  @Prop pressScale: number = 0.97;
  /** 发丝描边颜色 */
  @Prop hairline: string = 'rgba(255,255,255,0.16)';
  /** 投影颜色 */
  @Prop shadowColor: string = 'rgba(0,0,0,0.45)';
  /** 按压中：整块（玻璃+内容）弹簧缩放 */
  @State private pressed: boolean = false;
  /** 整体隐去（菜单打开时）：连玻璃描边一起淡出，避免只剩一个空边框 */
  @Prop dimmed: boolean = false;

  build() {
    Column() {
      Stack() {
        this.content()
      }
      .backgroundColor(Color.Transparent)
      .backdropBlur(10)
      .clip(true)
      .borderRadius(this.radiusVp)
      .border({ width: 1, color: this.hairline })
    }
    .borderRadius(this.radiusVp)
    .shadow({ radius: 14, color: this.shadowColor, offsetX: 0, offsetY: 6 })
    .opacity(this.dimmed ? 0 : 1)
    // 按压 Q 弹：整块玻璃+内容一起缩小，松手过冲回弹。
    // 缩放动画走 animateTo（按下/松手各注入一次弹簧）
    .scale({
      x: this.pressed ? this.pressScale : 1,
      y: this.pressed ? this.pressScale : 1,
    })
    .onTouch((event: TouchEvent) => {
      if (event.type === TouchType.Down) {
        this.getUIContext().animateTo({ curve: curves.springCurve(0, 1, 320, 16) }, () => {
          this.pressed = true;
        });
      } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
        this.getUIContext().animateTo({ curve: curves.springCurve(0, 1, 320, 16) }, () => {
          this.pressed = false;
        });
      }
    })
  }
}

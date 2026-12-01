import { batteryInfo } from '@kit.BasicServicesKit';
import { setFluidPaused, setFluidTablet } from 'libharness_bg.so';

/**
 * 首页原生流体背景层：XComponent(surface) 驱动 libharness_bg.so 实时 GLES3 渲染。
 * 与 iOS 同一时刻呈现一致的流体相位与颜色演化（fp32 哈希 + 2001 纪元墙钟时钟），
 * 暂停语义对齐 OceanBackground.isAnimating；surface 销毁（退后台）时原生线程自行退出。
 * 放在 OceanBackground(includeFluid: false) 之下，网格/鲸鱼/底部渐变仍由 ArkTS 层绘制。
 */
@Component
export struct NativeFluidLayer {
  @Prop @Watch('applyFluidState') active: boolean = true;
  @StorageLink('homeAnimationEnabled') @Watch('applyFluidState') homeAnimationEnabled: boolean = true;
  @StorageLink('appLifecycle') @Watch('applyFluidState') appLifecycle: string = 'foreground';
  @StorageLink('homePageVisible') @Watch('applyFluidState') homePageVisible: boolean = true;
  /** 平板/大窗口构图（短边 >= 600vp，对齐 iOS HarnessBackgroundStyle.resolve） */
  @State private padLayout: boolean = false;
  private powerSave: boolean = false;
  private tick: number = -1;

  aboutToAppear(): void {
    this.refreshPowerSave();
    this.applyFluidState();
    // 低电量（<=20% 且未充电）时暂停流体，功耗降到静态壁纸水平
    this.tick = setInterval(() => {
      this.refreshPowerSave();
    }, 10000);
  }

  aboutToDisappear(): void {
    clearInterval(this.tick);
    this.tick = -1;
    try {
      setFluidPaused(true);
    } catch (err) {
      // 原生渲染器不可用时静默降级
    }
  }

  private refreshPowerSave(): void {
    try {
      const soc: number = batteryInfo.batterySOC;
      const charging: boolean = batteryInfo.chargingStatus === batteryInfo.BatteryChargeState.ENABLE
        || batteryInfo.chargingStatus === batteryInfo.BatteryChargeState.FULL;
      const powerSave: boolean = soc > 0 && soc <= 20 && !charging;
      if (powerSave !== this.powerSave) {
        this.powerSave = powerSave;
        this.applyFluidState();
      }
    } catch (err) {
      this.powerSave = false;
    }
  }

  private isAnimating(): boolean {
    return this.active && this.homeAnimationEnabled && this.appLifecycle === 'foreground'
      && this.homePageVisible && !this.powerSave;
  }

  private applyFluidState(): void {
    try {
      setFluidPaused(!this.isAnimating());
      setFluidTablet(this.padLayout);
    } catch (err) {
      // 原生渲染器不可用时静默降级：底层 backgroundColor 兜底
    }
  }

  build() {
    XComponent({ id: 'harness_bg', type: XComponentType.SURFACE, libraryname: 'harness_bg' })
      .onLoad(() => {
        this.applyFluidState();
      })
      .onDestroy(() => {
      })
      .width('100%')
      .height('100%')
      .hitTestBehavior(HitTestMode.None)
      .accessibilityLevel('no')
      .onAreaChange((_before: Area, area: Area) => {
        const w: number = Number(area.width);
        const h: number = Number(area.height);
        const pad: boolean = Math.min(w, h) >= 600;
        if (pad !== this.padLayout) {
          this.padLayout = pad;
          this.applyFluidState();
        }
      })
  }
}

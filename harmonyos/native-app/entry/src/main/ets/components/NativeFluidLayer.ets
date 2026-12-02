import { batteryInfo, power } from '@kit.BasicServicesKit';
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
  /** 低电量兜底（<=20% 且未充电）：系统没开省电时也要停 */
  private powerSave: boolean = false;
  /** 系统电源模式：省电 601 / 超级省电 603 / 自定义省电 650，都要停 */
  private systemPowerSave: boolean = false;
  private tick: number = -1;

  aboutToAppear(): void {
    this.refreshPowerSave();
    this.applyFluidState();
    this.startPowerPolling();
  }

  /**
   * 电源模式轮询：只在首页可见且前台时跑。
   * 30 秒一次足够——用户切换省电模式到画面停下，最多延迟半分钟，
   * 而轮询本身（一次 IPC）比动画便宜几个数量级。
   */
  private startPowerPolling(): void {
    if (this.tick >= 0) {
      return;
    }
    this.tick = setInterval(() => {
      if (this.appLifecycle !== 'foreground' || !this.homePageVisible) {
        return;
      }
      this.refreshPowerSave();
    }, 30000);
  }

  private stopPowerPolling(): void {
    if (this.tick >= 0) {
      clearInterval(this.tick);
      this.tick = -1;
    }
  }

  aboutToDisappear(): void {
    this.stopPowerPolling();
    try {
      setFluidPaused(true);
    } catch (err) {
      // 原生渲染器不可用时静默降级
    }
  }

  private refreshPowerSave(): void {
    let changed: boolean = false;
    // ① 系统电源模式：跟随用户在设置里选的「省电 / 超级省电 / 自定义省电」。
    //    getPowerMode 返回 600 标准、601 省电、602 性能、603 超级省电、650 自定义省电；
    //    除 600/602 外一律停动画（602 性能模式反而可以继续跑）。
    try {
      const mode: number = power.getPowerMode();
      const saving: boolean = mode === 601 || mode === 603 || mode === 650;
      if (saving !== this.systemPowerSave) {
        this.systemPowerSave = saving;
        changed = true;
      }
    } catch (err) {
      // 接口不可用（低版本系统）时退回只看电量
      this.systemPowerSave = false;
    }
    // ② 电量兜底：系统没开省电、但已经很低电量且没充电时也停
    try {
      const soc: number = batteryInfo.batterySOC;
      const charging: boolean = batteryInfo.chargingStatus === batteryInfo.BatteryChargeState.ENABLE
        || batteryInfo.chargingStatus === batteryInfo.BatteryChargeState.FULL;
      const powerSave: boolean = soc > 0 && soc <= 20 && !charging;
      if (powerSave !== this.powerSave) {
        this.powerSave = powerSave;
        changed = true;
      }
    } catch (err) {
      this.powerSave = false;
    }
    if (changed) {
      this.applyFluidState();
    }
  }

  private isAnimating(): boolean {
    return this.active && this.homeAnimationEnabled && this.appLifecycle === 'foreground'
      && this.homePageVisible && !this.powerSave && !this.systemPowerSave;
  }

  private applyFluidState(): void {
    // 回到前台/首页时补测一次，避免离开期间切换过省电模式而没反映过来
    if (this.appLifecycle === 'foreground' && this.homePageVisible) {
      this.startPowerPolling();
    } else {
      this.stopPowerPolling();
    }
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

import { currentGlassMaterialLevel } from '../common/GlassMaterial';
import { HdsNavDestination, HdsTitleBarContentStyle, ScrollEffectType, hdsMaterial } from '@kit.UIDesignKit';
import { SETTINGS_MAX_WIDTH } from '../common/Responsive';
import { GatewayClient, Logger } from 'nativecore';
import { EasyTierMarkView } from '../components/EasyTierMarkView';
import { markSettingsDirty } from '../services/SettingsRefresh';
import {
  EasyTierTunnelStore,
  EasyTierSettings,
  EasyTierSuggestion,
  ET_STAGE_DISABLED,
  ET_STAGE_FAILED,
  ET_STAGE_READY,
  ET_STAGE_STARTING
} from '../services/EasyTierTunnelStore';

const EASYTIER_TITLE_BAR: HdsTitleBarContentStyle = {
  titleStyle: { mainTitleColor: $r('sys.color.font_primary') },
  menuStyle: { iconColor: $r('sys.color.icon_primary'), backgroundColor: $r('sys.color.comp_background_tertiary') }
};

/**
 * EasyTier 内嵌节点设置页。
 *
 * 与 Tailscale 内嵌隧道页保持同一形态：顶部是节点状态卡片（阶段、网络、虚拟 IP、
 * 对端数、本机转发），下面是网络配置（网络名/密钥/虚拟 IPv4/对端/监听端口）。
 * 引擎本体由 libeasytier_ohos.so 提供，缺失时页面会明确提示「引擎未构建」。
 */
@Component
export struct EasyTierPage {
  @Consume('pageStack') pageStack: NavPathStack;
  @StorageLink('isDark') isDark: boolean = false;
  @StorageLink('safeTopVp') safeTopStorage: number = 0;
  @StorageLink('easyTierStage') @Watch('onStageChanged') stage: string = ET_STAGE_DISABLED;
  @StorageLink('easyTierStageError') stageError: string = '';
  @StorageLink('easyTierNetwork') publishedNetwork: string = '';
  @StorageLink('easyTierIpv4') publishedIpv4: string = '';
  @StorageLink('easyTierPeers') publishedPeers: number = 0;
  @StorageLink('easyTierEngineInfo') engineInfo: string = '';
  @State network: string = '';
  @State secret: string = '';
  @State ipv4: string = '';
  @State peers: string = '';
  @State listenPort: string = '11010';
  /** 节点名按客户端区分（dsh-easytier-<机型>），对端在 EasyTier 里看到的就是它。 */
  @State hostname: string = '';
  @State notice: string = '';
  /** 说明气泡是否展开（bindMenu 的绑定状态）。 */
  @State hintMenuOpen: boolean = false;

  @State busy: boolean = false;
  private scroller: Scroller = new Scroller();
  private store: EasyTierTunnelStore = EasyTierTunnelStore.get();

  aboutToDisappear(): void {
    // 离开本页：通知设置页重建自己（否则返回后隧道卡片状态还是旧值）
    markSettingsDirty();
  }

  aboutToAppear(): void {
    // 进入本页先打标记：离开时设置页据此重建，避免复用旧实例导致隧道卡片状态不刷新
    markSettingsDirty();
    this.store.load();
    this.syncFromStore();
    // 之前开过就自动拉起（失败时页面上会显示原因）。
    if (this.store.enabledValue() && this.store.stageValue() === ET_STAGE_DISABLED) {
      this.store.start();
    }
  }

  onStageChanged(): void {
    if (this.stage === ET_STAGE_FAILED && this.stageError.length > 0) {
      this.notice = this.stageError;
    }
    if (this.stage === ET_STAGE_READY) {
      this.notice = '';
    }
  }

  /** 状态卡片标题：节点名称（优先页面里配置的节点名，其次已发布的 hostname） */
  private nodeNameLabel(): string {
    const configured: string = this.hostname.trim();
    if (configured.length > 0) {
      return EasyTierPage.shortNodeName(configured);
    }
    const published: string = AppStorage.get<string>('easyTierHostname') ?? '';
    if (published.length > 0) {
      return EasyTierPage.shortNodeName(published);
    }
    return 'EasyTier 内嵌节点';
  }

  /** 输入框里的名字补回约定前缀（引擎与对端用完整名）；用户自己写了前缀也不重复加 */
  private static withNodePrefix(raw: string): string {
    const name: string = raw.trim();
    if (name.length === 0) {
      return '';
    }
    const prefix: string = 'dsh-easytier-';
    return name.toLowerCase().startsWith(prefix) ? name : prefix + name;
  }

  /**
   * 节点名去掉公共前缀，只显示区分机型的那一段：
   * dsh-easytier-HUAWEI-Mate-90-Pro-Max → HUAWEI-Mate-90-Pro-Max
   * 旧版本存的紧凑写法（HUAWEIMate90ProMax）在这里按当前机型还原成带 - 的形式。
   */
  private static shortNodeName(raw: string): string {
    const name: string = raw.trim();
    const prefix: string = 'dsh-easytier-';
    if (name.toLowerCase().startsWith(prefix)) {
      const rest: string = name.substring(prefix.length).trim();
      if (rest.length > 0) {
        const slug: string = EasyTierTunnelStore.modelSlug();
        if (rest.indexOf('-') < 0 && rest.toLowerCase() === slug.replace(/-/g, '').toLowerCase()) {
          return slug;
        }
        return rest;
      }
    }
    return name;
  }

  private syncFromStore(): void {
    const settings: EasyTierSettings = this.store.settings();
    this.network = settings.network;
    this.secret = settings.secret;
    this.ipv4 = settings.ipv4;
    this.peers = settings.peers;
    this.listenPort = String(settings.listenPort);
    this.hostname = settings.hostname;
  }

  private pageBg(): string {
    return this.isDark ? '#000000' : '#F2F2F7';
  }

  private cardBg(): string {
    return this.isDark ? '#1C1C1E' : '#FFFFFF';
  }

  private textColor(): string {
    return this.isDark ? '#FFFFFF' : '#101318';
  }

  private subColor(): string {
    return this.isDark ? 'rgba(255,255,255,0.55)' : 'rgba(16,19,24,0.55)';
  }

  private dividerColor(): string {
    return this.isDark ? 'rgba(255,255,255,0.10)' : 'rgba(16,19,24,0.08)';
  }

  private accentInk(): string {
    return this.isDark ? '#8FB4F2' : '#2E6BE6';
  }

  private stageColor(): string {
    if (this.stage === ET_STAGE_READY) {
      return '#0F9D58';
    }
    if (this.stage === ET_STAGE_FAILED) {
      return '#D4545B';
    }
    if (this.stage === ET_STAGE_STARTING) {
      return '#B8860B';
    }
    return this.subColor();
  }

  private stageLabel(): string {
    if (this.stage === ET_STAGE_READY) {
      return '已连接';
    }
    if (this.stage === ET_STAGE_STARTING) {
      return '启动中';
    }
    if (this.stage === ET_STAGE_FAILED) {
      return '启动失败';
    }
    return '未启动';
  }

  private listenPortValue(): number {
    const parsed: number = Number.parseInt(this.listenPort, 10);
    return Number.isNaN(parsed) || parsed <= 0 ? 11010 : parsed;
  }

  /** 还没配置网络名或虚拟 IP：这时必须显示配置区，否则用户没地方填。 */
  private needsConfig(): boolean {
    return this.network.length === 0 || this.ipv4.length === 0;
  }

  private saveSettings(): void {
    this.store.load();
    this.store.save(this.network, this.secret, this.ipv4, this.peers, this.listenPortValue(), this.hostname);
    this.notice = '已保存。切换开关或点「启动节点」后按新配置生效。';
  }

  /**
   * 自动填写：网络名统一（两端必须一致）、虚拟 IP 取 .2、节点名按机型区分。
   * 密钥不在这里乱生成——它必须和网关一致，最优路径是扫网关的 EasyTier 二维码自动带入，
   * 或者从网关卡片复制粘贴。
   */
  private autoFill(): void {
    const suggestion: EasyTierSuggestion = EasyTierTunnelStore.suggest();
    this.network = suggestion.network;
    this.ipv4 = suggestion.ipv4;
    this.hostname = suggestion.hostname;
    this.listenPort = String(suggestion.listenPort);
    // 对端恢复成建议值（默认公共节点）：局域网里一般要手填网关地址，扫码时网关会直接带过来。
    this.peers = suggestion.peers;
    if (this.secret.length === 0) {
      this.notice = '已填好网络名「' + suggestion.network + '」、虚拟 IP「' + suggestion.ipv4 +
        '」、节点名「' + EasyTierPage.shortNodeName(suggestion.hostname) + '」。网络密钥必须和网关一致：在网关卡片点「显示」复制过来，或直接用网关二维码扫码（会自动带入）。';
    } else {
      this.notice = '已按建议填好网络名、虚拟 IP、对端与节点名；网络密钥保留原值（两端必须相同）。';
    }
  }


  /** 说明气泡：与 Tailscale 页同一套 bindMenu 菜单，避免正文越堆越长。 */
  @Builder
  hintMenuBuilder() {
    Column({ space: 8 }) {
      Text('说明')
        .fontSize(13)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.textColor())
      Text('EasyTier 以 --no-tun 用户态节点运行：不需要系统 VPN，也不改系统路由；' +
        '网关下发的 ws://<虚拟IP>:3081/ws/mobile 会被改写成 ws://127.0.0.1:18081 的本地转发。')
        .fontSize(13)
        .lineHeight(20)
        .fontColor(this.textColor())
      Text('网络密钥等同入场凭证：知道网络名与密钥的设备都能加入同一网络，并按本机身份访问网关管理接口。密钥保存在本机应用数据中，请勿与他人共享。')
        .fontSize(13)
        .lineHeight(20)
        .fontColor(this.textColor())
      Text('引擎自检：' + (this.engineInfo.length > 0 ? this.engineInfo : '读取中…'))
        .fontSize(12)
        .lineHeight(18)
        .fontColor(this.subColor())
    }
    .width(300)
    .padding(14)
  }

  @Builder
  sectionHeaderWithHint(title: string) {
    Row({ space: 4 }) {
      Text(title).fontSize(13).fontColor(this.subColor())
      Text('ⓘ')
        .fontSize(14)
        .fontColor(this.subColor())
        .padding({ left: 2, right: 8, top: 2, bottom: 2 })
        .bindMenu(this.hintMenuOpen, this.hintMenuBuilder(), {
          outlineColor: this.dividerColor(),
          outlineWidth: 1,
          onWillDisappear: () => {
            this.hintMenuOpen = false;
          },
          onDisappear: () => {
            this.hintMenuOpen = false;
          },
          onDidDisappear: () => {
            this.hintMenuOpen = false;
          }
        })
        .onClick(() => {
          this.hintMenuOpen = !this.hintMenuOpen;
        })
    }
    .width('100%')
    .justifyContent(FlexAlign.Start)
    .padding({ left: 16, right: 16, top: 18, bottom: 7 })
  }

  @Builder
  sectionHeader(title: string) {
    Text(title)
      .fontSize(13)
      .fontColor(this.subColor())
      .width('100%')
      .padding({ left: 16, right: 16, top: 18, bottom: 7 })
  }

  @Builder
  sectionFooter(text: string) {
    Text(text)
      .fontSize(12)
      .lineHeight(18)
      .fontColor(this.subColor())
      .width('100%')
      .padding({ left: 16, right: 16, top: 7 })
  }

  @Builder
  infoRow(label: string, value: string, valueColor: string) {
    Row() {
      Text(label).fontSize(13).fontColor(this.subColor())
      Blank()
      Text(value)
        .fontSize(13)
        .fontColor(valueColor)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .constraintSize({ maxWidth: '64%' })
    }
    .width('100%')
  }

  @Builder
  fieldLabel(text: string, hint: string) {
    Row() {
      Text(text).fontSize(13).fontColor(this.textColor())
      Text(hint).fontSize(11).fontColor(this.subColor()).layoutWeight(1).textAlign(TextAlign.End)
    }
    .width('100%')
    .padding({ bottom: 6 })
  }

  /** 网络配置卡片：运行中直接展开，停止状态由标题展开。 */
  @Builder
  networkConfigCard() {
                  Column({ space: 14 }) {
                    Column() {
                      this.fieldLabel('网络名称', '与网关一致')
                      TextInput({ text: this.network, placeholder: '例如 dsh-easytier' })
                        .width('100%')
                        .height(42)
                        .fontSize(14)
                        .fontColor(this.textColor())
                        .backgroundColor(this.isDark ? 'rgba(255,255,255,0.06)' : 'rgba(16,19,24,0.04)')
                        .onChange((value: string) => {
                          this.network = value;
                        })
                    }
                    .width('100%')
                    .alignItems(HorizontalAlign.Start)
    
                    Column() {
                      // 前缀 dsh-easytier- 是约定（对端统一识别），输入框只让用户改机型那一段
                      this.fieldLabel('节点名', '按客户端区分，例如 Mate60')
                      TextInput({ text: EasyTierPage.shortNodeName(this.hostname), placeholder: '机型，例如 Mate60' })
                        .width('100%')
                        .height(42)
                        .fontSize(14)
                        .fontColor(this.textColor())
                        .backgroundColor(this.isDark ? 'rgba(255,255,255,0.06)' : 'rgba(16,19,24,0.04)')
                        .onChange((value: string) => {
                          this.hostname = EasyTierPage.withNodePrefix(value);
                        })
                    }
                    .width('100%')
                    .alignItems(HorizontalAlign.Start)
    
                    Column() {
                      this.fieldLabel('网络密钥', '两端必须相同')
                      TextInput({ text: this.secret, placeholder: 'network secret' })
                        .type(InputType.Password)
                        .width('100%')
                        .height(42)
                        .fontSize(14)
                        .fontColor(this.textColor())
                        .backgroundColor(this.isDark ? 'rgba(255,255,255,0.06)' : 'rgba(16,19,24,0.04)')
                        .onChange((value: string) => {
                          this.secret = value;
                        })
                    }
                    .width('100%')
                    .alignItems(HorizontalAlign.Start)
    
                    Column() {
                      this.fieldLabel('本机虚拟 IPv4', '与网关同网段、且全网络唯一')
                      TextInput({ text: this.ipv4, placeholder: '例如 10.144.144.2' })
                        // 不能用 InputType.Number：它会把点过滤掉，显示成 101441442
                        .width('100%')
                        .height(42)
                        .fontSize(14)
                        .fontColor(this.textColor())
                        .backgroundColor(this.isDark ? 'rgba(255,255,255,0.06)' : 'rgba(16,19,24,0.04)')
                        .onChange((value: string) => {
                          this.ipv4 = value;
                        })
                      Text('同一 EasyTier 网络下每台设备的虚拟 IPv4 必须不同：主机建议 .1 / .3 / .4…，手机固定用 .2。' +
                        '确定过一次后这里不会随扫码变化。')
                        .fontSize(11)
                        .fontColor(this.subColor())
                        .margin({ top: 4 })
                    }
                    .width('100%')
                    .alignItems(HorizontalAlign.Start)
    
                    Column() {
                      this.fieldLabel('对端节点', '逗号或空格分隔')
                      TextArea({ text: this.peers, placeholder: 'tcp://public.easytier.top:11010' })
                        .width('100%')
                        .height(76)
                        .fontSize(13)
                        .fontColor(this.textColor())
                        .backgroundColor(this.isDark ? 'rgba(255,255,255,0.06)' : 'rgba(16,19,24,0.04)')
                        .onChange((value: string) => {
                          this.peers = value;
                        })
                    }
                    .width('100%')
                    .alignItems(HorizontalAlign.Start)
    
                    Column() {
                      this.fieldLabel('监听端口', 'EasyTier 隧道端口')
                      TextInput({ text: this.listenPort, placeholder: '11010' })
                        .type(InputType.Number)
                        .width('100%')
                        .height(42)
                        .fontSize(14)
                        .fontColor(this.textColor())
                        .backgroundColor(this.isDark ? 'rgba(255,255,255,0.06)' : 'rgba(16,19,24,0.04)')
                        .onChange((value: string) => {
                          this.listenPort = value;
                        })
                    }
                    .width('100%')
                    .alignItems(HorizontalAlign.Start)
    
                    // 自动填写放到底部，和保存配置挨着（字段填完再一键补默认值）
                    Row() {
                      Text('网络名两端一致，节点名按机型区分')
                        .fontSize(11)
                        .fontColor(this.subColor())
                        .layoutWeight(1)
                      Text('自动填写')
                        .fontSize(13)
                        .fontColor(this.accentInk())
                        .padding({ left: 12, right: 12 })
                        .height(32)
                        .borderRadius(16)
                        .border({ width: 1, color: this.accentInk() })
                        .onClick(() => {
                          this.autoFill();
                        })
                    }
                    .width('100%')
                    .alignItems(VerticalAlign.Center)

                    Text('保存配置')
                      .fontSize(15)
                      .fontColor(this.accentInk())
                      .height(40)
                      .width('100%')
                      .textAlign(TextAlign.Center)
                      .borderRadius(12)
                      .border({ width: 1, color: this.accentInk() })
                      .onClick(() => {
                        this.saveSettings();
                      })
                  }
                  .width('100%')
                  .padding(16)
                  .backgroundColor(this.cardBg())
                  .border({ width: 1, color: this.dividerColor() })
                  .borderRadius(14)
  }


  build() {
    HdsNavDestination() {
      Stack({ alignContent: Alignment.Top }) {
        Column() {
          Scroll(this.scroller) {
            Column() {
              // 让出原生标题栏（安全区 + 56 + 4）
              Column().width('100%').height((this.safeTopStorage > 0 ? this.safeTopStorage : 38.9) + 56 + 4)

              // ── 节点状态 ──
              this.sectionHeaderWithHint('节点状态')
              Column({ space: 12 }) {
                Row({ space: 9 }) {
                  // 三角动态标记：与设置页 / 首页主机胶囊同一套（启动中自转扫描、连上后全亮）
                  EasyTierMarkView({
                    connected: this.stage === ET_STAGE_READY,
                    engineEnabled: this.store.enabledValue() || this.stage === ET_STAGE_STARTING || this.stage === ET_STAGE_READY,
                    // 详情页顶部始终是动图（配置未开启时也播放，作为该能力的识别符号）
                    animateAlways: true,
                    tint: this.textColor(),
                    // 视觉尺寸与 Tailscale 详情页的九点标记对齐
                    // （九点铺满 48 视口，三角只占约 35/48，所以这里要同比放大）
                    markSize: 40
                  })
                  Column({ space: 2 }) {
                    Text(this.nodeNameLabel())
                      .fontSize(16)
                      .fontWeight(FontWeight.Medium)
                      .fontColor(this.textColor())
                      // 节点名（如 dsh-easytier-HUAWEIMate90ProMax）较长：允许折成两行，别被省略号截断
                      .maxLines(2)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .width('100%')
                  }
                  .alignItems(HorizontalAlign.Start)
                  .layoutWeight(1)
                  .margin({ left: 8 })
                  Text(this.stageLabel()).fontSize(12).fontColor(this.stageColor())
                }
                .width('100%')

                this.infoRow('网络', this.network.length > 0 ? this.network : '未配置',
                  this.network.length > 0 ? this.textColor() : this.subColor())
                this.infoRow('虚拟 IP', this.publishedIpv4.length > 0 ? this.publishedIpv4 : '未分配',
                  this.publishedIpv4.length > 0 ? this.textColor() : this.subColor())
                this.infoRow('对端节点', String(this.publishedPeers) + ' 个', this.textColor())
                this.infoRow('本机转发', this.stage === ET_STAGE_READY ? 'ws://127.0.0.1:18081/ws/mobile' : '未开启',
                  this.stage === ET_STAGE_READY ? '#0F9D58' : this.subColor())


                // 与 Tailscale 页一致：未运行时只有一个「启动节点」；运行中才出现「重新连接 + 停止」。
                Row({ space: 10 }) {
                  if (this.stage === ET_STAGE_READY || this.stage === ET_STAGE_STARTING) {
                    Text(this.stage === ET_STAGE_STARTING ? '启动中…' : '重新连接')
                      .fontSize(15)
                      .fontWeight(FontWeight.Medium)
                      .fontColor(this.isDark ? '#101318' : '#FFFFFF')
                      .layoutWeight(1)
                      .height(44)
                      .textAlign(TextAlign.Center)
                      .borderRadius(14)
                      .backgroundColor(this.isDark ? '#F2F3F7' : '#0B0C0E')
                      .opacity(this.busy || this.stage === ET_STAGE_STARTING ? 0.6 : 1)
                      .onClick(() => {
                        if (this.busy || this.stage === ET_STAGE_STARTING) {
                          return;
                        }
                        this.saveSettings();
                        // 先向网关要一次最新网络参数（密钥以网关为准）：网关换过密钥时
                        // 这里会自动校正并重启，不用重新扫码。
                        GatewayClient.get().requestGatewayEasytier();
                        this.notice = '正在按新配置重新连接…';
                        this.store.restart();
                      })
                    Text('停止')
                      .fontSize(15)
                      .fontColor(this.textColor())
                      .width(96)
                      .height(44)
                      .textAlign(TextAlign.Center)
                      .borderRadius(14)
                      .backgroundColor(this.isDark ? 'rgba(255,255,255,0.08)' : 'rgba(16,19,24,0.06)')
                      .onClick(() => {
                        this.store.setEnabled(false);
                        this.notice = '已停止 EasyTier 节点。';
                      })
                  } else {
                    Text('启动节点')
                      .fontSize(15)
                      .fontWeight(FontWeight.Medium)
                      .fontColor(this.isDark ? '#101318' : '#FFFFFF')
                      .width('100%')
                      .height(44)
                      .textAlign(TextAlign.Center)
                      .borderRadius(14)
                      .backgroundColor(this.isDark ? '#F2F3F7' : '#0B0C0E')
                      .opacity(this.busy ? 0.6 : 1)
                      .onClick(() => {
                        if (this.busy) {
                          return;
                        }
                        this.busy = true;
                        this.notice = '';
                        this.saveSettings();
                        // 启动前同步一次网关参数：手机端密钥过期时自动更新（无需重新扫码）
                        GatewayClient.get().requestGatewayEasytier();
                        this.store.setEnabled(true);
                        this.busy = false;
                      })
                  }
                }
                .width('100%')

                if (this.notice.length > 0 || this.stageError.length > 0) {
                  Text(this.notice.length > 0 ? this.notice : this.stageError)
                    .fontSize(12)
                    .lineHeight(18)
                    .fontColor(this.stage === ET_STAGE_FAILED ? '#D4545B' : this.subColor())
                    .width('100%')
                }
              }
              .width('100%')
              .padding(16)
              .backgroundColor(this.cardBg())
              .border({ width: 1, color: this.dividerColor() })
              .borderRadius(14)

              // ── 网络配置：运行中显示；点「停止」后整块消失（不留标题、不做展开收起）──
              // 首次使用（还没配网络名/IP）时也显示，否则没地方填。
              if (this.stage === ET_STAGE_READY || this.stage === ET_STAGE_STARTING || this.needsConfig()) {
                this.sectionHeader('网络配置')
                this.networkConfigCard()
              }

              Column().width('100%').height(28)
            }
            .width('100%')
            .padding({ left: 16, right: 16 })
          }
          .layoutWeight(1)
          .align(Alignment.Top)
          .scrollBar(BarState.Off)
          .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
          .constraintSize({ maxWidth: SETTINGS_MAX_WIDTH })
        }
        .width('100%')
        .height('100%')
        .backgroundColor(this.pageBg())
      }
    }
    .titleBar({
      avoidLayoutSafeArea: true,
      content: { title: { mainTitle: 'EasyTier 内嵌节点' } },
      style: {
        scrollEffectOpts: {
          enableScrollEffect: true,
          scrollEffectType: ScrollEffectType.GRADIENT_BLUR
        },
        systemMaterialEffect: {
          materialType: hdsMaterial.MaterialType.IMMERSIVE,
          materialLevel: currentGlassMaterialLevel()
        },
        originalStyle: { contentStyle: EASYTIER_TITLE_BAR },
        scrollEffectStyle: { contentStyle: EASYTIER_TITLE_BAR }
      }
    })
    .bindToScrollable([this.scroller])
  }
}
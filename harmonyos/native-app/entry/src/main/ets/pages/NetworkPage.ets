import { http } from '@kit.NetworkKit';
import { currentGlassLevel, currentGlassMaterialLevel } from '../common/GlassMaterial';
import { GatewayClient, SavedGateway } from 'nativecore';
import type { DiagnosticRow } from 'nativecore';
import { HdsNavDestination, HdsNavDestinationTitleMode, HdsTitleBarContentStyle, ScrollEffectType, hdsMaterial } from '@kit.UIDesignKit';
import { SETTINGS_MAX_WIDTH } from '../common/Responsive';

// 标题栏内容风格：滚动模糊生效时保持正文色标题（系统默认会切成白字）
const TITLE_BAR_CONTENT: HdsTitleBarContentStyle = {
  titleStyle: { mainTitleColor: $r('sys.color.font_primary') },
  menuStyle: { iconColor: $r('sys.color.icon_primary'), backgroundColor: $r('sys.color.comp_background_tertiary') }
};

class WsSample {
  ms: number = 0;
  ok: boolean = false;
  bytes: number = 0;
}

class NetProbe {
  url: string = '';
  label: string = '';
  ok: boolean = false;
  ms: number = 0;
  note: string = '';
}

@Component
export struct NetworkPage {
  @Consume('pageStack') pageStack: NavPathStack;
  @StorageLink('isDark') isDark: boolean = false;
  @StorageLink('safeTopVp') safeTopStorage: number = 0;
  private scroller: Scroller = new Scroller();
  @StorageLink('connectionState') connection: string = 'disconnected';
  @StorageLink('activeEndpoint') activeEndpoint: string = '';
  @StorageLink('gatewayName') gatewayName: string = '';
  @State diagOpen: boolean = false;
  @State diagHeight: number = 320;

  @State probing: boolean = false;
  @State probes: NetProbe[] = [];
  @State hint: string = '';
  @State lastPing: string = '';
  @State wsSamples: WsSample[] = [];
  @State wsTab: string = '延迟';
  private wsTimer: number = -1;
  private chartCtx: CanvasRenderingContext2D = new CanvasRenderingContext2D(new RenderingContextSettings(true));
  private chartReady: boolean = false;
  private chartW: number = 0;
  private chartH: number = 0;
  @State toastText: string = '';
  @State toastError: boolean = false;
  @State toastOpacity: number = 0;
  @State toastOffset: number = -10;
  private toastTimer: number = -1;

  aboutToAppear(): void {
    this.startWsProbe();
  }

  aboutToDisappear(): void {
    if (this.wsTimer >= 0) {
      clearInterval(this.wsTimer);
      this.wsTimer = -1;
    }
  }

  private startWsProbe(): void {
    if (this.wsTimer >= 0) {
      clearInterval(this.wsTimer);
    }
    this.wsTimer = setInterval(() => {
      this.probeOnce();
    }, 1000);
    this.probeOnce();
  }

  private probeOnce(): void {
    const one: WsSample = new WsSample();
    if (this.connection !== 'connected') {
      one.ok = false;
      this.pushWsSample(one);
      return;
    }
    const started: number = Date.now();
    GatewayClient.get().requestHost().then((frame: Object) => {
      one.ok = true;
      one.ms = Date.now() - started;
      try {
        one.bytes = JSON.stringify(frame).length;
      } catch (err) {
        one.bytes = 512;
      }
      this.pushWsSample(one);
    }).catch(() => {
      one.ok = false;
      one.ms = 0;
      this.pushWsSample(one);
    });
  }

  private pushWsSample(one: WsSample): void {
    const next: WsSample[] = this.wsSamples.slice();
    next.push(one);
    while (next.length > 60) {
      next.shift();
    }
    this.wsSamples = next;
    this.drawChart();
  }

  private okSamples(): WsSample[] {
    return this.wsSamples.filter((one: WsSample) => one.ok);
  }

  private wsRttText(): string {
    const list: WsSample[] = this.okSamples();
    if (list.length === 0) {
      return '—';
    }
    let sum: number = 0;
    for (const one of list) {
      sum += one.ms;
    }
    return Math.round(sum / list.length).toString() + ' ms';
  }

  private wsLossText(): string {
    if (this.wsSamples.length === 0) {
      return '—';
    }
    const lost: number = this.wsSamples.length - this.okSamples().length;
    return (Math.round(lost * 1000 / this.wsSamples.length) / 10).toString() + '%';
  }

  private wsJitterText(): string {
    const list: WsSample[] = this.okSamples();
    if (list.length < 2) {
      return '—';
    }
    let sum: number = 0;
    for (let i = 1; i < list.length; i++) {
      sum += Math.abs(list[i].ms - list[i - 1].ms);
    }
    return Math.round(sum / (list.length - 1)).toString() + ' ms';
  }

  private wsRxText(): string {
    const list: WsSample[] = this.okSamples();
    if (list.length === 0) {
      return '—';
    }
    let bytes: number = 0;
    for (const one of list) {
      bytes += one.bytes;
    }
    return (Math.round(bytes / Math.max(1, list.length) / 102.4) / 10).toString() + ' KiB/s';
  }

  private wsAvgValue(): number {
    const list: WsSample[] = this.okSamples();
    if (list.length === 0) {
      return 0;
    }
    let sum: number = 0;
    for (const one of list) {
      sum += one.ms;
    }
    return sum / list.length;
  }

  private wsP95Value(): number {
    const list: number[] = this.okSamples().map((one: WsSample) => one.ms).sort((a: number, b: number) => a - b);
    if (list.length === 0) {
      return 0;
    }
    const idx: number = Math.min(list.length - 1, Math.floor(list.length * 0.95));
    return list[idx];
  }

  private wsAvgText(): string {
    return this.okSamples().length > 0 ? (Math.round(this.wsAvgValue()).toString() + ' ms') : '—';
  }

  private wsP95Text(): string {
    return this.okSamples().length > 0 ? (Math.round(this.wsP95Value()).toString() + ' ms') : '—';
  }

  private wsOkCount(): string {
    return this.okSamples().length.toString();
  }

  private wsTimeoutCount(): string {
    return (this.wsSamples.length - this.okSamples().length).toString();
  }

  private wsUnit(): string {
    if (this.wsTab === '丢包') {
      return '丢包 · %';
    }
    if (this.wsTab === '抖动') {
      return '毫秒 · ms';
    }
    if (this.wsTab === '流量') {
      return 'KiB/s';
    }
    return '毫秒 · ms';
  }

  /** 当前标签下，这一根柱子的相对高度（0-1） */
  private wsTxText(): string {
    if (this.wsSamples.length === 0) {
      return '—';
    }
    return '0.0 KiB/s';
  }

  private wsPeak(): number {
    let peak: number = 0;
    for (const one of this.wsSamples) {
      const v: number = this.wsValueOf(one);
      if (v > peak) {
        peak = v;
      }
    }
    return peak;
  }

  private wsMaxText(): string {
    if (this.wsSamples.length === 0) {
      return '—';
    }
    if (this.wsTab === '丢包') {
      const lost: number = this.wsSamples.length - this.okSamples().length;
      return (Math.round(lost * 1000 / this.wsSamples.length) / 10).toString() + '%';
    }
    if (this.wsTab === '流量') {
      let rxPeak: number = 0;
      let txPeak: number = 0;
      for (const one of this.wsSamples) {
        rxPeak = Math.max(rxPeak, one.bytes);
        txPeak = Math.max(txPeak, 96);
      }
      return '接收 ' + (Math.round(rxPeak / 102.4) / 10) + ' · 发送 ' + (Math.round(txPeak / 102.4) / 10) + ' KiB/s';
    }
    if (this.wsTab === '抖动') {
      return Math.round(this.wsPeak()).toString() + ' ms';
    }
    return Math.round(this.wsPeak()).toString() + ' ms';
  }

  private wsRxHeight(one: WsSample): number {
    let peak: number = 1;
    for (const s of this.wsSamples) {
      peak = Math.max(peak, s.bytes);
    }
    return Math.max(2, Math.round(one.bytes / peak * 105));
  }

  private wsTxHeight(one: WsSample): number {
    return 12;
  }

  private wsValueOf(one: WsSample): number {
    if (this.wsTab === '丢包') {
      return one.ok ? 0 : 100;
    }
    if (this.wsTab === '抖动') {
      return one.ok ? Math.abs(one.ms - this.wsAvgValue()) : 0;
    }
    if (this.wsTab === '流量') {
      return one.bytes;
    }
    return one.ok ? one.ms : 0;
  }

  private drawChart(): void {
    if (!this.chartReady || this.chartW <= 0 || this.chartH <= 0) {
      return;
    }
    const ctx: CanvasRenderingContext2D = this.chartCtx;
    const w: number = this.chartW;
    const h: number = this.chartH;
    const padL: number = 4;
    const padR: number = 4;
    const padT: number = 8;
    const padB: number = 6;
    ctx.clearRect(0, 0, w, h);
    ctx.strokeStyle = this.isDark ? 'rgba(255,255,255,0.08)' : 'rgba(16,19,24,0.06)';
    ctx.lineWidth = 1;
    for (let i = 0; i <= 3; i++) {
      const gy: number = padT + (h - padT - padB) * i / 3;
      ctx.beginPath();
      ctx.moveTo(padL, gy);
      ctx.lineTo(w - padR, gy);
      ctx.stroke();
    }
    const list: WsSample[] = this.wsSamples;
    if (list.length < 2) {
      return;
    }
    let maxV: number = 1;
    for (const one of list) {
      const v: number = this.wsValueOf(one);
      if (v > maxV) {
        maxV = v;
      }
    }
    if (this.wsTab === '延迟') {
      maxV = Math.max(50, maxV);
    } else if (this.wsTab === '丢包') {
      maxV = 100;
    } else if (this.wsTab === '流量') {
      maxV = Math.max(maxV, 96);
    }
    const stepX: number = (w - padL - padR) / Math.max(1, list.length - 1);
    const plotH: number = h - padT - padB;
    const yOf = (v: number): number => padT + plotH * (1 - Math.min(1, v / maxV));
    const xOf = (i: number): number => padL + i * stepX;
    const drawLine = (pts: number[], color: string): void => {
      if (pts.length < 4) {
        return;
      }
      ctx.strokeStyle = color;
      ctx.lineWidth = 2;
      ctx.beginPath();
      ctx.moveTo(pts[0], pts[1]);
      for (let i = 2; i < pts.length; i += 2) {
        ctx.lineTo(pts[i], pts[i + 1]);
      }
      ctx.stroke();
    };
    if (this.wsTab === '流量') {
      const rx: number[] = [];
      const tx: number[] = [];
      for (let i = 0; i < list.length; i++) {
        rx.push(xOf(i), yOf(list[i].bytes));
        tx.push(xOf(i), yOf(96));
      }
      drawLine(tx, '#FF9F0A');
      drawLine(rx, '#2E6BE6');
    } else {
      const pts: number[] = [];
      for (let i = 0; i < list.length; i++) {
        pts.push(xOf(i), yOf(this.wsValueOf(list[i])));
      }
      drawLine(pts, this.wsTab === '丢包' ? '#FF9F0A' : '#2E6BE6');
    }
  }

  private wsBarRatio(one: WsSample): number {
    if (this.wsTab === '丢包') {
      return one.ok ? 0.06 : 1;
    }
    if (this.wsTab === '流量') {
      return Math.min(1, one.bytes / 4096);
    }
    if (this.wsTab === '抖动') {
      return Math.min(1, Math.abs(one.ms - this.wsAvgValue()) / 120);
    }
    return Math.min(1, one.ms / 400);
  }

  private wsBarHeight(one: WsSample): number {
    return Math.max(3, Math.round(this.wsBarRatio(one) * 110));
  }

  private wsBarColor(): string {
    if (this.wsTab === '丢包') {
      return '#FF9F0A';
    }
    return '#2E6BE6';
  }

  /** 诊断信息四行（自会话设置「功能」模块移入网络模块） */
  private diagnosticRows(): DiagnosticRow[] {
    let connectionLabel: string = '未连接';
    if (this.connection === 'connected') {
      connectionLabel = '已连接';
    } else if (this.connection === 'connecting') {
      connectionLabel = '连接中';
    } else if (this.connection === 'failed') {
      connectionLabel = '连接失败';
    }
    const address: string = this.activeEndpoint.length > 0 ? this.activeEndpoint : '未配置';
    return [
      { label: '连接状态', value: connectionLabel, mono: false },
      { label: '地址', value: address, mono: true },
      { label: '网关', value: this.gatewayName.length > 0 ? this.gatewayName : '—', mono: false },
      { label: '帧统计', value: GatewayClient.get().frameStatsSummary(), mono: true }
    ];
  }

  private openDiagnostics(): void {
    const rows: DiagnosticRow[] = this.diagnosticRows();
    let frameLines: number = 1;
    if (rows.length > 3) {
      const frameText: string = rows[3].value;
      frameLines = Math.ceil(frameText.length / 34);
      if (frameLines < 1) {
        frameLines = 1;
      }
      if (frameLines > 6) {
        frameLines = 6;
      }
    }
    const otherRows: number = rows.length > 3 ? 3 : rows.length;
    let estimated: number = 80 + otherRows * 46 + (24 + frameLines * 18) + 36;
    if (estimated > 620) {
      estimated = 620;
    }
    this.diagHeight = estimated;
    this.diagOpen = true;
  }

  @Builder
  diagnosticsSheet() {
    Column() {
      Row() {
        Text('诊断信息')
          .fontSize(17)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.textColor())
        Blank()
        Text('✕')
          .fontSize(16)
          .fontColor(this.subColor())
          .onClick(() => {
            this.diagOpen = false;
          })
      }
      .width('100%')
      .height(46)
      .padding({ left: 18, right: 18 })

      Scroll() {
        Column({ space: 0 }) {
          ForEach(this.diagnosticRows(), (row: DiagnosticRow, index: number) => {
            Row({ space: 12 }) {
              Text(row.label)
                .fontSize(13)
                .fontColor(this.subColor())
                .flexShrink(0)
              Text(row.value)
                .fontSize(13)
                .fontColor(this.textColor())
                .fontFamily(row.mono ? 'monospace' : '')
                .textAlign(TextAlign.End)
                .maxLines(6)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .layoutWeight(1)
            }
            .width('100%')
            .alignItems(VerticalAlign.Top)
            .padding({ top: 12, bottom: 12, left: 14, right: 14 })
            .border({
              width: { top: index > 0 ? 0.5 : 0 },
              color: this.dividerColor()
            })
          }, (row: DiagnosticRow) => row.label)
        }
        .width('100%')
        .borderRadius(12)
        .border({ width: 0.5, color: this.dividerColor() })
        .backgroundColor(this.isDark ? 'rgba(255,255,255,0.05)' : 'rgba(255,255,255,0.55)')
      }
      .width('100%')
      .padding({ left: 16, right: 16, bottom: 16 })
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
    }
    .width('100%')
  }

  private topInset(): number {
    return this.safeTopStorage > 0 ? this.safeTopStorage : 38.9;
  }

  private textColor(): string {
    return this.isDark ? '#F1F4FA' : '#101318';
  }

  private subColor(): string {
    return this.isDark ? 'rgba(241,244,250,0.62)' : 'rgba(16,19,24,0.62)';
  }

  private cardBg(): string {
    return this.isDark ? '#1C1C1E' : '#FFFFFF';
  }

  private pageBg(): string {
    return this.isDark ? '#000000' : '#F2F2F7';
  }

  private dividerColor(): string {
    return this.isDark ? 'rgba(255,255,255,0.10)' : 'rgba(16,19,24,0.07)';
  }

  private stateLabel(): string {
    if (this.connection === 'connected') {
      return '已连接';
    }
    if (this.connection === 'connecting') {
      return '连接中';
    }
    return '未连接';
  }

  private stateColor(): string {
    if (this.connection === 'connected') {
      return '#34C759';
    }
    if (this.connection === 'connecting') {
      return '#FF9F0A';
    }
    return '#8E8E93';
  }

  private portLabel(): string {
    const url: string = this.activeEndpoint.length > 0 ? this.activeEndpoint : '';
    const match: RegExpMatchArray | null = url.match(/:([0-9]{2,5})(\/|$)/);
    return match !== null && match.length > 1 ? ('Port ' + match[1]) : 'Port —';
  }

  /** ws(s)://host:port/path → http(s)://host:port/ 用于连通性探测 */
  private httpOf(wsUrl: string): string {
    let url: string = wsUrl;
    if (url.startsWith('wss://')) {
      url = 'https://' + url.substring(6);
    } else if (url.startsWith('ws://')) {
      url = 'http://' + url.substring(5);
    }
    const slash: number = url.indexOf('/', url.indexOf('://') + 3);
    return slash > 0 ? url.substring(0, slash + 1) : url + '/';
  }

  private candidates(): string[] {
    const out: string[] = [];
    const saved: SavedGateway[] = GatewayClient.get().savedGateways();
    for (const one of saved) {
      if (this.activeEndpoint.length > 0 && one.wsUrl === this.activeEndpoint && out.indexOf(one.wsUrl) < 0) {
        out.push(one.wsUrl);
      }
      const list: string[] = one.endpoints !== undefined ? one.endpoints : [];
      for (const url of list) {
        if (url.length > 0 && out.indexOf(url) < 0) {
          out.push(url);
        }
      }
    }
    if (this.activeEndpoint.length > 0 && out.indexOf(this.activeEndpoint) < 0) {
      out.unshift(this.activeEndpoint);
    }
    return out.slice(0, 8);
  }

  private probeOne(url: string): Promise<NetProbe> {
    return new Promise<NetProbe>((resolve: (p: NetProbe) => void) => {
      const item: NetProbe = new NetProbe();
      item.url = url;
      item.label = this.httpOf(url);
      const req = http.createHttp();
      const started: number = Date.now();
      req.request(item.label, {
        method: http.RequestMethod.GET,
        connectTimeout: 2500,
        readTimeout: 2500
      }).then((resp: http.HttpResponse) => {
        item.ms = Date.now() - started;
        item.ok = resp.responseCode > 0 && resp.responseCode < 500;
        item.note = item.ok ? (item.ms + ' ms') : ('HTTP ' + resp.responseCode);
        req.destroy();
        resolve(item);
      }).catch((err: Error) => {
        item.ms = Date.now() - started;
        item.ok = false;
        item.note = this.shortError(err.message);
        try {
          req.destroy();
        } catch (ignored) {
        }
        resolve(item);
      });
    });
  }

  private shortError(msg: string): string {
    if (msg.length > 40) {
      return msg.substring(0, 40) + '…';
    }
    return msg.length > 0 ? msg : '不可达';
  }

  private async runProbes(): Promise<void> {
    if (this.probing) {
      return;
    }
    const urls: string[] = this.candidates();
    if (urls.length === 0) {
      this.showToast('还没有已保存的端点，先连接一次网关', true);
      return;
    }
    this.probing = true;
    this.hint = '';
    this.probes = [];
    const results: NetProbe[] = [];
    for (const url of urls) {
      const one: NetProbe = await this.probeOne(url);
      results.push(one);
      this.probes = results.slice();
    }
    this.probing = false;
    const okCount: number = results.filter((one: NetProbe) => one.ok).length;
    this.showToast('检测完成：' + okCount + '/' + results.length + ' 个端点可达', okCount === 0);
  }

  private pingGateway(): void {
    if (this.connection !== 'connected') {
      this.showToast('未连接网关，先点「连接」', true);
      return;
    }
    const started: number = Date.now();
    GatewayClient.get().requestHost().then(() => {
      this.lastPing = (Date.now() - started) + ' ms';
      this.showToast('Ping 成功：' + this.lastPing, false);
    }).catch((err: Error) => {
      this.showToast('Ping 失败：' + this.shortError(err.message), true);
    });
  }

  /** 顶部悬浮提示：淡入 + 停留 2.6s + 淡出（与对话页一致） */
  private showToast(message: string, error: boolean = false): void {
    if (message.length === 0) {
      return;
    }
    if (this.toastTimer >= 0) {
      clearTimeout(this.toastTimer);
      this.toastTimer = -1;
    }
    this.toastText = message;
    this.toastError = error;
    this.toastOffset = -10;
    this.toastOpacity = 0;
    this.getUIContext().animateTo({ duration: 180, curve: Curve.EaseOut }, () => {
      this.toastOpacity = 1;
      this.toastOffset = 0;
    });
    this.toastTimer = setTimeout(() => {
      this.getUIContext().animateTo({ duration: 160, curve: Curve.EaseIn }, () => {
        this.toastOpacity = 0;
        this.toastOffset = -10;
      });
      setTimeout(() => {
        if (this.toastOpacity === 0) {
          this.toastText = '';
        }
      }, 200);
      this.toastTimer = -1;
    }, 2600);
  }

  @Builder
  topToast() {
    if (this.toastText.length > 0) {
      Row({ space: 9 }) {
        Text('!')
          .fontSize(12)
          .fontWeight(FontWeight.Bold)
          .fontColor('#FFFFFF')
          .width(18)
          .height(18)
          .borderRadius(9)
          .textAlign(TextAlign.Center)
          .backgroundColor(this.toastError ? '#E5533C' : '#2E6BE6')
        Text(this.toastText)
          .fontSize(13)
          .lineHeight(19)
          .fontColor(this.toastError ? (this.isDark ? '#FF9B9F' : '#C0392B') : this.textColor())
          .layoutWeight(1)
          .maxLines(3)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .constraintSize({ maxWidth: '92%' })
      .padding({ left: 14, right: 18, top: 12, bottom: 12 })
      .borderRadius(16)
      .backgroundColor(this.isDark ? 'rgba(32,34,40,0.96)' : 'rgba(255,255,255,0.97)')
      .border({
        width: 0.5,
        color: this.toastError
          ? 'rgba(235,87,87,0.38)'
          : (this.isDark ? 'rgba(255,255,255,0.12)' : 'rgba(16,19,24,0.08)')
      })
      .shadow({ radius: 18, color: this.isDark ? 'rgba(0,0,0,0.5)' : 'rgba(16,19,24,0.16)', offsetY: 4 })
      .opacity(this.toastOpacity)
      .translate({ y: this.toastOffset })
      .margin({ top: this.topInset() + 6 })
    }
  }

  build() {
    HdsNavDestination() {
      Stack({ alignContent: Alignment.Top }) {
      Column() {
        Scroll(this.scroller) {
          Column({ space: 14 }) {
            // 当前连接
            Column() {
              Row({ space: 8 }) {
                Circle().width(8).height(8).fill(this.stateColor())
                Text(this.stateLabel()).fontSize(15).fontColor(this.textColor())
                Blank()
                Text(this.portLabel()).fontSize(15).fontColor(this.subColor())
              }
              .width('100%')
              .constraintSize({ minHeight: 44 })
              .alignItems(VerticalAlign.Center)
              .padding({ left: 16, right: 16 })

              Divider().color(this.dividerColor()).strokeWidth(1).margin({ left: 16, right: 16 })
              Row() {
                Text(this.connection === 'connected' ? '重新连接' : '连接').fontSize(15).fontColor('#2E6BE6')
                Blank()
              }
              .width('100%')
              .constraintSize({ minHeight: 44 })
              .padding({ left: 16, right: 16 })
              .onClick(() => {
                GatewayClient.get().autoConnect();
              })
              Divider().color(this.dividerColor()).strokeWidth(1).margin({ left: 16, right: 16 })
              Row() {
                Text('Ping 网关').fontSize(15).fontColor('#2E6BE6')
                Blank()
                Text(this.lastPing.length > 0 ? this.lastPing : '—').fontSize(13).fontColor(this.subColor())
              }
              .width('100%')
              .constraintSize({ minHeight: 44 })
              .padding({ left: 16, right: 16 })
              .onClick(() => {
                this.pingGateway();
              })
              if (this.connection === 'connected' || this.connection === 'connecting') {
                Divider().color(this.dividerColor()).strokeWidth(1).margin({ left: 16, right: 16 })
                Row() {
                  Text('断开连接').fontSize(15).fontColor('#D4545B')
                  Blank()
                }
                .width('100%')
                .constraintSize({ minHeight: 44 })
                .padding({ left: 16, right: 16 })
                .onClick(() => {
                  GatewayClient.get().disconnect();
                })
              }
            }
            .width('100%')
            .backgroundColor(this.cardBg())
            .borderRadius(14)
            .border({ width: 1, color: this.dividerColor() })

            // WebSocket 网络检测（对齐 iOS：延迟 / 丢包 / 抖动 / 流量，最近 60 秒）
            Column() {
              Row() {
                Text('WebSocket').fontSize(21).fontWeight(FontWeight.Medium).fontColor('#2E6BE6')
                Blank()
                Text('每秒检测 · 最近 60 秒').fontSize(12.5).fontColor(this.subColor())
              }
              .width('100%')
              .padding({ left: 16, right: 16, top: 14, bottom: 12 })

              Row() {
                Column({ space: 6 }) {
                  Text('往返延迟').fontSize(13).fontColor(this.subColor())
                  Text(this.wsRttText()).fontSize(22).fontColor(this.textColor())
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)
                Column({ space: 6 }) {
                  Text('探测丢包率').fontSize(13).fontColor(this.subColor())
                  Text(this.wsLossText()).fontSize(22).fontColor(this.textColor())
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)
              }
              .width('100%')
              .padding({ left: 16, right: 16, bottom: 14 })

              Row() {
                Column({ space: 6 }) {
                  Text('延迟抖动').fontSize(13).fontColor(this.subColor())
                  Text(this.wsJitterText()).fontSize(22).fontColor(this.textColor())
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)
                Column({ space: 6 }) {
                  Text('接收速率').fontSize(13).fontColor(this.subColor())
                  Text(this.wsRxText()).fontSize(22).fontColor(this.textColor())
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)
              }
              .width('100%')
              .padding({ left: 16, right: 16, bottom: 14 })

              Row() {
                ForEach(['延迟', '丢包', '抖动', '流量'], (tab: string) => {
                  Text(tab)
                    .fontSize(14)
                    .fontColor(tab === this.wsTab ? this.textColor() : this.subColor())
                    .layoutWeight(1)
                    .height(34)
                    .textAlign(TextAlign.Center)
                    .borderRadius(17)
                    .backgroundColor(tab === this.wsTab ? (this.isDark ? '#2C2C2E' : '#FFFFFF') : Color.Transparent)
                    .onClick(() => {
                      this.wsTab = tab;
                      this.drawChart();
                    })
                }, (tab: string) => tab)
              }
              .padding(4)
              .borderRadius(21)
              .backgroundColor(this.isDark ? 'rgba(255,255,255,0.08)' : 'rgba(16,19,24,0.06)')
              .margin({ left: 28, right: 28, top: 6, bottom: 4 })

              if (this.wsSamples.length === 0) {
                Text(this.connection === 'connected' ? '等待探测结果…' : '连接网关后自动开始每秒探测')
                  .fontSize(13)
                  .fontColor(this.subColor())
                  .width('100%')
                  .padding({ left: 16, right: 16, top: 70, bottom: 70 })
              } else {
                Row() {
                  Text('最大 ' + this.wsMaxText()).fontSize(11).fontColor(this.subColor())
                  Blank()
                }
                .width('100%')
                .padding({ left: 16, right: 16, top: 8 })

                Row() {
                  ForEach(this.wsSamples, (one: WsSample, index: number) => {
                    Row({ space: 1 }) {
                      if (this.wsTab === '流量') {
                        Column()
                          .width(2)
                          .height(this.wsRxHeight(one))
                          .borderRadius(1)
                          .backgroundColor('#2E6BE6')
                        Column()
                          .width(2)
                          .height(this.wsTxHeight(one))
                          .borderRadius(1)
                          .backgroundColor('#FF9F0A')
                      } else {
                        Column()
                          .width(4)
                          .height(this.wsBarHeight(one))
                          .borderRadius(2)
                          .backgroundColor(one.ok ? this.wsBarColor() : '#FF9F0A')
                      }
                    }
                    .alignItems(VerticalAlign.Bottom)
                    .height(110)
                  }, (one: WsSample, index: number) => index.toString() + one.ms.toString())
                }
                .width('100%')
                .height(120)
                .alignItems(VerticalAlign.Bottom)
                .justifyContent(FlexAlign.SpaceBetween)
                .padding({ left: 16, right: 16, top: 6 })
              }

              Row() {
                Text('60 秒前').fontSize(12).fontColor(this.subColor())
                Blank()
                if (this.wsTab === '流量') {
                  Row({ space: 6 }) {
                    Circle().width(6).height(6).fill('#2E6BE6')
                    Text('接收').fontSize(12).fontColor(this.subColor())
                    Circle().width(6).height(6).fill('#FF9F0A').margin({ left: 8 })
                    Text('发送').fontSize(12).fontColor(this.subColor())
                  }
                } else {
                  Text(this.wsUnit()).fontSize(12).fontColor(this.subColor())
                }
                Blank()
                Text('现在').fontSize(12).fontColor(this.subColor())
              }
              .width('100%')
              .padding({ left: 16, right: 16, top: 10, bottom: 10 })

              Divider().color(this.dividerColor()).strokeWidth(1).margin({ left: 16, right: 16 })
              Column({ space: 7 }) {
                Row() {
                  Text('平均 ' + this.wsAvgText() + ' · P95 ' + this.wsP95Text())
                    .fontSize(12.5)
                    .fontColor(this.subColor())
                  Blank()
                }
                .width('100%')

                Row() {
                  Text('接收 ' + this.wsRxText() + ' · 发送 ' + this.wsTxText())
                    .fontSize(12.5)
                    .fontColor(this.subColor())
                  Blank()
                }
                .width('100%')

                Row() {
                  Text('成功 ' + this.wsOkCount() + ' / 超时 ' + this.wsTimeoutCount())
                    .fontSize(12.5)
                    .fontColor(this.subColor())
                  Blank()
                }
                .width('100%')
              }
              .width('100%')
              .padding({ left: 16, right: 16, top: 12, bottom: 14 })
            }
            .width('100%')
            .backgroundColor(this.cardBg())
            .borderRadius(14)
            .border({ width: 1, color: this.dividerColor() })

            // 诊断信息（自会话设置「功能」模块移入）
            Column({ space: 0 }) {
              Row() {
                Text('诊断信息')
                  .fontSize(15)
                  .fontColor(this.textColor())
                Blank()
                Text('›').fontSize(18).fontColor(this.subColor())
              }
              .width('100%')
              .constraintSize({ minHeight: 44 })
              .padding({ left: 16, right: 16 })
              .onClick(() => {
                this.openDiagnostics();
              })
            }
            .width('100%')
            .backgroundColor(this.cardBg())
            .borderRadius(14)
            .border({ width: 1, color: this.dividerColor() })

            if (this.hint.length > 0) {
              Text(this.hint)
                .fontSize(12.5)
                .fontColor(this.subColor())
                .width('100%')
                .textAlign(TextAlign.Center)
                .padding({ top: 2, bottom: 20 })
            }
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 4 + 56 + this.topInset(), bottom: 20 })
        }
        .layoutWeight(1)
        .align(Alignment.Top)
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
        // 平板/宽屏：设置内容居中一栏（对齐 iOS iPad 设置页）
        .constraintSize({ maxWidth: SETTINGS_MAX_WIDTH })
      }
      .width('100%')
      .height('100%')
      .backgroundColor(this.pageBg())
      .bindSheet($$this.diagOpen, this.diagnosticsSheet(), {
        height: this.diagHeight,
        dragBar: false,
        showClose: false,
        preferType: SheetType.BOTTOM,
        backgroundColor: this.isDark ? '#2E2E2E' : '#F7F8FA'
      })
      }
      this.topToast()
    }
    .titleBar({
      avoidLayoutSafeArea: true,
      content: { title: { mainTitle: '网络检测' } },
      style: {
        scrollEffectOpts: {
          enableScrollEffect: true,
          scrollEffectType: ScrollEffectType.GRADIENT_BLUR
        },
        systemMaterialEffect: {
          materialType: hdsMaterial.MaterialType.IMMERSIVE,
          materialLevel: currentGlassMaterialLevel()
        },
        originalStyle: { contentStyle: TITLE_BAR_CONTENT },
        scrollEffectStyle: { contentStyle: TITLE_BAR_CONTENT }
      }
    })
    .bindToScrollable([this.scroller])
  }

  @Builder
  actionChip(label: string, onTap: () => void) {
    Text(label)
      .fontSize(13.5)
      .fontColor('#2E6BE6')
      .padding({ left: 12, right: 12, top: 7, bottom: 7 })
      .borderRadius(999)
      .backgroundColor(this.isDark ? 'rgba(46,107,230,0.20)' : 'rgba(46,107,230,0.10)')
      .onClick(onTap)
  }
}

/**
 * 内嵌 EasyTier 节点：设置持久化 + 引擎生命周期 + 本机端口转发。
 *
 * 与 Tailscale 的轻量引擎同一形态：引擎在 App 进程内跑一个 --no-tun 节点，
 * 再由引擎把本机 127.0.0.1:<proxyPort> 的 TCP 连接转发到网关的虚拟 IP，
 * 于是网关下发的 ws://10.x.x.x:3081/ws/mobile 被改写成 ws://127.0.0.1:18081/ws/mobile，
 * 既不需要系统 VPN，也不占用 TUN。
 */
import { CredentialStore, Logger, PreferencesStore, GatewayClient } from 'nativecore';
import type { SavedGateway } from 'nativecore';
import { deviceInfo } from '@kit.BasicServicesKit';
import { EasyTierBridge, EasyTierEngineStatus } from './EasyTierBridge';

export const ET_STAGE_DISABLED: string = 'disabled';
export const ET_STAGE_STARTING: string = 'starting';
export const ET_STAGE_READY: string = 'ready';
export const ET_STAGE_FAILED: string = 'failed';

export const ET_DEFAULT_NETWORK: string = 'dsh-easytier';
export const ET_DEFAULT_SUBNET: string = '10.144.144';
// 策略：EasyTier 只用于局域网直连（同 Wi-Fi / 同一内网），蜂窝与跨网一律走 Tailscale。
// 因此默认对端不配任何公共中继；实际对端由 peersForEngine() 按当前网关的
// 局域网入口动态补一条 tcp://<网关LAN IP>:11010。
export const ET_DEFAULT_PEERS: string = '';
export const ET_DEFAULT_LISTEN_PORT: number = 11010;
export const ET_PROXY_PORT: number = 18081;

const KEY_NETWORK: string = 'easytierNetworkName';
const KEY_SECRET: string = 'easytierNetworkSecret';
const KEY_IPV4: string = 'easytierIpv4';
const KEY_PEERS: string = 'easytierPeers';
/** 已失效/不该再拨的旧默认对端（历史版本遗留，会拖慢甚至卡死蜂窝重连）。 */
const DEAD_PEER_MARKERS: string[] = [
  'public.easytier.cn',
  'public.easytier.top',
  '192.168.0.114',
  // faketcp 需要 BPF/raw TUN：macOS 网关会启动失败，华为/鸿蒙也会报错，不再下发。
  'faketcp://',
  // LAN-only 策略：历史保存的公益中继/公网节点全部剔除，蜂窝交给 Tailscale。
  '161.33.207.13'
];
const KEY_LISTEN_PORT: string = 'easytierListenPort';
const KEY_ENABLED: string = 'easytierEnabled';
const KEY_HOSTNAME: string = 'easytierHostname';
const KEY_GATEWAY_IPV4: string = 'easytierGatewayIpv4';

export interface EasyTierSettings {
  network: string;
  secret: string;
  ipv4: string;
  peers: string;
  listenPort: number;
  enabled: boolean;
  hostname: string;
}

/** 自动填写用的建议值（与网关面板同名逻辑保持一致）。 */
export interface EasyTierSuggestion {
  network: string;
  secret: string;
  ipv4: string;
  hostname: string;
  peers: string;
  listenPort: number;
}

/** ws 地址拆解结果：host/port/path 分开保存，便于只替换主机部分。 */
class WsTarget {
  host: string = '';
  port: number = 0;
  path: string = '';
}

export class EasyTierTunnelStore {
  private static instance: EasyTierTunnelStore = new EasyTierTunnelStore();

  static get(): EasyTierTunnelStore {
    return EasyTierTunnelStore.instance;
  }

  private loaded: boolean = false;
  private network: string = '';
  private secret: string = '';
  private ipv4: string = '';
  /** 网关在本 EasyTier 网络里的虚拟 IP（配对载荷带入；为空时按本机网段推 .1） */
  private gatewayIpv4: string = '';
  /** 自动切回 EasyTier 的冷却时间（避免每次 tick 都触发） */
  private lastAutoRouteAt: number = 0;
  private peers: string = ET_DEFAULT_PEERS;
  private listenPort: number = ET_DEFAULT_LISTEN_PORT;
  private enabled: boolean = false;
  /** 节点名：按客户端区分，例如 dsh-easytier-Mate60（EasyTier 用它显示对端）。 */
  private hostname: string = '';

  private stage: string = ET_STAGE_DISABLED;
  private stageError: string = '';
  private engineInfo: string = '';
  private runningIpv4: string = '';
  private peersCount: number = 0;

  private forwardKey: string = '';
  private timer: number = -1;
  private ticking: boolean = false;
  /** 是否因切到蜂窝而主动停引擎（回到 Wi-Fi 时据此恢复）。 */
  private pausedByBearer: boolean = false;

  /** 读设置并发布一次状态（App 启动时调用，可重复调用）。 */
  load(): void {
    if (!this.loaded) {
      this.loaded = true;
      const store: PreferencesStore = PreferencesStore.get();
      this.network = store.getString(KEY_NETWORK, '').trim();
      this.secret = store.getString(KEY_SECRET, '');
      this.ipv4 = store.getString(KEY_IPV4, '').trim();
      const savedPeers: string = store.getString(KEY_PEERS, ET_DEFAULT_PEERS).trim();
      // 迁移：旧默认 peers 里混着已失效的 public.easytier.* / 别人家局域网地址；
      // 保存过的旧值会覆盖新默认值，导致切蜂窝后一直对着死节点重连。这里统一清洗并落盘。
      const cleanPeers: string = EasyTierTunnelStore.sanitizePeers(savedPeers);
      this.peers = cleanPeers;
      if (cleanPeers !== savedPeers) {
        store.putString(KEY_PEERS, cleanPeers);
      }
      const savedPort: number = Number.parseInt(store.getString(KEY_LISTEN_PORT, String(ET_DEFAULT_LISTEN_PORT)), 10);
      this.listenPort = Number.isNaN(savedPort) || savedPort <= 0 ? ET_DEFAULT_LISTEN_PORT : savedPort;
      this.enabled = store.getBoolean(KEY_ENABLED, false);
      this.hostname = store.getString(KEY_HOSTNAME, '').trim();
      this.gatewayIpv4 = store.getString(KEY_GATEWAY_IPV4, '').trim();
      // 旧版本节点名把机型分隔符吃掉（dsh-easytier-HUAWEIMate90ProMax）：
      // 若正好等于「旧紧凑机型」，就迁移成带 - 的新写法并落盘
      const legacyCompact: string = ET_DEFAULT_NETWORK + '-' + EasyTierTunnelStore.modelSlug().replace(/-/g, '');
      if (this.hostname.length > 0 && this.hostname.toLowerCase() === legacyCompact.toLowerCase()) {
        this.hostname = ET_DEFAULT_NETWORK + '-' + EasyTierTunnelStore.modelSlug();
        store.putString(KEY_HOSTNAME, this.hostname);
      }
      this.engineInfo = EasyTierBridge.info();
    }
    this.publish();
  }

  /** 去掉失效的旧公共节点、去重后返回 peer 列表（为空时回落当前默认公益中继）。 */
  static sanitizePeers(raw: string): string {
    const parts: string[] = raw.split(/[,;\s]+/);
    const kept: string[] = [];
    for (const part of parts) {
      const one: string = part.trim();
      if (one.length === 0) {
        continue;
      }
      let dead: boolean = false;
      for (const marker of DEAD_PEER_MARKERS) {
        if (one.indexOf(marker) >= 0) {
          dead = true;
          break;
        }
      }
      if (!dead && kept.indexOf(one) < 0) {
        kept.push(one);
      }
    }
    return kept.length > 0 ? kept.join(',') : ET_DEFAULT_PEERS;
  }

  available(): boolean {
    return EasyTierBridge.available();
  }

  engineInfoText(): string {
    return this.engineInfo;
  }

  stageValue(): string {
    return this.stage;
  }

  stageErrorValue(): string {
    return this.stageError;
  }

  /** 引擎自报的虚拟 IP（未启动时为空）。 */
  runningIpv4Value(): string {
    return this.runningIpv4;
  }

  peersValue(): number {
    return this.peersCount;
  }

  enabledValue(): boolean {
    return this.enabled;
  }

  settings(): EasyTierSettings {
    const settings: EasyTierSettings = {
      network: this.network,
      secret: this.secret,
      ipv4: this.ipv4,
      peers: this.peers,
      listenPort: this.listenPort,
      enabled: this.enabled,
      hostname: this.hostname
    };
    return settings;
  }

  /** 机型名清洗成节点名后缀："HUAWEI Mate 60" → "Mate60"。 */
  /**
   * 机型片段：HUAWEI Mate 90 Pro Max → HUAWEI-Mate-90-Pro-Max。
   * 以前把分隔符整个吃掉（HUAWEIMate90ProMax），对端列表里读不出词边界，改成用「-」连接。
   */
  static modelSlug(): string {
    const raw: string = deviceInfo.marketName.length > 0 ? deviceInfo.marketName : deviceInfo.productModel;
    const parts: string[] = raw.replace(/[^A-Za-z0-9]+/g, ' ').trim().split(' ');
    const words: string[] = [];
    for (const part of parts) {
      if (part.length === 0) {
        continue;
      }
      words.push(part.charAt(0).toUpperCase() + part.substring(1));
    }
    return words.length > 0 ? words.join('-') : 'ohos';
  }

  /**
   * 传给引擎的对端列表：用户/网关下发的直连地址 + 公共中继兜底。
   * 在家走局域网直连最快；切到蜂窝或外部 Wi-Fi 后局域网地址不可达，
   * 公共节点保证两端在任何网络下都能自动重连——不需要手动改配置。
   */
  private peersForEngine(): string {
    const normalized: string = this.peers.replace(/[\s;]+/g, ',');
    const rawParts: string[] = normalized.split(',');
    const parts: string[] = [];
    for (const raw of rawParts) {
      const part: string = raw.trim();
      if (part.length > 0 && !parts.includes(part)) {
        parts.push(part);
      }
    }
    // 注意：不要再往对端列表里补 public.easytier.* 旧公共节点——它们已失效，
    // 补回去只会让引擎一直对着死节点重连（蜂窝下表现为「一直连不上」）。
    // 同 Wi-Fi 时补一条「网关 LAN 监听」直连对端：不走中继，延迟最低，
    // 蜂窝下这条会连接超时，但引擎会并行走公益中继。
    this.appendGatewayLanPeer(parts);
    return parts.join(',');
  }

  /** 从已保存的网关 LAN 入口推导 EasyTier 直连对端（tcp://<网关LAN IP>:11010）。 */
  private appendGatewayLanPeer(parts: string[]): void {
    try {
      const activeId: string = CredentialStore.get().activeGatewayId();
      const list: SavedGateway[] = CredentialStore.get().list();
      const saved: SavedGateway | null = list.find((item: SavedGateway) => item.id === activeId) ?? null;
      if (saved === null) {
        return;
      }
      const candidates: string[] = [saved.wsUrl];
      if (saved.endpoints !== undefined) {
        for (const one of saved.endpoints) {
          candidates.push(one);
        }
      }
      for (const url of candidates) {
        const target: WsTarget | null = this.parseWsUrl(url);
        if (target === null) {
          continue;
        }
        if (!this.isLanHost(target.host)) {
          continue;
        }
        const peer: string = 'tcp://' + target.host + ':' + String(ET_DEFAULT_LISTEN_PORT);
        if (!parts.includes(peer)) {
          parts.push(peer);
        }
        return;
      }
    } catch (err) {
      Logger.warn('easytier lan peer derive failed: ' + JSON.stringify(err));
    }
  }

  /** 是否局域网 IPv4（192.168/10/172.16-31）。 */
  private isLanHost(host: string): boolean {
    const octets: number[] = this.ipv4Octets(host);
    if (octets.length !== 4) {
      return false;
    }
    if (octets[0] === 192 && octets[1] === 168) {
      return true;
    }
    if (octets[0] === 10) {
      return true;
    }
    return octets[0] === 172 && octets[1] >= 16 && octets[1] <= 31;
  }

  /** 随机网络密钥（20 位，大小写字母 + 数字），两端要一致。 */
  static randomSecret(): string {
    const alphabet: string = 'abcdefghijkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789';
    let out: string = '';
    for (let i = 0; i < 20; i++) {
      out += alphabet.charAt(Math.floor(Math.random() * alphabet.length));
    }
    return out;
  }

  /**
   * 「自动填写」建议值：
   *  - 网络名两端必须相同 → 统一 dsh-easytier；
   *  - 节点名按客户端区分 → dsh-easytier-<机型>（网关侧是 dsh-easytier-win）；
   *  - 虚拟 IP 网关取 .1，手机取 .2。
   */
  static suggest(): EasyTierSuggestion {
    const suggestion: EasyTierSuggestion = {
      network: ET_DEFAULT_NETWORK,
      secret: EasyTierTunnelStore.randomSecret(),
      ipv4: ET_DEFAULT_SUBNET + '.2',
      hostname: ET_DEFAULT_NETWORK + '-' + EasyTierTunnelStore.modelSlug(),
      peers: '',
      listenPort: ET_DEFAULT_LISTEN_PORT
    };
    return suggestion;
  }

  /**
   * 从网关配对载荷带入网络参数（扫码即填）：网络名/密钥直接用，本机 IP 取网关 IP 的下一跳。
   * 返回 true 表示确实写入了新参数。
   */
  applyFromGateway(network: string, secret: string, gatewayIpv4: string, peers: string = ''): boolean {
    const name: string = network.trim();
    if (name.length === 0) {
      return false;
    }
    // 本机虚拟 IP「只定一次」：已有值且与网关同网段、又没和网关撞号，就一直沿用。
    // 以前每次扫码都按「网关 +1」重算，多台主机 IP 不同时手机编号会在 .2/.4 之间来回跳，
    // 在同一个 EasyTier 网络里留下多个手机节点、对端数虚高，甚至和别的主机撞号。
    let nextIpv4: string = this.ipv4.trim();
    const parts: string[] = gatewayIpv4.trim().split('.');
    if (parts.length === 4) {
      const subnetPrefix: string = parts[0] + '.' + parts[1] + '.' + parts[2] + '.';
      const sameSubnet: boolean = nextIpv4.startsWith(subnetPrefix) &&
        nextIpv4.substring(subnetPrefix.length).indexOf('.') < 0;
      const clashesWithGateway: boolean = nextIpv4 === gatewayIpv4.trim();
      if (nextIpv4.length === 0 || !sameSubnet || clashesWithGateway) {
        const last: number = Number.parseInt(parts[3], 10);
        if (!Number.isNaN(last)) {
          const candidate: number = last >= 254 ? 2 : last + 1;
          nextIpv4 = subnetPrefix + String(candidate);
        }
      }
    }
    if (parts.length === 4) {
      this.gatewayIpv4 = gatewayIpv4.trim();
      PreferencesStore.get().putString(KEY_GATEWAY_IPV4, this.gatewayIpv4);
    }
    const hostname: string = this.hostname.length > 0 ? this.hostname :
      ET_DEFAULT_NETWORK + '-' + EasyTierTunnelStore.modelSlug();
    // 网关给了直连对端就用它（同局域网可直连，不依赖公共节点），否则沿用原值。
    const nextPeers: string = peers.trim().length > 0 ? peers.trim() : this.peers;
    this.save(name, secret.trim(), nextIpv4, nextPeers, this.listenPort, hostname);
    return true;
  }
  /** 保存设置；已在运行时按新设置重启，保证地址/密钥立即生效。 */
  save(network: string, secret: string, ipv4: string, peers: string, listenPort: number,
    hostname: string = ''): void {
    this.network = network.trim();
    this.hostname = hostname.trim();
    this.secret = secret;
    this.ipv4 = ipv4.trim();
    const trimmedPeers: string = peers.trim();
    this.peers = EasyTierTunnelStore.sanitizePeers(trimmedPeers.length > 0 ? trimmedPeers : ET_DEFAULT_PEERS);
    this.listenPort = listenPort > 0 ? listenPort : ET_DEFAULT_LISTEN_PORT;
    const store: PreferencesStore = PreferencesStore.get();
    store.putString(KEY_NETWORK, this.network);
    store.putString(KEY_SECRET, this.secret);
    store.putString(KEY_IPV4, this.ipv4);
    store.putString(KEY_PEERS, this.peers);
    store.putString(KEY_LISTEN_PORT, String(this.listenPort));
    store.putString(KEY_HOSTNAME, this.hostname);
    this.publish();
    if (this.enabled && this.stage === ET_STAGE_READY) {
      this.restart();
    }
  }

  /** 总开关：开启即启动引擎，关闭即停止并断开转发。启动失败时开关回弹到关闭。 */
  setEnabled(enabled: boolean): void {
    if (!enabled) {
      this.enabled = false;
      PreferencesStore.get().putBoolean(KEY_ENABLED, false);
      this.stop();
      return;
    }
    this.enabled = true;
    this.publish();
    this.start();
    if (this.stage === ET_STAGE_FAILED) {
      // 引擎缺失 / 配置不全：不要把开关留在「已启用」，否则每次启动都会静默重试失败。
      this.enabled = false;
      PreferencesStore.get().putBoolean(KEY_ENABLED, false);
      this.publish();
    } else {
      PreferencesStore.get().putBoolean(KEY_ENABLED, true);
    }
  }

  restart(): void {
    this.stop();
    this.start();
  }

  /** 用户启用过才启动（选路时用到 EasyTier 才调用，避免无谓拉起引擎）。 */
  startIfEnabled(): void {
    this.load();
    if (!this.enabled) {
      return;
    }
    if (this.stage === ET_STAGE_READY || this.stage === ET_STAGE_STARTING) {
      return;
    }
    this.start();
  }

  /**
   * 网关下发了新的 EasyTier 参数（网络名/密钥/网关 IP）后调用：
   * 用户已启用但引擎还没就绪时，用新参数重启一次，避免「密钥过期只能重新扫码」。
   */
  restartIfEnabledNotReady(): void {
    if (!this.enabled) {
      return;
    }
    if (this.stage === ET_STAGE_READY) {
      return;
    }
    Logger.info('easytier: restart with refreshed gateway params stage=' + this.stage);
    this.restart();
  }

  /**
   * 网络切换（Wi-Fi ↔ 蜂窝、换 Wi-Fi）后调用：底层 socket 已失效，
   * 必须重建引擎让它重新 bind、重新打洞/连中继，否则会抱着死链路一直连不上。
   * 用户没启用节点时什么都不做。
   */
  onNetworkChanged(): void {
    this.load();
    if (!this.enabled) {
      return;
    }
    Logger.info('easytier: network changed, rebuilding engine');
    this.restart();
  }

  start(): void {
    this.load();
    this.engineInfo = EasyTierBridge.info();
    if (!EasyTierBridge.available()) {
      this.stage = ET_STAGE_FAILED;
      this.stageError = '引擎未构建：打包内缺少 libeasytier_ohos.so，当前无法加入 EasyTier 网络。';
      this.publish();
      Logger.warn('easytier engine unavailable: ' + this.engineInfo);
      return;
    }
    if (this.network.length === 0) {
      this.stage = ET_STAGE_FAILED;
      this.stageError = '先填写网络名称（与网关 EasyTier 卡片里的网络名称保持一致）。';
      this.publish();
      return;
    }
    if (this.ipv4.length === 0) {
      this.stage = ET_STAGE_FAILED;
      this.stageError = '先填写本机在 EasyTier 网络里的虚拟 IPv4（例如 10.144.144.2）。';
      this.publish();
      return;
    }
    this.stage = ET_STAGE_STARTING;
    this.stageError = '';
    this.publish();
    const result: string = EasyTierBridge.start(this.network, this.secret, this.ipv4, this.peersForEngine(),
      this.listenPort, this.hostname);
    Logger.info('easytier start -> ' + result);
    if (result.indexOf('OK') === 0) {
      this.stage = ET_STAGE_READY;
      this.maybeRestoreEasyTierRoute();
      this.runningIpv4 = this.ipv4;
    } else {
      this.stage = ET_STAGE_FAILED;
      this.stageError = this.humanReason(result);
      Logger.warn('easytier start failed: ' + result);
    }
    this.publish();
    this.startTimer();
  }

  /**
   * 切到蜂窝：EasyTier 是 LAN-only，蜂窝下没有可用对端，引擎继续跑纯耗电。
   * 停引擎但保留用户的「启用」设置，回 Wi-Fi 自动恢复。
   */
  pauseForCellular(): void {
    if (!this.enabled) {
      return;
    }
    if (this.stage === ET_STAGE_DISABLED) {
      return;
    }
    this.pausedByBearer = true;
    Logger.info('easytier pause on cellular (LAN-only policy)');
    this.stop();
  }

  /** 回到 Wi-Fi：如果因蜂窝暂停过（且用户仍启用），恢复引擎。 */
  resumeAfterCellular(): void {
    if (!this.enabled) {
      return;
    }
    if (!this.pausedByBearer) {
      if (this.stage === ET_STAGE_DISABLED) {
        this.startIfEnabled();
      }
      return;
    }
    this.pausedByBearer = false;
    Logger.info('easytier resume on wifi (was paused for cellular)');
    this.restart();
  }

  stop(): void {
    this.stopTimer();
    if (EasyTierBridge.available()) {
      const result: string = EasyTierBridge.stop();
      Logger.info('easytier stop -> ' + result);
    }
    this.forwardKey = '';
    this.runningIpv4 = '';
    this.peersCount = 0;
    this.stage = ET_STAGE_DISABLED;
    this.stageError = '';
    this.publish();
  }

  /**
   * 把网关下发的 ws 地址改写成经本机转发的地址。
   * 只改写落在本机 EasyTier 虚拟网段（同 /24）里的地址，其它地址原样交回空串。
   */
  proxyUrlFor(wsUrl: string): string {
    if (this.stage !== ET_STAGE_READY || wsUrl.length === 0) {
      return '';
    }
    const target: WsTarget | null = this.parseWsUrl(wsUrl);
    if (target === null) {
      return '';
    }
    if (!this.inEasyTierSubnet(target.host)) {
      return '';
    }
    const key: string = target.host + ':' + String(target.port);
    if (key !== this.forwardKey) {
      const result: string = EasyTierBridge.forward(ET_PROXY_PORT, target.host, target.port);
      if (result.indexOf('OK') !== 0) {
        Logger.warn('easytier forward failed ' + key + ' -> ' + result);
        return '';
      }
      this.forwardKey = key;
      Logger.info('easytier forward 127.0.0.1:' + ET_PROXY_PORT + ' -> ' + key);
    }
    return 'ws://127.0.0.1:' + String(ET_PROXY_PORT) + target.path;
  }

  /** 该地址是否已由本机 EasyTier 引擎覆盖（引擎就绪且地址在本网段内）。 */
  covers(url: string): boolean {
    if (this.stage !== ET_STAGE_READY) {
      return false;
    }
    const target: WsTarget | null = this.parseWsUrl(url);
    return target !== null && this.inEasyTierSubnet(target.host);
  }

  /**
   * 引擎就绪后：如果用户上次显式选的连接方式是 EasyTier，就自动切回隧道链路。
   * （App 重启时隧道往往还没 ready，autoConnect 只能先连局域网/公网，这里补一次切换。）
   */
  private maybeRestoreEasyTierRoute(): void {
    const preferred: string = AppStorage.get<string>('preferredRoute') ?? '';
    // 用户显式选了 Tailscale/公网/局域网时尊重选择，不抢线路；自动模式与 EasyTier 首选则允许升级。
    if (preferred !== '' && preferred !== 'easytier') {
      return;
    }
    // EasyTier 仅局域网：蜂窝/跨网不自动切（交给公网/Tailscale）。
    const bearer: string = AppStorage.get<string>('networkBearer') ?? '';
    if (bearer === 'cellular') {
      return;
    }
    const client: GatewayClient = GatewayClient.get();
    if (client.isUsingEasyTierRouteNow()) {
      return;
    }
    // 已连且当前走 Tailscale/公网时不要打断；局域网直连或未连接才自动升级到 EasyTier。
    const connection: string = AppStorage.get<string>('connectionState') ?? '';
    const currentRoute: string = AppStorage.get<string>('connectionRoute') ?? '';
    if (connection === 'connected' &&
        currentRoute !== '' && currentRoute !== 'lan' && currentRoute !== 'direct') {
      return;
    }
    // 只在「EasyTier 真的可用」时才自动切回来；引擎刚起来不代表有对端，
    // 盲目 forceRoute 会把已经连好的局域网/隧道连接打断，造成每 20 秒抖一次。
    if (!client.isEasyTierRouteUsable()) {
      return;
    }
    const now: number = Date.now();
    // 2 分钟一次：这条路径只是「隧道就绪后升级」，不该成为周期性断线源。
    if (now - this.lastAutoRouteAt < 120000) {
      return;
    }
    this.lastAutoRouteAt = now;
    Logger.info('easytier ready -> restore preferred route easytier');
    client.forceRoute('easytier');
  }

  /** 网关在本网络里的虚拟 IP：配对带入优先，否则按本机网段取 .1 */
  gatewayVirtualIp(): string {
    if (this.gatewayIpv4.length > 0) {
      return this.gatewayIpv4;
    }
    const own: number[] = this.ipv4Octets(this.ipv4);
    if (own.length !== 4) {
      return '';
    }
    return own[0] + '.' + own[1] + '.' + own[2] + '.1';
  }

  /**
   * 把当前网关 ws 地址换算成「虚拟网网关地址」（引擎 ready 时才给）。
   * 用于「连接方式 → EasyTier」切换；返回后仍由 proxyUrlFor 改写成 127.0.0.1 转发。
   */
  gatewayProxyCandidate(wsUrl: string): string {
    if (this.stage !== ET_STAGE_READY) {
      return '';
    }
    const target: WsTarget | null = this.parseWsUrl(wsUrl);
    if (target === null) {
      return '';
    }
    if (this.inEasyTierSubnet(target.host)) {
      return '';
    }
    const gateway: string = this.gatewayVirtualIp();
    if (gateway.length === 0) {
      return '';
    }
    return 'ws://' + gateway + ':' + String(target.port) + target.path;
  }

  /** 目标地址是否属于本机 EasyTier 网段（与配置的虚拟 IPv4 同 /24）。 */
  inEasyTierSubnet(host: string): boolean {
    const own: number[] = this.ipv4Octets(this.ipv4);
    const other: number[] = this.ipv4Octets(host);
    if (own.length !== 4 || other.length !== 4) {
      return false;
    }
    return own[0] === other[0] && own[1] === other[1] && own[2] === other[2];
  }

  private ipv4Octets(value: string): number[] {
    const parts: string[] = value.trim().split('.');
    if (parts.length !== 4) {
      return [];
    }
    const octets: number[] = [];
    for (const part of parts) {
      const octet: number = Number.parseInt(part, 10);
      if (Number.isNaN(octet) || octet < 0 || octet > 255) {
        return [];
      }
      octets.push(octet);
    }
    return octets;
  }

  private parseWsUrl(url: string): WsTarget | null {
    let rest: string = url.trim();
    if (rest.indexOf('ws://') !== 0) {
      return null;
    }
    rest = rest.substring('ws://'.length);
    let path: string = '';
    const slash: number = rest.indexOf('/');
    if (slash >= 0) {
      path = rest.substring(slash);
      rest = rest.substring(0, slash);
    }
    let port: number = 80;
    let host: string = rest;
    const colon: number = rest.lastIndexOf(':');
    if (colon > 0) {
      const portText: string = rest.substring(colon + 1);
      const parsedPort: number = Number.parseInt(portText, 10);
      if (Number.isNaN(parsedPort)) {
        return null;
      }
      port = parsedPort;
      host = rest.substring(0, colon);
    }
    if (host.length === 0 || port <= 0) {
      return null;
    }
    const target: WsTarget = new WsTarget();
    target.host = host;
    target.port = port;
    target.path = path.length > 0 ? path : '/ws/mobile';
    return target;
  }

  private humanReason(raw: string): string {
    if (raw.indexOf('engine-not-built') >= 0) {
      return '引擎未构建：打包内缺少 libeasytier_ohos.so。';
    }
    if (raw.indexOf('FAILED | ') === 0) {
      return raw.substring('FAILED | '.length);
    }
    return raw.length > 0 ? raw : '启动失败';
  }

  private startTimer(): void {
    this.stopTimer();
    // 5 秒一次足够：节点状态不是实时指标，能显示「已连接/对端数」即可，没必要更密。
    this.timer = setInterval(() => {
      this.tick();
    }, 5000);
  }

  private stopTimer(): void {
    if (this.timer >= 0) {
      clearInterval(this.timer);
      this.timer = -1;
    }
  }

  private tick(): void {
    if (this.ticking || this.stage === ET_STAGE_DISABLED) {
      return;
    }
    // 后台不刷新界面数据：引擎照常运行，回到前台的下一次 tick 会补上状态。
    if ((AppStorage.get<string>('appLifecycle') ?? 'foreground') === 'background') {
      return;
    }
    this.ticking = true;
    try {
      const status: EasyTierEngineStatus = EasyTierBridge.status();
      this.runningIpv4 = status.ipv4.length > 0 ? status.ipv4 : this.runningIpv4;
      this.peersCount = status.peers;
      if (status.state === 'running') {
        this.stage = ET_STAGE_READY;
      this.maybeRestoreEasyTierRoute();
        this.stageError = '';
      } else if (status.state === 'failed') {
        this.stage = ET_STAGE_FAILED;
        this.stageError = status.error.length > 0 ? status.error : '引擎报告启动失败';
      } else if (status.state === 'starting' && this.stage !== ET_STAGE_READY) {
        this.stage = ET_STAGE_STARTING;
      }
      this.publish();
    } catch (err) {
      Logger.warn('easytier tick failed: ' + (err as Error).message);
    } finally {
      this.ticking = false;
    }
  }

  private publish(): void {
    AppStorage.setOrCreate<string>('easyTierStage', this.stage);
    AppStorage.setOrCreate<string>('easyTierStageError', this.stageError);
    AppStorage.setOrCreate<string>('easyTierNetwork', this.network);
    AppStorage.setOrCreate<string>('easyTierIpv4', this.runningIpv4.length > 0 ? this.runningIpv4 : this.ipv4);
    AppStorage.setOrCreate<number>('easyTierPeers', this.peersCount);
    AppStorage.setOrCreate<boolean>('easyTierEnabled', this.enabled);
    AppStorage.setOrCreate<string>('easyTierEngineInfo', this.engineInfo);
    AppStorage.setOrCreate<string>('easyTierHostname', this.hostname);
  }
}
import { PreferencesStore, Logger, GatewayClient, CredentialStore } from 'nativecore';
import type { SavedGateway } from 'nativecore';
import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import { TsnetBridge } from './TsnetBridge';

export interface TailscaleAccountProfile {
  id: string;
  name: string;
  login: string;
  tailnet: string;
  addresses: string;
}

const KEY_ENABLED: string = 'tailscaleEnabled';
const KEY_CONTROL_URL: string = 'tailscaleControlURL';
const DEFAULT_CONTROL_URL: string = 'https://controlplane.tailscale.com';
export const TS_STAGE_DISABLED: string = 'disabled';
export const TS_STAGE_STARTING: string = 'starting';
export const TS_STAGE_NEEDS_LOGIN: string = 'needsLogin';
export const TS_STAGE_WAITING: string = 'waitingRoutes';
export const TS_STAGE_READY: string = 'ready';
export const TS_STAGE_FAILED: string = 'failed';

/**
 * 内嵌隧道状态（首页标记用）：开关打开时每 2s 轮询 Go 引擎状态并发布到 AppStorage。
 * 与 TailscalePage 的页面状态互不影响（页面有更细的登录/peers 逻辑）。
 */
export class TailscaleTunnelStore {
  private static instance: TailscaleTunnelStore = new TailscaleTunnelStore();
  private timer: number = -1;
  private started: boolean = false;
  private fastStarted: boolean = false;
  private fastWasReady: boolean = false;
  private pairedIpsCache: string[] = [];
  private pairedIpsCacheAt: number = 0;
  private ensureConnectDeferred: boolean = false;
  private lastPublishAtBg: number = 0;
  private fastDebugLogged: boolean = false;
  private fastTicks: number = 0;
  private warmInited: boolean = false;
  /** 上次因换网络/回前台重建引擎的时间（防抖，避免短时间内反复重启） */
  private lastRebuildAt: number = 0;
  private fastNoStateTicks: number = 0;
  private fastRecovered: boolean = false;
  private fastStartingTicks: number = 0;
  private fastNeedsLoginTicks: number = 0;
  private loginRecoveryDone: boolean = false;
  /** account 模式卡在 NeedsLogin 时，自动改用已保存 Auth Key 的一次性标记 */
  private authKeyFallbackDone: boolean = false;
  private lastReloadAt: number = 0;
  private lastWarmAt: number = 0;
  /** 隧道就绪后自动切回首选链路的时间节流（3s） */
  private lastAutoRouteAt: number = 0;
  /** 上一次因「隧道不稳定/凭据被拒」跳过自动切路的时间（日志节流用） */
  private lastAutoRouteSkipAt: number = 0;
  private stateDir: string = '';
  private autoOpenOnce: boolean = false;
  private uiContext: common.UIAbilityContext | undefined = undefined;

  static get(): TailscaleTunnelStore {
    return TailscaleTunnelStore.instance;
  }

  /** 启动状态轮询；enabled 时顺带拉起 Go 引擎（应用启动即生效，不依赖 Tailscale 页） */
  /** 合法的 tailnet 后缀形如 tail09f60a.ts.net；解析失败（例如把登录 URL 拼进来）时必须丢弃 */
  private static isValidTailnetSuffix(value: string): boolean {
    return /^[a-z0-9-]+(\.[a-z0-9-]+)*\.ts\.net$/i.test(value);
  }

  /** 合法的 peer 短名（DNS label） */
  private static isValidPeerName(value: string): boolean {
    return /^[a-z0-9-]{1,63}$/i.test(value);
  }

  start(stateDir: string, uiContext?: common.UIAbilityContext): void {
    this.stateDir = stateDir;
    const savedSuffix: string = PreferencesStore.get().getString('tailnetDnsSuffix', '');
    if (savedSuffix.length > 0) {
      if (TailscaleTunnelStore.isValidTailnetSuffix(savedSuffix)) {
        AppStorage.setOrCreate<string>('tailnetDnsSuffix', savedSuffix);
      } else {
        // 旧版本解析 bug 会把 authURL 之类的内容写进后缀，直接清掉
        Logger.warn('drop invalid saved tailnet suffix: ' + savedSuffix.substring(0, 80));
        PreferencesStore.get().putString('tailnetDnsSuffix', '');
      }
    }
    const savedPeer: string = PreferencesStore.get().getString('tailnetGatewayPeerName', '');
    if (savedPeer.length > 0 && !TailscaleTunnelStore.isValidPeerName(savedPeer.split('.')[0])) {
      PreferencesStore.get().putString('tailnetGatewayPeerName', '');
    }
    this.uiContext = uiContext;
    if (this.timer >= 0) {
      return;
    }
    this.publish();
    this.timer = setInterval(() => {
      this.publish();
    }, 2000);
  }

  stop(): void {
    if (this.timer >= 0) {
      clearInterval(this.timer);
      this.timer = -1;
    }
  }

  /** 控制平面地址：默认官方 controlplane，用户可填自建 Headscale 等自定义域名（账号归用户自己） */
  private controlURL(): string {
    const value: string = PreferencesStore.get().getString(KEY_CONTROL_URL, '').trim();
    return value.length > 0 ? value : DEFAULT_CONTROL_URL;
  }

  /** 轻量 tsnet 引擎：首次需要授权一次，就绪后连接切到它（冷启动 1–2s） */
  private ensureFastStarted(enabled: boolean): void {
    // 用户手动「停止」后不要在轮询里自动拉起，等用户点「启动」
    if (PreferencesStore.get().getBoolean('tailscaleConnectionStopped', false)) {
      return;
    }
    if (!enabled || this.fastStarted) {
      return;
    }
    this.fastStarted = true;
    // 登录方式相互独立：account 模式不把已保存的 AuthKey 传给引擎，authKey 模式才用
    const loginMode: string = PreferencesStore.get().getString('tsnetLoginMode', 'account');
    let hostname: string = PreferencesStore.get().getString('tailscaleNodeName', '');
    if (loginMode === 'authKey') {
      // AuthKey 模式用独立节点名，避免与账号节点重名出现 -1
      const akName: string = PreferencesStore.get().getString('tailscaleAuthKeyNodeName', '').trim();
      if (akName.length > 0) {
        hostname = akName;
      } else if (hostname.length > 0 && !hostname.endsWith('-ak')) {
        hostname = hostname + '-ak';
      }
    }
    if (hostname.length === 0) {
      try {
        hostname = deviceInfo.productModel;
      } catch (err) {
        hostname = 'harmony';
      }
    }
    let authKey: string = loginMode === 'authKey' ? PreferencesStore.get().getString('tsnetAuthKey', '').trim() : '';
    Logger.info('TSDBG fast authKeyLen=' + authKey.length);
    // 两种登录方式各自使用独立状态目录：切换模式互不污染
    // （以前共用目录时，account 留下的节点状态会让 AuthKey 注册被忽略，反之亦然，
    //  表现为“要点一次另一种登录才能连上”）
    // 每个浏览器账号一个独立状态目录，便于多账号切换
    const activeAcct: string = PreferencesStore.get().getString('tailscaleActiveAccount', '');
    // a1 是旧版单账号迁移来的档案，沿用原 /fast/account 目录以复用登录态
    const accountDirName: string = (activeAcct.length === 0 || activeAcct === 'a1') ? 'account' : ('acct-' + activeAcct);
    const modeDir: string = this.stateDir + '/fast/' + (loginMode === 'authKey' ? 'authKey' : accountDirName);
    try {
      const legacyState: string = this.stateDir + '/fast/tsnet-node/tailscaled.state';
      const modeState: string = modeDir + '/tsnet-node/tailscaled.state';
      if (!fileIo.accessSync(modeState) && fileIo.accessSync(legacyState)) {
        fileIo.mkdirSync(modeDir + '/tsnet-node', true);
        fileIo.copyFileSync(legacyState, modeState);
        Logger.warn('TSDBG migrated legacy tailscale state to ' + modeDir);
      }
    } catch (migErr) {
      Logger.info('TSDBG migrate tailscale state skipped: ' + (migErr as Error).message);
    }
    const result: string = TsnetBridge.startFast(hostname, modeDir, this.controlURL(), authKey);
    Logger.info('TSDBG fast start=' + result.substring(0, 200));
  }

  /** 多账号档案：JSON 列表 + 当前激活账号 id */
  accountsJson(): string {
    return PreferencesStore.get().getString('tailscaleAccounts', '[]');
  }

  activeAccountId(): string {
    return PreferencesStore.get().getString('tailscaleActiveAccount', '');
  }

  setActiveAccount(id: string): void {
    PreferencesStore.get().putString('tailscaleActiveAccount', id);
    AppStorage.setOrCreate<string>('tailscaleActiveAccount', id);
  }

  /** 清空当前账号的节点状态（添加账号前重置旧节点用） */
  resetActiveAccountState(): void {
    try {
      TsnetBridge.stopFast();
    } catch (stopErr) {
    }
    const active: string = this.activeAccountId();
    const dirName: string = (active.length === 0 || active === 'a1') ? 'account' : ('acct-' + active);
    try {
      fileIo.rmdirSync(this.stateDir + '/fast/' + dirName);
      Logger.warn('TSDBG reset node state before add account dir=' + dirName);
    } catch (clearErr) {
    }
    this.fastStarted = false;
    this.fastWasReady = false;
    this.loginRecoveryDone = false;
    this.lastReloadAt = 0;
  }

  /** 新增一个账号档案并设为激活（目录留空，下一步走浏览器授权） */
  addAccountProfile(): string {
    PreferencesStore.get().putString('tsnetLoginMode', 'account');
    AppStorage.setOrCreate<boolean>('tailscaleAccountDeleted', false);
    const list: TailscaleAccountProfile[] = this.parseAccounts();
    if (list.length === 0) {
      // 第一个账号复用旧版 /fast/account 登录态，避免登录信息丢失
      this.setActiveAccount('a1');
      return 'a1';
    }
    const id: string = 'a' + Date.now();
    list.push({ id: id, name: '', login: '', tailnet: '', addresses: '' });
    PreferencesStore.get().putString('tailscaleAccounts', JSON.stringify(list));
    this.setActiveAccount(id);
    return id;
  }

  /** 删除指定账号档案：清目录；若删的是当前账号则自动切换到剩余第一个 */
  removeAccountProfile(id: string): string {
    const list: TailscaleAccountProfile[] = this.parseAccounts();
    const remain: TailscaleAccountProfile[] = [];
    for (let i = 0; i < list.length; i++) {
      if (list[i].id !== id) {
        remain.push(list[i]);
      }
    }
    PreferencesStore.get().putString('tailscaleAccounts', JSON.stringify(remain));
    try {
      fileIo.rmdirSync(this.stateDir + '/fast/' + (id === 'a1' ? 'account' : ('acct-' + id)));
    } catch (clearErr) {
    }
    let nextId: string = this.activeAccountId();
    if (nextId === id || nextId.length === 0) {
      nextId = remain.length > 0 ? remain[0].id : '';
      this.setActiveAccount(nextId);
    }
    return nextId;
  }

  private parseAccounts(): TailscaleAccountProfile[] {
    const raw: string = this.accountsJson();
    try {
      const parsed: TailscaleAccountProfile[] = JSON.parse(raw) as TailscaleAccountProfile[];
      if (parsed instanceof Array) {
        return parsed;
      }
    } catch (parseErr) {
    }
    return [];
  }

  private upsertAccountProfile(name: string, login: string, tailnet: string, addresses: string): void {
    const list: TailscaleAccountProfile[] = this.parseAccounts();
    let id: string = this.activeAccountId();
    if (id.length === 0) {
      id = list.length > 0 ? list[0].id : 'a1';
      this.setActiveAccount(id);
    }
    let found: boolean = false;
    for (let i = 0; i < list.length; i++) {
      if (list[i].id === id) {
        list[i].name = name;
        list[i].login = login;
        list[i].tailnet = tailnet;
        list[i].addresses = addresses;
        found = true;
      }
    }
    if (!found) {
      list.push({ id: id, name: name, login: login, tailnet: tailnet, addresses: addresses });
    }
    PreferencesStore.get().putString('tailscaleAccounts', JSON.stringify(list));
  }

  private ensureStarted(enabled: boolean): void {
    // 只用轻量 tsnet 引擎：tsd 引擎会与它争抢状态/网络，且移动端不需要完整 tailscaled
    return;
    // 有 Auth Key 时只跑轻量 tsnet 引擎，避免 tsd 引擎的 needsLogin 状态干扰 UI
    if (PreferencesStore.get().getString('tsnetAuthKey', '').trim().length > 0) {
      return;
    }
    if (!enabled || this.started) {
      return;
    }
    this.started = true;
    const hello: string = TsnetBridge.hello();
    Logger.info('TSDBG store hello=' + hello);
    if (hello.indexOf('OK') < 0) {
      return;
    }
    const preferName: string = PreferencesStore.get().getString('tailscaleNodeName', '');
    let model: string = preferName.length > 0 ? preferName : 'HarmonyOS';
    let osVersion: string = '';
    try {
      model = deviceInfo.productModel;
      osVersion = deviceInfo.osFullName;
    } catch (err) {
    }
    const started: string = TsnetBridge.start(this.stateDir, model, osVersion,
      this.controlURL());
    Logger.info('TSDBG store start=' + started.substring(0, 200));
  }

  /** 需要时自动打开并启动内嵌隧道（扫码配对到 ts.net 地址时使用） */
  /**
   * 网络变化时（例如切到蜂窝）按「用户是否开启过隧道」决定是否拉起引擎。
   * 注意：不能调用 enableAndStart——那会把用户的关闭状态强行改成开启。
   */
  startIfEnabled(): void {
    if (!PreferencesStore.get().getBoolean(KEY_ENABLED, false)) {
      return;
    }
    this.started = false;
    AppStorage.setOrCreate<boolean>('tailscaleTunnelEnabled', true);
    this.ensureStarted(false);
    this.publish();
  }

  enableAndStart(): void {
    PreferencesStore.get().putBoolean(KEY_ENABLED, true)
    this.started = false
    AppStorage.setOrCreate<boolean>('tailscaleTunnelEnabled', true)
    this.ensureStarted(true)
    this.publish()
  }

  /**
   * Auth Key 失效/过期时改用浏览器登录：清空已保存的密钥并重启轻量引擎，
   * tsnet 会在 NeedsLogin 状态下给出新的登录链接（页面「去授权」打开）。
   */
  reauthorizeWithBrowser(): void {
    PreferencesStore.get().putString('tsnetLoginMode', 'account');
    // 改用浏览器登录：清掉旧节点状态与已应用 key，让 tsnet 重新走登录链接
    try {
      fileIo.rmdirSync(this.stateDir + '/fast/account');
    } catch (clearErr) {
      Logger.info('TSDBG clear account tsnet state (browser reauth) skipped: ' + (clearErr as Error).message);
    }
    PreferencesStore.get().putString('tsnetAppliedAuthKey', '');
    PreferencesStore.get().putString('tsnetAuthKey', '');
    PreferencesStore.get().putString('tailscaleAuthKey', '');
    AppStorage.setOrCreate<boolean>('tailscaleAuthInvalid', false);
    AppStorage.setOrCreate<string>('tailscaleAuthUrl', '');
    AppStorage.setOrCreate<string>('tsnetFastAuthUrl', '');
    TsnetBridge.stopFast();
    this.fastStarted = false;
    this.fastWasReady = false;
    this.fastDebugLogged = false;
    this.fastNoStateTicks = 0;
    this.fastRecovered = false;
    this.ensureFastStarted(true);
    this.publish();
  }

  /**
   * 换网络 / 回前台后重建轻量 tsnet 引擎（等价于用户重启 App）。
   *
   * 为什么必须重建：HarmonyOS 在后台会释放应用的网络，Go 里的 magicsock 仍抱着
   * 已经失效的 socket；status 依旧回 state=Running，但所有 Dial 都会超时，
   * 于是表现为「回前台要重连、却怎么都连不上，只有杀进程重开才行」。
   * 重建会重新 bind socket、重新连控制面/DERP，之后的 Dial 才恢复。
   */
  rebuildAfterNetworkChange(): void {
    if (!PreferencesStore.get().getBoolean(KEY_ENABLED, false)) {
      return;
    }
    if (PreferencesStore.get().getBoolean('tailscaleConnectionStopped', false)) {
      return;
    }
    if (!this.fastStarted) {
      // 引擎本来就没跑：交给 ensureFastStarted 正常拉起即可，不必强停一次
      this.ensureFastStarted(true);
      return;
    }
    const now: number = Date.now();
    if (now - this.lastRebuildAt < 12000) {
      return;
    }
    this.lastRebuildAt = now;
    Logger.info('TSDBG rebuild engine after network change / foreground');
    try {
      TsnetBridge.stopFast();
    } catch (stopErr) {
      Logger.warn('TSDBG rebuild stopFast failed: ' + (stopErr as Error).message);
    }
    this.fastStarted = false;
    this.fastWasReady = false;
    this.warmInited = false;
    this.fastDebugLogged = false;
    this.fastStartingTicks = 0;
    this.fastNeedsLoginTicks = 0;
    this.fastNoStateTicks = 0;
    this.ensureFastStarted(true);
    this.publish();
  }

  /** 停止轻量引擎（Go 端已改为异步关闭，不会阻塞 UI 线程） */
  stopFastOnly(): void {
    // 标记为用户主动停止：轮询不能再自动拉起引擎
    PreferencesStore.get().putBoolean('tailscaleConnectionStopped', true);
    try {
      TsnetBridge.stopFast();
    } catch (stopErr) {
      Logger.warn('TSDBG stopFast failed: ' + (stopErr as Error).message);
    }
    this.fastStarted = false;
    this.fastWasReady = false;
    this.fastDebugLogged = false;
    this.fastStartingTicks = 0;
    this.fastNeedsLoginTicks = 0;
    this.fastNoStateTicks = 0;
    this.fastRecovered = false;
    AppStorage.setOrCreate<string>('tailscaleStage', TS_STAGE_DISABLED);
    AppStorage.setOrCreate<string>('tailscaleStageError', '');
  }

  /** 用新的 authKey 重启轻量引擎 */
  /** 应用新的 Auth Key：仅当 key 变化时清空旧节点状态，其余情况复用已登录状态重连 */
  applyAuthKey(key: string): void {
    PreferencesStore.get().putString('tsnetLoginMode', 'authKey');
    const applied: string = PreferencesStore.get().getString('tsnetAppliedAuthKey', '');
    if (applied !== key) {
      try {
        fileIo.rmdirSync(this.stateDir + '/fast/authKey');
        Logger.warn('TSDBG cleared authKey tsnet state because Auth Key changed');
      } catch (clearErr) {
        Logger.info('TSDBG clear tsnet state skipped: ' + (clearErr as Error).message);
      }
      PreferencesStore.get().putString('tsnetAppliedAuthKey', key);
    }
    this.reloadFast();
  }

  /** 强制重启（忽略 3 秒防抖），用于切换账号/登录方式 */
  reloadFastForced(): void {
    this.lastReloadAt = 0;
    this.reloadFast();
  }

  reloadFast(): void {
    // 手动启动/重连：清除「已停止」标记
    PreferencesStore.get().putBoolean('tailscaleConnectionStopped', false);
    // 3 秒内重复点击直接忽略：stop/start 反复打断 tsnet 会让 UI 线程卡死（系统判定无响应后杀进程）
    const now: number = Date.now();
    if (now - this.lastReloadAt < 3000) {
      Logger.warn('TSDBG reloadFast ignored (debounce)');
      return;
    }
    this.lastReloadAt = now;
    // 放到下一个事件循环执行，避免 NAPI 停止引擎时阻塞 UI 线程
    setTimeout(() => {
      try {
        TsnetBridge.stopFast();
      } catch (stopErr) {
        Logger.warn('TSDBG stopFast failed: ' + (stopErr as Error).message);
      }
      // 注意：这里绝不能清 state —— 一次性 Auth Key 已经被消费，删掉状态后就再也注册不回来，
      // 会表现成「一直 NeedsLogin / 启动中」。只有换 key 或改用浏览器登录时才清（见 applyAuthKey / reauthorizeWithBrowser）。
      this.fastStarted = false;
      this.fastWasReady = false;
      this.fastDebugLogged = false;
      this.fastNoStateTicks = 0;
      this.fastRecovered = false;
      this.ensureFastStarted(true);
      this.publish();
    }, 0);
  }

  /** 回到前台立即刷新一次；引擎异常时允许重新启动 */
  refresh(): void {
    const enabled: boolean = PreferencesStore.get().getBoolean(KEY_ENABLED, false);
    if (!enabled) {
      this.publish();
      return;
    }
    const status: string = TsnetBridge.status();
    Logger.info('TSDBG refresh status=' + status.substring(0, 160));
    if (status.length === 0 || status.indexOf('FAILED') >= 0) {
      this.started = false;
    }
    this.publish();
  }

  /** 从 tailnet 对端里自动识别网关（按主机名匹配），填充「网关 tailnet 地址」 */
  private autoFillGatewayTarget(): void {
    const existing: string = PreferencesStore.get().getString('tailnetGatewayTarget', '').trim();
    if (existing.length > 0) {
      AppStorage.setOrCreate<string>('tailnetGatewayTarget', existing);
      return;
    }
    const peersJson: string = TsnetBridge.peers();
    if (peersJson.length < 3 || peersJson === '[]') {
      return;
    }
    const gatewayName: string = (AppStorage.get<string>('gatewayName') ?? '').split('.')[0].toLowerCase();
    try {
      const peers: Object[] = JSON.parse(peersJson) as Object[];
      let matchedName: string = '';
      let matchedAddress: string = '';
      let macName: string = '';
      let macAddress: string = '';
      for (const raw of peers) {
        const rec: Record<string, Object> = raw as Record<string, Object>;
        const name: string = typeof rec['name'] === 'string' ? rec['name'] as string : '';
        const addresses: Object[] = rec['addresses'] !== undefined ? rec['addresses'] as Object[] : [];
        let address: string = '';
        for (const item of addresses) {
          const text: string = String(item);
          if (text.indexOf('.') > 0 && text.indexOf(':') < 0) {
            address = text;
            break;
          }
        }
        if (name.length === 0 || address.length === 0) {
          continue;
        }
        const lower: string = name.toLowerCase();
        if (gatewayName.length > 0 && (lower === gatewayName || lower.indexOf(gatewayName) >= 0) && matchedName.length === 0) {
          matchedName = name;
          matchedAddress = address;
        }
        const os: string = typeof rec['os'] === 'string' ? (rec['os'] as string).toLowerCase() : '';
        if (os.indexOf('mac') >= 0 && macName.length === 0) {
          macName = name;
          macAddress = address;
        }
      }
      const targetName: string = matchedName.length > 0 ? matchedName : macName;
      const targetAddress: string = matchedAddress.length > 0 ? matchedAddress : macAddress;
      if (targetName.length === 0 && targetAddress.length === 0) {
        return;
      }
      const target: string = targetAddress.length > 0 ? targetAddress + ':3081' : targetName + ':3081';
      if (targetName.length > 0) {
        PreferencesStore.get().putString('tailnetGatewayPeerName', targetName);
        AppStorage.setOrCreate<string>('tailnetGatewayPeerName', targetName);
      }
      PreferencesStore.get().putString('tailnetGatewayTarget', target);
      AppStorage.setOrCreate<string>('tailnetGatewayTarget', target);
      Logger.info('TSDBG auto gateway target=' + target);
    } catch (err) {
      Logger.warn('TSDBG auto gateway target parse failed');
    }
  }

  private stageOf(status: string): string {
    if (status.indexOf('FAILED') >= 0) {
      return TS_STAGE_FAILED;
    }
    if (status.indexOf('state=Running') >= 0) {
      return TS_STAGE_READY;
    }
    if (status.indexOf('state=NeedsLogin') >= 0 || status.indexOf('loginURLReady=true') >= 0) {
      return TS_STAGE_NEEDS_LOGIN;
    }
    if (status.indexOf('state=Starting') >= 0 || status.indexOf('starting') >= 0) {
      return TS_STAGE_WAITING;
    }
    return TS_STAGE_STARTING;
  }

  private publish(): void {
    // 后台时把轮询从 2s 降到 10s：后台每 2 秒写一堆 AppStorage，
    // 回到前台时 ArkUI 会一次性消化堆积的状态变更，表现为「点开 App 页面卡住几秒」。
    const lifecycle: string = AppStorage.get<string>('appLifecycle') ?? 'foreground';
    if (lifecycle === 'background') {
      const nowBg: number = Date.now();
      if (nowBg - this.lastPublishAtBg < 10000) {
        return;
      }
      this.lastPublishAtBg = nowBg;
    } else {
      this.lastPublishAtBg = Date.now();
    }
    const previousStage: string = AppStorage.get<string>('tailscaleStage') ?? '';
    const enabled: boolean = PreferencesStore.get().getBoolean(KEY_ENABLED, false);
    AppStorage.setOrCreate<boolean>('tailscaleTunnelEnabled', enabled);
    if (!enabled) {
      AppStorage.setOrCreate<string>('tailscaleStage', TS_STAGE_DISABLED);
      return;
    }
    // 用户主动停止节点：阶段固定为 disabled，不再用 tsd 旧状态回退成「启动中」
    if (PreferencesStore.get().getBoolean('tailscaleConnectionStopped', false)) {
      this.fastWasReady = false;
      AppStorage.setOrCreate<string>('tailscaleStage', TS_STAGE_DISABLED);
      AppStorage.setOrCreate<string>('tailscaleStageError', '');
      return;
    }
    this.ensureStarted(enabled);
    this.ensureFastStarted(enabled);
    if (this.fastStarted) {
      this.fastTicks = this.fastTicks + 1;
      const fastStat: string = TsnetBridge.statusFast();
      // 轻量引擎解析出的账号摘要（Go 端 LocalClient.Status）：display|login|tailnet|addresses
      const acctIdx: number = fastStat.indexOf('account=');
      // 只有浏览器账号登录模式才写账号卡片；AuthKey 节点的 tailnet 用户不算「账号登录」
      const acctMode: string = PreferencesStore.get().getString('tsnetLoginMode', 'account');
      if (acctIdx >= 0 && acctMode !== 'authKey') {
        const acctTail: string = fastStat.substring(acctIdx + 'account='.length);
        const acctEnd: number = acctTail.indexOf(' | ');
        const acct: string = acctEnd > 0 ? acctTail.substring(0, acctEnd) : acctTail.trim();
        const parts: string[] = acct.split('|');
        if (parts.length >= 3 && (parts[0].length > 0 || parts[1].length > 0)) {
          // Go 端用 url.QueryEscape 编码，空格会变成 '+'，需要先还原
          const login: string = decodeURIComponent(parts[1].replace(/\+/g, '%20'));
          const display: string = parts[0].length > 0 ? decodeURIComponent(parts[0].replace(/\+/g, '%20')) : login;
          const tailnet: string = decodeURIComponent(parts[2].replace(/\+/g, '%20'));
          const addresses: string = parts.length > 3 ? decodeURIComponent(parts[3].replace(/\+/g, '%20')) : '';
          AppStorage.setOrCreate<string>('tailscaleAccountName', display);
          Logger.info('TSDBG acct=' + display + ' | ' + login);
          this.upsertAccountProfile(display, login, tailnet, addresses);
        }
      }
      // 网关 tailnet 节点名（Go 端从 netmap 取），用于合成 wss://<peer>.ts.net
      const gwIdx: number = fastStat.indexOf('gwPeer=');
      if (gwIdx >= 0) {
        const gwTail: string = fastStat.substring(gwIdx + 'gwPeer='.length);
        const gwEnd: number = gwTail.indexOf(' | ');
        const gwPeer: string = (gwEnd > 0 ? gwTail.substring(0, gwEnd) : gwTail.trim()).trim();
        if (gwPeer.length > 0) {
          // 短名给本地代理合成用；完整 DNSName 给客户端直连入口用
          const gwParts: string[] = gwPeer.split('|');
          const gwDns: string = gwParts.length > 0 ? gwParts[0] : gwPeer;
          const gwIp: string = gwParts.length > 1 ? gwParts[1] : '';
          const shortPeer: string = gwDns.split('.')[0];
          // 这里只用 Go 的选择做「首次兜底」：一旦已经有网关 DNS 名，就以按配对 IP 选出的那个为准。
          // 以前两个写入方每 2 秒互相覆盖（mac ↔ win），连接目标来回跳、连接被反复重建，页面一直闪。
          if ((AppStorage.get<string>('tailnetGatewayDnsName') ?? '').length === 0 && TailscaleTunnelStore.isValidPeerName(shortPeer)) {
            AppStorage.setOrCreate<string>('tailnetGatewayPeerName', shortPeer);
            AppStorage.setOrCreate<string>('tailnetGatewayDnsName', gwDns);
            if (gwIp.length > 0) {
              AppStorage.setOrCreate<string>('tailnetGatewayIp', gwIp);
            }
            Logger.info('TSDBG gwPeer seed=' + gwDns + ' ip=' + gwIp + ' short=' + shortPeer);
            // 不要在这个 2s UI 轮询里同步触发换路：connect/换端点会做一串同步工作，
            // 网络刚切时最容易把主线程堵住（appfreeze THREAD_BLOCK_3S）。
            setTimeout(() => {
              try {
                GatewayClient.get().reconnectViaTailnet();
              } catch (switchErr) {
              }
            }, 0);
          }
          if (PreferencesStore.get().getString('tailnetGatewayPeerName', '') !== gwPeer) {
            PreferencesStore.get().putString('tailnetGatewayPeerName', gwPeer);
          }
        }
      }
      // netmap 里可能有多个「像网关」的节点（dsh-gateway-win-1 等），必须在线的、
      // 且与「配对时网关下发的 tailnet IP」一致的那一台才是真正的网关。
      const peersIdx: number = fastStat.indexOf('gwPeers=');
      if (peersIdx >= 0) {
        const peersTail: string = fastStat.substring(peersIdx + 'gwPeers='.length);
        const peersEnd: number = peersTail.indexOf(' | ');
        const peersRaw: string = (peersEnd > 0 ? peersTail.substring(0, peersEnd) : peersTail).trim();
        if (peersRaw.length > 0) {
          const pairedIps: string[] = this.pairedTailnetIps();
          const onlinePeerIps: string[] = [];
          const allOnlineIps: string[] = [];
          let chosenName: string = '';
          let chosenIp: string = '';
          let chosenRank: number = -1;
          let fallbackName: string = '';
          let fallbackIp: string = '';
          // 记录里上一台真正连通过的网关：优先续用它，避免在多台 tailnet 网关之间来回挑错
          const lastGoodPeer: string = PreferencesStore.get().getString('tailnetGatewayPeerName', '').split('.')[0];
          for (const entry of peersRaw.split(';')) {
            const parts: string[] = entry.split('|');
            if (parts.length < 3) {
              continue;
            }
            const name: string = parts[0];
            const ip: string = parts[1];
            const online: boolean = parts[2] === '1';
            const pairRank: number = pairedIps.indexOf(ip);
            if (online && lastGoodPeer.length > 0 && name.split('.')[0] === lastGoodPeer) {
              // 上次连通过的那台（最可靠）
              chosenRank = -2;
              chosenName = name;
              chosenIp = ip;
            }
            // 否则按「配对记录里该主机的端点顺序」挑，而不是按 netmap 顺序挑
            if (chosenRank !== -2 && online && pairRank >= 0 && (chosenIp.length === 0 || pairRank < chosenRank)) {
              chosenRank = pairRank;
              chosenName = name;
              chosenIp = ip;
            }
            if (online && fallbackIp.length === 0) {
              fallbackName = name;
              fallbackIp = ip;
            }
            if (online && ip.length > 0) {
              allOnlineIps.push(ip);
              if (pairRank >= 0) {
                onlinePeerIps.push(ip);
              }
            }
          }
          const peerIpList: string[] = onlinePeerIps.concat(allOnlineIps.filter((ip: string) => onlinePeerIps.indexOf(ip) < 0));
          AppStorage.setOrCreate<string>('tailscaleGwPeerIps', peerIpList.join(','));
          if (chosenIp.length === 0) {
            chosenName = fallbackName;
            chosenIp = fallbackIp;
          }
          if (chosenIp.length > 0) {
            const shortName: string = chosenName.split('.')[0];
            if (AppStorage.get<string>('tailnetGatewayDnsName') !== chosenName ||
                AppStorage.get<string>('tailnetGatewayIp') !== chosenIp) {
              Logger.info('TSDBG pick gateway peer ' + chosenName + ' ip=' + chosenIp +
                ' (paired=' + pairedIps.join(',') + ')');
            }
            const prevDns: string = AppStorage.get<string>('tailnetGatewayDnsName') ?? '';
            const prevIp: string = AppStorage.get<string>('tailnetGatewayIp') ?? '';
            const gatewayChanged: boolean = prevDns !== chosenName || prevIp !== chosenIp;
            AppStorage.setOrCreate<string>('tailnetGatewayDnsName', chosenName);
            AppStorage.setOrCreate<string>('tailnetGatewayIp', chosenIp);
            AppStorage.setOrCreate<string>('tailnetGatewayPeerName', shortName);
            // 只有真正换了网关才重连一次；值没变时每 2 秒重连会让页面状态一直闪
            if (gatewayChanged) {
              try {
                GatewayClient.get().reconnectViaTailnet();
              } catch (switchErr2) {
              }
            }
          }
        }
      }
      const dnsIndex: number = fastStat.indexOf('dnsName=');
      if (dnsIndex >= 0) {
        const tail: string = fastStat.substring(dnsIndex + 'dnsName='.length);
        const stop: number = tail.search(/[ |]/);
        // stop === 0 表示 dnsName 为空（如 NeedsLogin 时），此时 tail 以 " | authURL=..." 开头，
        // 旧代码会把整段后续内容当成 DNS 名，最终合成出 wss://dsh-gateway.tailscale.com/a/xxxx 这种垃圾入口。
        const rawDns: string = stop === 0 ? '' : (stop > 0 ? tail.substring(0, stop) : tail);
        const dns: string = rawDns.trim().replace(/\.$/, '');
        if (TailscaleTunnelStore.isValidTailnetSuffix(dns)) {
          const dnsSuffix: string = dns.substring(dns.indexOf('.') + 1);
          AppStorage.setOrCreate<string>('tailnetDnsSuffix', dnsSuffix);
          if (PreferencesStore.get().getString('tailnetDnsSuffix', '') !== dnsSuffix) {
            PreferencesStore.get().putString('tailnetDnsSuffix', dnsSuffix);
          }
        }
      }
      if (fastStat.indexOf('authMode=') >= 0) {
        const idx: number = fastStat.indexOf('authMode=');
        const tail: string = fastStat.substring(idx + 'authMode='.length);
        const end: number = tail.indexOf(' ');
        const mode: string = end > 0 ? tail.substring(0, end) : tail.trim();
        AppStorage.setOrCreate<string>('tsnetAuthMode', mode);
      }
      if (this.fastTicks % 5 === 1) {
        Logger.info('TSDBG fast=' + fastStat.substring(0, 1100));
      }
      // 引擎卡在 NoState（未启动）超过 15 秒：自动重启一次，并输出 tsnet 调试日志
      if (fastStat.indexOf('state=NoState') >= 0) {
        this.fastNoStateTicks += 1;
        if (this.fastNoStateTicks === 8 && !this.fastRecovered) {
          this.fastRecovered = true;
          Logger.warn('TSDBG fast stuck NoState, restarting engine');
          Logger.info('TSDBG fastLog=' + TsnetBridge.debugFast().replaceAll('\n', ' ~ ').substring(0, 700));
          TsnetBridge.stopFast();
          // 状态文件可能由旧版本引擎写入导致无法启动：清掉后重新注册
          try {
            fileIo.rmdirSync(this.stateDir + '/fast/' + (PreferencesStore.get().getString('tsnetLoginMode', 'account') === 'authKey' ? 'authKey' : 'account'));
            Logger.warn('TSDBG cleared tsnet state dir');
          } catch (clearErr) {
            Logger.warn('TSDBG clear state failed: ' + (clearErr as Error).message);
          }
          this.fastStarted = false;
          this.fastWasReady = false;
          this.ensureFastStarted(true);
        }
      } else {
        this.fastNoStateTicks = 0;
      }
      if (fastStat.indexOf('state=Running') >= 0) {
        if (!this.fastWasReady) {
          this.fastWasReady = true;
          AppStorage.setOrCreate<boolean>('tsnetFastReady', true);
          Logger.info('TSDBG fast ready (lightweight tsnet available)');
          setTimeout(() => {
            try {
              GatewayClient.get().preferTailnetNow();
            } catch (upgradeErr) {
              Logger.warn('tailnet upgrade failed');
            }
          }, 0);
          try {
            Logger.info('TSDBG peers=' + TsnetBridge.peers().slice(0, 900));
          } catch (peerErr) {
          }
          // 隧道就绪：把首页当前直连切到公网（tailnet）路径。
          // 延迟 2s：dnsName/ts.net 后缀在本轮 publish 稍后才解析出来，否则拿不到 tailnet 入口。
          setTimeout(() => {
            try {
              GatewayClient.get().reconnectViaTailnet();
            } catch (switchErr) {
              Logger.warn('TSDBG switch to tailnet failed: ' + (switchErr as Error).message);
            }
          }, 2000);
        }
      } else if (fastStat.indexOf('state=NeedsLogin') >= 0) {
        const fastAuth: string = TsnetBridge.authURLFast();
        if (fastAuth.startsWith('http')) {
          AppStorage.setOrCreate<string>('tsnetFastAuthUrl', fastAuth);
          AppStorage.setOrCreate<string>('tailscaleAuthUrl', fastAuth);
        }
      }
      // 轻量引擎状态必须发布到页面：否则 Auth Key 过期/失效时会永远停在「启动中」
      if (fastStat.indexOf('state=Running') >= 0) {
        this.fastStartingTicks = 0;
        this.fastNeedsLoginTicks = 0;
        this.loginRecoveryDone = false;
        this.authKeyFallbackDone = false;
        AppStorage.setOrCreate<boolean>('tailscaleAccountDeleted', false);
        this.fastDebugLogged = false;
        AppStorage.setOrCreate<string>('tailscaleStageError', '');
        AppStorage.setOrCreate<string>('tailscaleStage', TS_STAGE_READY);
        AppStorage.setOrCreate<boolean>('tailscaleAuthInvalid', false);
      } else if (fastStat.indexOf('state=NeedsLogin') >= 0) {
        this.fastStartingTicks = 0;
        this.fastNeedsLoginTicks += 1;
        if (this.fastNeedsLoginTicks % 5 === 1) {
          Logger.info('TSDBG authLogTail=' + TsnetBridge.debugFast().replaceAll('\n', ' ~ ').slice(-2600));
        }
        AppStorage.setOrCreate<string>('tailscaleStage', TS_STAGE_NEEDS_LOGIN);
        const hasKey: boolean = PreferencesStore.get().getString('tsnetAuthKey', '').trim().length > 0;
        const fastAuthUrl: string = TsnetBridge.authURLFast();
        AppStorage.setOrCreate<boolean>('tailscaleAuthInvalid', hasKey && !fastAuthUrl.startsWith('http'));
        // account 模式的登录态丢了（stateBytes 只有 ~119B、一直 NeedsLogin），但本地存着 Auth Key：
        // 不要干等用户去浏览器点授权，自动切到 Auth Key 模式重启一次。
        // 用户「怎么都启动不了」的典型场景就是这里永远停在「需要登录」。
        const loginModeNow: string = PreferencesStore.get().getString('tsnetLoginMode', 'account');
        // 只有「连授权链接都拿不到」时才自动改用 Auth Key。
        // 如果已经拿到 https://login.tailscale.com/a/...，说明账号登录本身可用，
        // 只是需要用户去浏览器完成授权——此时静默切 Auth Key 会让用户以为账号登录坏了。
        if (!this.authKeyFallbackDone && loginModeNow !== 'authKey' && hasKey
          && this.fastNeedsLoginTicks >= 8 && !fastAuthUrl.startsWith('http')) {
          this.authKeyFallbackDone = true;
          Logger.warn('TSDBG account needs login, auto fallback to saved authKey');
          PreferencesStore.get().putString('tsnetLoginMode', 'authKey');
          AppStorage.setOrCreate<string>('tsnetAuthMode', 'authKey');
          AppStorage.setOrCreate<string>('tailscaleStageError', '账号登录态不可用，已自动改用已保存的 Auth Key 重启');
          try {
            TsnetBridge.stopFast();
          } catch (stopFastErr) {
          }
          this.fastStarted = false;
          this.fastWasReady = false;
          this.fastNeedsLoginTicks = 0;
          setTimeout(() => {
            this.ensureFastStarted(true);
            this.publish();
          }, 500);
          return;
        }
        if (this.fastNeedsLoginTicks >= 10 && hasKey && !fastAuthUrl.startsWith('http')) {
          AppStorage.setOrCreate<string>('tailscaleStageError',
            '无法连接 Tailscale 控制面：请关闭手机上的 VPN/代理（Clash 等），或让代理放行 *.tailscale.com / *.ts.net 后重试');
        }
        // 管理台删除设备后，state 里的旧节点 key 已失效，会永远 NeedsLogin。
        // 有历史节点状态且卡住 10s 以上：清掉当前账号状态并重启，重新拿授权链接。
        if (!this.loginRecoveryDone && this.fastNeedsLoginTicks >= 5) {
          const bytesIdx: number = fastStat.indexOf('stateBytes=');
          let stateBytes: number = 0;
          if (bytesIdx >= 0) {
            const bytesTail: string = fastStat.substring(bytesIdx + 'stateBytes='.length);
            const bytesEnd: number = bytesTail.search(/[ |]/);
            const bytesText: string = bytesEnd > 0 ? bytesTail.substring(0, bytesEnd) : bytesTail.trim();
            stateBytes = Number.parseInt(bytesText, 10);
            if (Number.isNaN(stateBytes)) {
              stateBytes = 0;
            }
          }
          // 真正注册过的节点 state ~2.7KB；空状态约 119B。
          // 只有「有旧节点状态」且当前拿不到登录链接（说明旧 key 被删）时才重置，
          // 否则会把正在进行的浏览器授权状态清掉，导致登录永远完不成。
          if (stateBytes > 500 && !fastAuthUrl.startsWith('http')) {
            this.loginRecoveryDone = true;
            // 控制台已删除该设备：账号卡片显示红点，直到重新授权成功
            AppStorage.setOrCreate<boolean>('tailscaleAccountDeleted', true);
            Logger.warn('TSDBG needsLogin with stale node state -> reset and re-register');
            try {
              TsnetBridge.stopFast();
            } catch (stopErr) {
            }
            try {
              const activeAcct: string = PreferencesStore.get().getString('tailscaleActiveAccount', '');
              const nodeDir: string = (activeAcct.length === 0 || activeAcct === 'a1') ? 'account' : ('acct-' + activeAcct);
              fileIo.rmdirSync(this.stateDir + '/fast/' + nodeDir);
              Logger.warn('TSDBG cleared stale node state dir=' + nodeDir);
            } catch (clearErr) {
            }
            this.fastStarted = false;
            this.fastWasReady = false;
            this.fastNeedsLoginTicks = 0;
            setTimeout(() => {
              this.ensureFastStarted(true);
              this.publish();
            }, 500);
            return;
          }
        }
      } else if (fastStat.indexOf('FAILED') >= 0) {
        AppStorage.setOrCreate<string>('tailscaleStage', TS_STAGE_FAILED);
      } else if (fastStat.indexOf('state=Starting') >= 0 || fastStat.indexOf('state=NoState') >= 0) {
        // 引擎会在 Starting/NeedsLogin 之间反复重试；一旦判定密钥不可用，就不要再翻回「启动中」
        const invalid: boolean = AppStorage.get<boolean>('tailscaleAuthInvalid') ?? false;
        AppStorage.setOrCreate<string>('tailscaleStage', invalid ? TS_STAGE_NEEDS_LOGIN : TS_STAGE_STARTING);
        AppStorage.setOrCreate<boolean>('tailscaleAuthInvalid', false);
        // 启动超时（20s 仍未 Running）：把 upError 暴露给页面，避免永远「启动中」
        this.fastStartingTicks += 1;
        // 卡在 Starting 且本地有旧节点状态、又拿不到登录链接：说明该 profile 已失效
        // （控制台删除设备 / 节点 key 过期），清掉后重新注册才能拿到新的授权链接。
        if (this.fastStartingTicks === 12 && !this.loginRecoveryDone) {
          const bytesIdx2: number = fastStat.indexOf('stateBytes=');
          let staleBytes: number = 0;
          if (bytesIdx2 >= 0) {
            const bytesTail2: string = fastStat.substring(bytesIdx2 + 'stateBytes='.length);
            const bytesEnd2: number = bytesTail2.search(/[ |]/);
            const bytesText2: string = bytesEnd2 > 0 ? bytesTail2.substring(0, bytesEnd2) : bytesTail2.trim();
            staleBytes = Number.parseInt(bytesText2, 10);
            if (Number.isNaN(staleBytes)) {
              staleBytes = 0;
            }
          }
          const authProbe: string = TsnetBridge.authURLFast();
          if (staleBytes > 500 && !authProbe.startsWith('http')) {
            this.loginRecoveryDone = true;
            AppStorage.setOrCreate<boolean>('tailscaleAccountDeleted', true);
            Logger.warn('TSDBG stuck Starting with stale state -> reset and re-register');
            try {
              TsnetBridge.stopFast();
            } catch (stopErr2) {
            }
            try {
              fileIo.rmdirSync(this.stateDir + '/fast/' +
                (PreferencesStore.get().getString('tsnetLoginMode', 'account') === 'authKey' ? 'authKey' : 'account'));
              Logger.warn('TSDBG cleared stale tsnet profile state');
            } catch (clearErr2) {
              Logger.warn('TSDBG clear stale profile failed: ' + (clearErr2 as Error).message);
            }
            this.fastStarted = false;
            this.fastWasReady = false;
            this.fastStartingTicks = 0;
            this.fastNeedsLoginTicks = 0;
            this.ensureFastStarted(true);
            return;
          }
        }
        if (this.fastStartingTicks >= 10) {
          const upIdx: number = fastStat.indexOf('upError=');
          let detail: string = '';
          if (upIdx >= 0) {
            const tail: string = fastStat.substring(upIdx + 'upError='.length);
            const end: number = tail.indexOf(' |');
            detail = end > 0 ? tail.substring(0, end) : tail;
          }
          AppStorage.setOrCreate<string>('tailscaleStage', TS_STAGE_FAILED);
          AppStorage.setOrCreate<boolean>('tailscaleAuthInvalid', false);
          AppStorage.setOrCreate<string>('tailscaleStageError',
            detail.length > 0 ? ('连接超时：' + detail) : '连接超时：请检查 Auth Key 是否有效、手机能否访问控制面');
        }
      }
    }
    // WiFi 下预热隧道：提前把代理指向 ts.net 并拨通 DERP 路径，切蜂窝时才能秒切
    const bearer: string = AppStorage.get<string>('networkBearer') ?? 'wifi';
    if (this.fastWasReady && bearer === 'wifi') {
      const suffix: string = AppStorage.get<string>('tailnetDnsSuffix') ?? '';
      let peerName: string = AppStorage.get<string>('tailnetGatewayPeerName') ?? '';
      if (peerName.length === 0) {
        peerName = 'dsh-gateway';
      }
      peerName = peerName.split('.')[0];
      if (suffix.length > 0) {
        const warmUrl: string = 'wss://' + peerName + '.' + suffix + '/ws/mobile';
        if (!this.warmInited) {
          this.warmInited = true;
          // 代理启动也放到下一拍事件，不在 publish 里同步做
          setTimeout(() => {
            try {
              TsnetBridge.startFastProxyForWsUrl(warmUrl, 18080);
              Logger.info('warm proxy ready ' + warmUrl);
            } catch (warmErr) {
              Logger.warn('warm proxy start failed');
            }
          }, 0);
        }
        // 不再调用 TsnetBridge.warmFast()：它在 Go runtime 里同步拨号/等 DERP，
        // 网络切换或回前台时可能阻塞主线程数秒（freeze log: libtailscale_go 单帧）。
        // 代理已 warm 过就够用，首次连接由 tailnet 拨号完成。
      }
    }
    const rawStatus: string = TsnetBridge.status();
    // 轻量 tsnet 引擎就绪时以它为准（tsd 引擎在新包下可能仍是 needsLogin 的旧状态）
    const stageNow: string = this.fastWasReady ? TS_STAGE_READY : this.stageOf(rawStatus);
    if (stageNow !== previousStage) {
      const phaseIndex: number = rawStatus.indexOf('phase=');
      const phase: string = phaseIndex >= 0 ? rawStatus.substring(phaseIndex) : 'phase=none';
      Logger.info('TSDBG stage ' + previousStage + ' -> ' + stageNow + ' | ' + phase + ' | ' + rawStatus.substring(0, 120));
    }
    // 先发布阶段，reconnect 时 tailnetReady() 才能读到 ready
    AppStorage.setOrCreate<string>('tailscaleStage', stageNow);
    if (stageNow === TS_STAGE_READY) {
      this.autoFillGatewayTarget();
      if (previousStage !== TS_STAGE_READY) {
        GatewayClient.get().resetTailnetAttempt();
      }
      // 首选链路是 Tailscale 时，就绪后立刻切过去（不等自然断线重连）
      this.maybeRestoreTailscaleRoute();
      // 蜂窝冷启动时首个候选可能已失败（局域网不可达），隧道就绪后补一次连接。
      // 放到下一个事件循环，避免在 publish（UI 线程、2 秒一次）里做连接动作。
      if (this.ensureConnectDeferred !== true) {
        this.ensureConnectDeferred = true;
        setTimeout(() => {
          this.ensureConnectDeferred = false;
          try {
            GatewayClient.get().ensureConnectedViaTailnet();
          } catch (ensureErr) {
          }
        }, 0);
      }
      const account: string = TsnetBridge.account();
      if (account.length > 0) {
        AppStorage.setOrCreate<string>('tailscaleAccount', account);
      }
      AppStorage.setOrCreate<string>('tailscaleAuthUrl', '');
    }
    const stage: string = stageNow;
    if (stage === TS_STAGE_NEEDS_LOGIN) {
      const auth: string = TsnetBridge.authURL();
      if (auth.startsWith('http')) {
        Logger.info('TSDBG store authURL=' + auth.substring(0, 80));
        AppStorage.setOrCreate<string>('tailscaleAuthUrl', auth);
      }
    }
  }
  /**
   * Tailscale 就绪后：如果用户上次显式选的连接方式是 Tailscale，就立刻切回隧道链路。
   * 之前只有 EasyTier 有这套逻辑，Tailscale 要等自然断线重连才切过去，表现为「切换不及时」。
   */
  private maybeRestoreTailscaleRoute(): void {
    // 用户要求「已经连上就不要再尝试别的线路」：这里不再因为首选是 Tailscale
    // 就把一条正常的连接掐掉重连（原来每 2 秒 tick 都会触发一次）。
    return;
    const preferred: string = AppStorage.get<string>('preferredRoute') ?? '';
    if (preferred !== 'tailscale') {
      return;
    }
    const connection: string = AppStorage.get<string>('connectionState') ?? '';
    if (connection !== 'connected') {
      return;
    }
    const now: number = Date.now();
    if (now - this.lastAutoRouteAt < 3000) {
      return;
    }
    const client: GatewayClient = GatewayClient.get();
    if (client.isUsingTailnetRouteNow()) {
      return;
    }
    // 隧道刚连续失败过 / 在冷却期 / 凭据被拒：不要再每小时...（每 10 秒）把
    // 当前正常的局域网连接掐掉重试，这正是「连上过一会儿就断」的来源。
    if (!client.canAutoSwitchToTailnet()) {
      if (this.lastAutoRouteSkipAt === 0 || now - this.lastAutoRouteSkipAt > 60000) {
        this.lastAutoRouteSkipAt = now;
        Logger.warn('skip auto restore tailscale: route unstable or credential rejected');
      }
      return;
    }
    this.lastAutoRouteAt = now;
    Logger.info('tailscale ready -> restore preferred route tailscale');
    client.forceRoute('tailscale');
  }

  /** 配对记录里出现过的 tailnet IP（100.64/10），用来认准「真正的网关节点」 */
  private pairedTailnetIps(): string[] {
    const now: number = Date.now();
    if (now - this.pairedIpsCacheAt < 30000 && this.pairedIpsCache.length > 0) {
      return this.pairedIpsCache;
    }
    const result: string[] = [];
    try {
      const saved: SavedGateway | null = CredentialStore.get().load();
      if (saved !== null) {
        const urls: string[] = [saved.wsUrl].concat(saved.endpoints !== undefined ? saved.endpoints : []);
        for (const url of urls) {
          const match = /ws:\/\/(100\.(?:6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.[0-9]+\.[0-9]+)/.exec(url);
          if (match !== null && result.indexOf(match[1]) < 0) {
            result.push(match[1]);
          }
        }
      }
    } catch (err) {
    }
    this.pairedIpsCache = result;
    this.pairedIpsCacheAt = now;
    return result;
  }

  /** 隧道补偿连接：等隧道就绪后切到 tailnet 入口 */
}

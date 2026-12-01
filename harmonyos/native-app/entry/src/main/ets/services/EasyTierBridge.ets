/**
 * 内嵌 EasyTier 节点引擎桥。
 *
 * 引擎实现（Rust → libeasytier_ohos.so）由 NAPI 导出到 libtailscale_ohos.so；
 * 引擎尚未打包时由 C 桩顶替，所有入口返回 'FAILED | engine-not-built'，
 * 页面据此显示「引擎未构建」，App 其余功能不受影响。
 */
import {
  etEngineInfo,
  etEngineStart,
  etEngineStatus,
  etEngineForward,
  etEngineStop
} from 'libtailscale_ohos.so';

/** 引擎自报状态（ETEngineStatus 的 JSON 形状）。 */
export interface EasyTierEngineStatus {
  state: string;
  ipv4: string;
  peers: number;
  error: string;
}

function emptyStatus(): EasyTierEngineStatus {
  const status: EasyTierEngineStatus = { state: 'stopped', ipv4: '', peers: 0, error: '' };
  return status;
}

export class EasyTierBridge {
  /** 引擎是否可用（桩实现返回 MISSING，可用返回 OK）。 */
  static available(): boolean {
    try {
      const text: string = etEngineInfo();
      return text.indexOf('OK') === 0;
    } catch (err) {
      return false;
    }
  }

  static info(): string {
    try {
      return etEngineInfo();
    } catch (err) {
      return 'MISSING | bridge unavailable: ' + (err as Error).message;
    }
  }

  static start(network: string, secret: string, ipv4: string, peers: string, listenPort: number,
    hostname: string): string {
    try {
      return etEngineStart(network, secret, ipv4, peers, listenPort, hostname);
    } catch (err) {
      return 'FAILED | start | ' + (err as Error).message;
    }
  }

  static status(): EasyTierEngineStatus {
    try {
      const raw: string = etEngineStatus();
      if (raw.length === 0) {
        return emptyStatus();
      }
      const parsed: EasyTierEngineStatus = JSON.parse(raw) as EasyTierEngineStatus;
      if (parsed === null || parsed === undefined) {
        return emptyStatus();
      }
      const safe: EasyTierEngineStatus = emptyStatus();
      safe.state = typeof parsed.state === 'string' ? parsed.state : 'stopped';
      safe.ipv4 = typeof parsed.ipv4 === 'string' ? parsed.ipv4 : '';
      safe.peers = typeof parsed.peers === 'number' ? parsed.peers : 0;
      safe.error = typeof parsed.error === 'string' ? parsed.error : '';
      return safe;
    } catch (err) {
      const failed: EasyTierEngineStatus = emptyStatus();
      failed.state = 'failed';
      failed.error = (err as Error).message;
      return failed;
    }
  }

  /** 把本机 127.0.0.1:<localPort> 转发到虚拟网目标；成功返回 OK 开头。 */
  static forward(localPort: number, targetHost: string, targetPort: number): string {
    try {
      return etEngineForward(localPort, targetHost, targetPort);
    } catch (err) {
      return 'FAILED | forward | ' + (err as Error).message;
    }
  }

  static stop(): string {
    try {
      return etEngineStop();
    } catch (err) {
      return 'FAILED | stop | ' + (err as Error).message;
    }
  }
}
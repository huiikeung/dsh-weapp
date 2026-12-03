import { Logger } from 'nativecore';
import { GatewayClient } from 'nativecore';
import { RtcTransport } from './RtcTransport';

/**
 * WebRTC 传输桥：把 RtcTransport 接到 GatewayClient。
 *
 * 三条安全边界：
 *  1) 默认关闭 —— 只有用户显式开启（AppStorage 'webRtcTransportEnabled'）才协商；
 *  2) 单向兜底 —— RTC 任何阶段失败都只回调不抛错，业务继续走 WS；
 *  3) 不阻断握手 —— 协商在 hello 之后异步进行，握手本身仍用 WS 完成。
 *
 * 为什么不在 GatewayClient 里直接建 PC：核心库要保持不依赖 @ohos/webrtc，
 * 且 app 层可以独立开关/回滚，出问题只影响这条路。
 */
export class RtcBridge {
  private static instance: RtcBridge | null = null;
  private transport: RtcTransport | null = null;
  private started: boolean = false;

  static get(): RtcBridge {
    if (RtcBridge.instance === null) {
      RtcBridge.instance = new RtcBridge();
    }
    return RtcBridge.instance;
  }

  /** 把 hook 与发送器注册到 GatewayClient（只需一次）。 */
  install(): void {
    const client: GatewayClient = GatewayClient.get();
    client.setRtcSignalSender((json: string): boolean => client.send(json));
    client.setRtcFrameHook((rawText: string): boolean => {
      const transport: RtcTransport | null = this.transport;
      if (transport === null) {
        return false;
      }
      return transport.handleRawFrame(rawText);
    });
    client.setRtcStartHook((): void => this.maybeStart());
    client.setRtcTextSender((text: string): boolean => {
      const transport: RtcTransport | null = this.transport;
      if (transport === null) {
        return false;
      }
      return transport.sendText(text);
    });
    Logger.info('rtc: bridge installed');
  }
  /** hello 之后调用：决定是否发起 RTC 协商。 */
  maybeStart(): void {
    if (this.started) {
      return;
    }
    // TODO(临时验证)：A 方案硬编码开启，验证通过后改回读 AppStorage。
    // 注意：这里必须直接用常量判断，不能依赖 AppStorage 是否已写入——
    // connect() 读的是 AppStorage，若首次连接早于本函数的写入，rtcWanted 会是 false。
    AppStorage.setOrCreate<boolean>('webRtcTransportEnabled', true);
    const enabled: boolean = true;
    if (!enabled) {
      AppStorage.setOrCreate<string>('webRtcState', 'disabled');
      return;
    }
    const probe: string = AppStorage.get<string>('webRtcProbe') ?? '';
    if (probe !== 'ok') {
      AppStorage.setOrCreate<string>('webRtcState', 'unavailable');
      Logger.warn('rtc: skip negotiate, probe=' + probe);
      return;
    }
    this.started = true;
    AppStorage.setOrCreate<string>('webRtcState', 'negotiating');
    const transport: RtcTransport = new RtcTransport(
      (json: string): boolean => GatewayClient.get().sendRtcSignal(json),
      {
        onSettled: (ok: boolean, reason: string): void => {
          AppStorage.setOrCreate<string>('webRtcState', ok ? 'active' : 'websocket');
          AppStorage.setOrCreate<string>('webRtcReason', reason);
          Logger.info('rtc settled ok=' + String(ok) + ' reason=' + reason);
          if (!ok) {
            // 降级：清理 RTC 上下文，业务继续走 WS。
            // 注意 GatewayClient.send() 每次都先问 rtcTextSender，transport 为 null 时
            // 自动回落到 ws.send，因此这里只需清空引用，不需要额外恢复动作。
            this.transport = null;
          }
        },
        onMessage: (text: string): void => {
          GatewayClient.get().handleTextFrame(text);
        }
      });
    this.transport = transport;
    transport.start();
  }

  /** 连接断开/切主机时重置，下次连接可重新协商。 */
  reset(): void {
    const transport: RtcTransport | null = this.transport;
    if (transport !== null) {
      transport.dispose();
    }
    this.transport = null;
    this.started = false;
    AppStorage.setOrCreate<string>('webRtcState', 'disabled');
  }

  isActive(): boolean {
    const transport: RtcTransport | null = this.transport;
    return transport !== null && transport.isActive();
  }
}

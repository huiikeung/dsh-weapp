import { Logger } from 'nativecore';
// @ohos/webrtc 只导出默认类，不能按命名解构导入（否则 ArkTS 报
// Module '"@ohos/webrtc"' has no exported member）。
import webrtc from '@ohos/webrtc';

/**
 * WebRTC 可用性探测。
 *
 * 为什么需要它：蜂窝下 EasyTier 依赖的公共中继实测不可达（SYN_SENT 后即失败），
 * 而鸿蒙有官方 @ohos/webrtc（基于上游 webrtc.org 全量编译），可用 RTCDataChannel
 * 做纯数据直连 —— STUN 只帮双方发现公网地址、不转发业务数据，
 * 符合「不用服务器中继」的诉求。
 *
 * 这里只做能力探测：能否加载 so、能否构造 PC、能否建 DataChannel。
 * 结果写进 AppStorage，供设置页展示与选路判断，避免在不支持的环境里白等。
 */
export class WebRtcProbe {
  static async probe(): Promise<boolean> {
    try {
      const pc = new webrtc.RTCPeerConnection({ iceServers: [] });
      const dc = pc.createDataChannel('probe', { ordered: true });
      const ok: boolean = dc !== null && dc !== undefined;
      try {
        dc.close();
        pc.close();
      } catch (closeErr) {
      }
      AppStorage.setOrCreate<string>('webRtcProbe', ok ? 'ok' : 'no-datachannel');
      Logger.info('webrtc probe: ok=' + String(ok));
      return ok;
    } catch (err) {
      const msg: string = (err as Error).message;
      AppStorage.setOrCreate<string>('webRtcProbe', 'error:' + msg.slice(0, 80));
      Logger.warn('webrtc probe failed: ' + msg);
      return false;
    }
  }
}

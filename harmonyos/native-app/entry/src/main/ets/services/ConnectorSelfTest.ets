import { util } from '@kit.ArkTS';
import {
  Logger, healthConnector, calendarConnector, remindersConnector,
  alarmsConnector, musicConnector, locationConnector, mapMarkersConnector
} from 'nativecore';

/**
 * 连接器自检 v3（仅 hdc 触发：aa start 带 flukitConnectorTest=1 时运行一次）。
 * 无 UI 连接器全量实测，每步输出一行 CONNTEST <tool>=<JSON>，
 * 离线用网关 device-tool-validation.mjs 的 validateResult 逐工具验证：
 *   1. alarms create→list→cancel（代理提醒 1700002 → Calendar Kit 降级端到端）
 *   2. calendar.busy（只读）/ calendar.create（测试日程，留在日历中可手动删）
 *   3. reminders.list / location.current / location.precise
 *   4. music.state / music.library
 *   5. health.daily-summary（v2 schema）
 *   6. maps.markers create→list→update→delete 全生命周期（结束后清理）
 * 正常启动（参数缺失）零行为。
 */
function pad(n: number): string {
  return n.toString().padStart(2, '0');
}

function localOffsetIso(ms: number): string {
  const d: Date = new Date(ms);
  const offsetMinutes: number = -d.getTimezoneOffset();
  const sign: string = offsetMinutes >= 0 ? '+' : '-';
  const abs: number = Math.abs(offsetMinutes);
  return d.getFullYear().toString() + '-' + pad(d.getMonth() + 1) + '-' + pad(d.getDate())
    + 'T' + pad(d.getHours()) + ':' + pad(d.getMinutes()) + ':' + pad(d.getSeconds())
    + sign + pad(Math.floor(abs / 60)) + ':' + pad(abs % 60);
}

export class ConnectorSelfTest {
  private static async step(name: string, fn: () => Promise<Object>): Promise<void> {
    try {
      const result: Object = await fn();
      Logger.info('CONNTEST ' + name + '=' + JSON.stringify(result));
    } catch (err) {
      const msg: string = err instanceof Error ? err.message : JSON.stringify(err);
      Logger.warn('CONNTEST ' + name + ' FAILED: ' + msg);
    }
  }

  private static windowArgs(startMs: number, endMs: number): Record<string, Object> {
    const args: Record<string, Object> = {
      'start': localOffsetIso(startMs),
      'end': localOffsetIso(endMs),
      'timeZone': 'Asia/Shanghai'
    };
    return args;
  }

  static async run(): Promise<void> {
    const now: number = Date.now();
    Logger.info('CONNTEST begin version=3');
    // 1) 闹钟降级链路：create（2 分钟后）→ list → cancel（直接取 create 回执的 id，避免 list 顺序误删）
    const alarmIdHolder: string[] = [];
    try {
      const createArgs: Record<string, Object> = {
        'operationId': util.generateRandomUUID(),
        'title': 'CONNTEST 闹钟链路',
        'fireDate': localOffsetIso(now + 120000),
        'timeZone': 'Asia/Shanghai'
      };
      const created: Object = await alarmsConnector.invoke('alarms.create', createArgs);
      Logger.info('CONNTEST alarms.create=' + JSON.stringify(created));
      const createdRec: Record<string, Object> = created as Record<string, Object>;
      alarmIdHolder.push(String(createdRec['id']));
    } catch (err) {
      const msg: string = err instanceof Error ? err.message : JSON.stringify(err);
      Logger.warn('CONNTEST alarms.create FAILED: ' + msg);
    }
    if (alarmIdHolder.length > 0) {
      try {
        const listed: Object = await alarmsConnector.invoke('alarms.list', {} as Record<string, Object>);
        Logger.info('CONNTEST alarms.list=' + JSON.stringify(listed));
      } catch (err) {
        const msg: string = err instanceof Error ? err.message : JSON.stringify(err);
        Logger.warn('CONNTEST alarms.list FAILED: ' + msg);
      }
      await ConnectorSelfTest.step('alarms.cancel', (): Promise<Object> => {
        const args: Record<string, Object> = {
          'operationId': util.generateRandomUUID(),
          'alarmId': alarmIdHolder[0]
        };
        return alarmsConnector.invoke('alarms.cancel', args);
      });
    }
    // 2) 日历：busy 只读 + create 测试日程（留在日历中，标题注明可删）
    await ConnectorSelfTest.step('calendar.busy', (): Promise<Object> => {
      return calendarConnector.invoke('calendar.busy', ConnectorSelfTest.windowArgs(now, now + 86400000));
    });
    await ConnectorSelfTest.step('calendar.create', (): Promise<Object> => {
      const args: Record<string, Object> = {
        'operationId': util.generateRandomUUID(),
        'title': 'CONNTEST 测试日程（可删除）',
        'start': localOffsetIso(now + 600000),
        'end': localOffsetIso(now + 1800000),
        'timeZone': 'Asia/Shanghai',
        'notes': 'ConnectorSelfTest 创建，验证后请手动删除'
      };
      return calendarConnector.invoke('calendar.create', args);
    });
    // 3) 提醒列表 / 位置
    await ConnectorSelfTest.step('reminders.list', (): Promise<Object> => {
      return remindersConnector.invoke('reminders.list', ConnectorSelfTest.windowArgs(now, now + 86400000));
    });
    await ConnectorSelfTest.step('location.current', (): Promise<Object> => {
      return locationConnector.invoke('location.current', {} as Record<string, Object>);
    });
    await ConnectorSelfTest.step('location.precise', (): Promise<Object> => {
      const args: Record<string, Object> = { 'maxAgeSeconds': 60 };
      return locationConnector.invoke('location.precise', args);
    });
    // 4) 音乐
    await ConnectorSelfTest.step('music.state', (): Promise<Object> => {
      return musicConnector.invoke('music.state', {} as Record<string, Object>);
    });
    await ConnectorSelfTest.step('music.library', (): Promise<Object> => {
      const args: Record<string, Object> = { 'kind': 'songs' };
      return musicConnector.invoke('music.library', args);
    });
    // 5) 健康 v2 schema（窗口对齐网关 ≤8h 规则）
    await ConnectorSelfTest.step('health.daily-summary', (): Promise<Object> => {
      const midnight: Date = new Date();
      midnight.setHours(0, 0, 0, 0);
      let startMs: number = midnight.getTime();
      if (now - startMs > 8 * 3600000) {
        startMs = now - 8 * 3600000;
      }
      return healthConnector.invoke('health.daily-summary', ConnectorSelfTest.windowArgs(startMs, now));
    });
    // 6) 地点标记全生命周期（结束后删除，不留垃圾）
    const markerIdHolder: string[] = [];
    await ConnectorSelfTest.step('maps.markers.create', (): Promise<Object> => {
      const args: Record<string, Object> = {
        'operationId': util.generateRandomUUID(),
        'name': 'CONNTEST 测试标记',
        'latitude': 39.9042,
        'longitude': 116.4074,
        'address': '北京市东城区',
        'notes': 'CONNTEST 自检临时标记'
      };
      return mapMarkersConnector.invoke('maps.markers.create', args);
    });
    try {
      const listed: Object = await mapMarkersConnector.invoke('maps.markers.list', { 'query': 'CONNTEST', 'limit': 5 } as Record<string, Object>);
      Logger.info('CONNTEST maps.markers.list=' + JSON.stringify(listed));
      const rec: Record<string, Object> = listed as Record<string, Object>;
      const items: Object[] = rec['items'] as Object[];
      if (items !== undefined && items.length > 0) {
        const first: Record<string, Object> = items[0] as Record<string, Object>;
        markerIdHolder.push(String(first['id']));
      }
    } catch (err) {
      const msg: string = err instanceof Error ? err.message : JSON.stringify(err);
      Logger.warn('CONNTEST maps.markers.list FAILED: ' + msg);
    }
    if (markerIdHolder.length > 0) {
      const markerId: string = markerIdHolder[0];
      await ConnectorSelfTest.step('maps.markers.update', (): Promise<Object> => {
        const args: Record<string, Object> = {
          'operationId': util.generateRandomUUID(),
          'markerId': markerId,
          'notes': 'CONNTEST 已更新',
          'expectedRevision': 1
        };
        return mapMarkersConnector.invoke('maps.markers.update', args);
      });
      await ConnectorSelfTest.step('maps.markers.delete', (): Promise<Object> => {
        const args: Record<string, Object> = {
          'operationId': util.generateRandomUUID(),
          'markerId': markerId
        };
        return mapMarkersConnector.invoke('maps.markers.delete', args);
      });
    }
    Logger.info('CONNTEST end');
  }
}

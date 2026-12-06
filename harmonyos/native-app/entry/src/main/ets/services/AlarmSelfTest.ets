import { reminderAgentManager } from '@kit.BackgroundTasksKit';
import { notificationManager } from '@kit.NotificationKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { common } from '@kit.AbilityKit';
import { Logger, alarmsConnector } from 'nativecore';

/**
 * 闹钟/提醒自检（仅 hdc 触发：aa start 带 flukitAlarmTest=1 参数时运行一次）。
 * 排查 1700002（商用设备管控代理提醒）+ 验证 Calendar Kit 降级通道端到端可用：
 * A. 原始代理提醒探测（拿确切错误码/现存数）
 * B. alarms.create → list → cancel 全链路（覆盖降级路径与网关结果契约）
 * C. 留一个 3 分钟后的降级闹钟（真机观察日历提醒是否按时弹出）
 * 正常启动（参数缺失）零行为。
 */
function pad(n: number): string {
  return n.toString().padStart(2, '0');
}

function localOffsetIso(d: Date): string {
  const offsetMinutes: number = -d.getTimezoneOffset();
  const sign: string = offsetMinutes >= 0 ? '+' : '-';
  const abs: number = Math.abs(offsetMinutes);
  return d.getFullYear().toString() + '-' + pad(d.getMonth() + 1) + '-' + pad(d.getDate())
    + 'T' + pad(d.getHours()) + ':' + pad(d.getMinutes()) + ':' + pad(d.getSeconds())
    + sign + pad(Math.floor(abs / 60)) + ':' + pad(abs % 60);
}

export class AlarmSelfTest {
  static async run(context: common.UIAbilityContext): Promise<void> {
    const tag: string = 'ALARMTEST ';
    Logger.info(tag + 'begin version=2');
    // A) 原始代理提醒探测
    try {
      const enabled: boolean = await notificationManager.isNotificationEnabled();
      Logger.info(tag + 'notification enabled=' + enabled);
    } catch (err) {
      Logger.warn(tag + 'isNotificationEnabled failed: ' + JSON.stringify(err));
    }
    try {
      const infos: reminderAgentManager.ReminderInfo[] = await reminderAgentManager.getAllValidReminders();
      Logger.info(tag + 'getAllValidReminders count=' + infos.length);
    } catch (err) {
      Logger.warn(tag + 'getAllValidReminders failed: ' + JSON.stringify(err));
    }
    // B) 连接器全链路（create 走 1700002 → 清理 → 重试 → 日历降级 → list → cancel）
    const createArgs: Record<string, Object> = {
      'operationId': 'alarmtest-create-0001',
      'title': 'ALARMTEST 全链路',
      'fireDate': localOffsetIso(new Date(Date.now() + 120000)),
      'timeZone': 'Asia/Shanghai'
    };
    let createdId: string = '';
    try {
      const created: Object = await alarmsConnector.invoke('alarms.create', createArgs);
      Logger.info(tag + 'create result=' + JSON.stringify(created));
      const rec: Record<string, Object> = created as Record<string, Object>;
      createdId = String(rec['id']);
    } catch (err) {
      const be: BusinessError = err as BusinessError;
      Logger.warn(tag + 'create FAILED: ' + JSON.stringify(err) + ' code=' + be.code + ' msg=' + be.message);
    }
    if (createdId.length > 0) {
      try {
        const listArgs: Record<string, Object> = { 'operationId': 'alarmtest-list-0001' };
        const listed: Object = await alarmsConnector.invoke('alarms.list', listArgs);
        Logger.info(tag + 'list result=' + JSON.stringify(listed));
      } catch (err) {
        Logger.warn(tag + 'list FAILED: ' + JSON.stringify(err));
      }
      try {
        const cancelArgs: Record<string, Object> = {
          'operationId': 'alarmtest-cancel-0001',
          'alarmId': createdId
        };
        const canceled: Object = await alarmsConnector.invoke('alarms.cancel', cancelArgs);
        Logger.info(tag + 'cancel result=' + JSON.stringify(canceled));
      } catch (err) {
        Logger.warn(tag + 'cancel FAILED: ' + JSON.stringify(err));
      }
    }
    // C) 响铃测试：留一个 3 分钟后的降级闹钟，观察日历提醒是否按时弹出
    const ringArgs: Record<string, Object> = {
      'operationId': 'alarmtest-ring-0001',
      'title': 'ALARMTEST 响铃测试',
      'fireDate': localOffsetIso(new Date(Date.now() + 180000)),
      'timeZone': 'Asia/Shanghai'
    };
    try {
      const ring: Object = await alarmsConnector.invoke('alarms.create', ringArgs);
      Logger.info(tag + 'ring-test scheduled, expect calendar reminder at '
        + localOffsetIso(new Date(Date.now() + 180000)) + ' result=' + JSON.stringify(ring));
    } catch (err) {
      Logger.warn(tag + 'ring-test FAILED: ' + JSON.stringify(err));
    }
    Logger.info(tag + 'end');
  }
}

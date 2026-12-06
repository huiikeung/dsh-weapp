import { abilityAccessCtrl, common, Permissions } from '@kit.AbilityKit';
import { reminderAgentManager } from '@kit.BackgroundTasksKit';
import { calendarManager } from '@kit.CalendarKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { ConnectorAdapter } from './DeviceConnectors';
import { PreferencesStore } from '../common/PreferencesStore';
import { Logger } from '../common/Logger';
import { NotificationService } from '../common/NotificationService';
import { FallbackCalendar } from './FallbackCalendar';

interface AlarmEntry {
  id: string;
  /** 'agent' = 系统代理提醒；'calendar' = Calendar Kit 日程（管控设备降级） */
  mode: string;
  reminderId: number;
  eventId: number;
  title: string;
  fireDate: string;
  timeZone: string;
}

interface AlarmRow {
  id: string;
  title: string;
  fireDate: string;
  timeZone: string;
  state: string;
  /** 实际投递方式：agent-reminder=系统代理提醒，calendar-event=无权益时降级为日历提醒 */
  deliver?: string;
}

interface AlarmCreated {
  id: string;
  title: string;
  fireDate: string;
  timeZone: string;
  state: string;
  operationId: string;
  status: string;
  /** 实际投递方式：agent-reminder=系统代理提醒，calendar-event=无权益时降级为日历提醒 */
  deliver?: string;
}

interface AlarmListed {
  items: AlarmRow[];
  truncated: boolean;
  source: string;
}

interface AlarmCanceled {
  id: string;
  operationId: string;
  status: string;
}

/** 闹钟降级专用日历账户（仅管控设备兜底时使用，独立于用户自己的日历） */
const ALARM_CALENDAR_ACCOUNT: calendarManager.CalendarAccount = {
  name: 'WhalenessAlarms',
  type: calendarManager.CalendarType.LOCAL,
  displayName: 'Whaleness 闹钟'
};

function uuid(): string {
  return 'xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx'.replace(/[xy]/g, (c: string): string => {
    const r: number = Math.floor(Math.random() * 16);
    const v: number = c === 'x' ? r : (r % 4 + 8);
    return v.toString(16);
  });
}

class AlarmsConnector implements ConnectorAdapter {
  id: string = 'alarms';
  private authorized: boolean = false;

  available(): boolean {
    return true;
  }

  async authorize(): Promise<boolean> {
    if (this.authorized) {
      return true;
    }
    const context: common.UIAbilityContext | undefined = AppStorage.get<common.UIAbilityContext>('uiAbilityContext');
    if (context === undefined) {
      return false;
    }
    // 代理提醒权限 + 日历读写权限（管控设备降级为 Calendar Kit 日程提醒时需要）
    const permissions: Permissions[] = ['ohos.permission.PUBLISH_AGENT_REMINDER', 'ohos.permission.READ_CALENDAR', 'ohos.permission.WRITE_CALENDAR'];
    try {
      const manager = abilityAccessCtrl.createAtManager();
      const result = await manager.requestPermissionsFromUser(context, permissions);
      // 代理提醒依赖系统通知：通知未开启时发布会失败
      const notifications: boolean = await NotificationService.ensureAuthorized(context);
      this.authorized = result.authResults.every((code: number) => code === 0) && notifications;
      return this.authorized;
    } catch (err) {
      Logger.warn('alarms authorize failed');
      return false;
    }
  }

  /** 网关是否支持 deliver 回执字段（hello capabilities: device-tool-receipts-v2） */
  private receiptsV2(): boolean {
    return AppStorage.get<boolean>('deviceToolReceiptsV2') ?? false;
  }

  private deliverOf(mode: string): string {
    return mode === 'calendar' ? 'calendar-event' : 'agent-reminder';
  }

  private load(): AlarmEntry[] {
    try {
      const raw: string = PreferencesStore.get().getString('connectors.alarms', '[]');
      const parsed: AlarmEntry[] = JSON.parse(raw) as AlarmEntry[];
      const list: AlarmEntry[] = [];
      for (const entry of parsed) {
        // 兼容旧结构（无 mode/eventId 字段的历史记录）
        list.push({
          id: entry.id,
          mode: entry.mode !== undefined ? entry.mode : 'agent',
          reminderId: entry.reminderId !== undefined ? entry.reminderId : 0,
          eventId: entry.eventId !== undefined ? entry.eventId : 0,
          title: entry.title,
          fireDate: entry.fireDate,
          timeZone: entry.timeZone
        });
      }
      return list;
    } catch (err) {
      return [];
    }
  }

  private save(list: AlarmEntry[]): void {
    PreferencesStore.get().putString('connectors.alarms', JSON.stringify(list));
  }

  /** 清理已过期/已失效的本机闹钟，释放系统「代理提醒」配额并保持降级日历干净。 */
  private async pruneExpired(): Promise<void> {
    const now: number = Date.now();
    const list: AlarmEntry[] = this.load();
    const keep: AlarmEntry[] = [];
    let changed: boolean = false;
    const context: common.UIAbilityContext | undefined = AppStorage.get<common.UIAbilityContext>('uiAbilityContext');
    let calendar: calendarManager.Calendar | undefined = undefined;
    for (const entry of list) {
      const at: number = Date.parse(entry.fireDate);
      if (Number.isFinite(at) && at <= now) {
        changed = true;
        if (entry.mode === 'calendar') {
          if (entry.eventId > 0 && context !== undefined) {
            if (calendar === undefined) {
              calendar = await FallbackCalendar.find(context, ALARM_CALENDAR_ACCOUNT);
            }
            if (calendar !== undefined) {
              try {
                await calendar.deleteEvent(entry.eventId);
              } catch (err) {
              }
            }
          }
        } else {
          try {
            await reminderAgentManager.cancelReminder(entry.reminderId);
          } catch (err) {
          }
        }
        continue;
      }
      keep.push(entry);
    }
    if (changed) {
      this.save(keep);
      Logger.info('alarms pruned expired n=' + (list.length - keep.length).toString());
    }
  }

  /**
   * 配额满（1700002）时清掉本 App 全部现存代理提醒再重试。
   * 代理提醒配额按 App 计：getAllValidReminders 返回的全部都是本 App 发布的，
   * 整体清空不会影响其他应用。
   */
  private async clearAllReminders(): Promise<void> {
    let cleared: number = 0;
    try {
      const infos: reminderAgentManager.ReminderInfo[] = await reminderAgentManager.getAllValidReminders();
      for (const info of infos) {
        try {
          await reminderAgentManager.cancelReminder(info.reminderId);
          cleared += 1;
        } catch (err) {
        }
      }
      Logger.info('alarms cleared valid reminders n=' + cleared.toString() + ' total=' + infos.length.toString());
    } catch (err) {
      try {
        await reminderAgentManager.cancelAllReminders();
        Logger.info('alarms cancelAllReminders fallback');
      } catch (cancelErr) {
        Logger.warn('alarms clear reminders failed');
      }
    }
    this.save([]);
  }

  /**
   * 管控设备降级：在专属日历建一条带定点提醒的日程（官方推荐的代理提醒替代方案）。
   * 返回日程 id。
   */
  private async createViaCalendar(context: common.UIAbilityContext, title: string, fireAt: Date): Promise<number> {
    const calendar: calendarManager.Calendar = await FallbackCalendar.obtain(context, ALARM_CALENDAR_ACCOUNT);
    const event: calendarManager.Event = {
      type: calendarManager.EventType.NORMAL,
      title: title,
      startTime: fireAt.getTime(),
      endTime: fireAt.getTime() + 300000,
      isAllDay: false,
      description: 'Whaleness 闹钟',
      reminderTime: [0]
    };
    return await calendar.addEvent(event);
  }

  private async create(args: Record<string, Object>): Promise<AlarmCreated> {
    const fireDate: string = String(args.fireDate);
    const date: Date = new Date(Date.parse(fireDate));
    const title: string = String(args.title);
    const timeZone: string = String(args.timeZone);
    // 一次性闹钟：用「日历提醒」在指定日期时间响铃（REMINDER_TYPE_ALARM 会按天重复）
    const reminder: reminderAgentManager.ReminderRequestCalendar = {
      reminderType: reminderAgentManager.ReminderType.REMINDER_TYPE_CALENDAR,
      dateTime: {
        year: date.getFullYear(),
        month: date.getMonth() + 1,
        day: date.getDate(),
        hour: date.getHours(),
        minute: date.getMinutes(),
        second: date.getSeconds()
      },
      title: title,
      content: title,
      // 响铃 60 秒并伴随长振动（API 26 起振动时长与响铃时长一致）
      ringDuration: 60,
      notificationId: Math.floor(Math.random() * 100000) + 1
    };
    await this.pruneExpired();
    let mode: string = 'agent';
    let reminderId: number = 0;
    let eventId: number = 0;
    let needCalendarFallback: boolean = false;
    try {
      reminderId = await reminderAgentManager.publishReminder(reminder);
    } catch (err) {
      const be: BusinessError = err as BusinessError;
      const message: string = be.message ?? JSON.stringify(err);
      Logger.warn('alarms publishReminder failed: code=' + be.code + ' ' + message);
      if (be.code === 1700001) {
        // 1700001 = Notification is not enabled：通知未开启，补授权后重试一次
        const ctx: common.UIAbilityContext | undefined = AppStorage.get<common.UIAbilityContext>('uiAbilityContext');
        const enabled: boolean = ctx !== undefined && await NotificationService.ensureAuthorized(ctx);
        if (!enabled) {
          throw new Error('notification_disabled');
        }
        try {
          reminderId = await reminderAgentManager.publishReminder(reminder);
        } catch (retryErr) {
          const retryBe: BusinessError = retryErr as BusinessError;
          if (retryBe.code === 1700002) {
            needCalendarFallback = true;
          } else {
            throw new Error('notification_disabled');
          }
        }
      } else if (be.code === 1700002) {
        // 1700002：真机对三方应用管控代理提醒（未申请开放权益时发布一律报此错，与数量无关）；
        // 也可能是真实配额满。先清掉本 App 全部现存代理提醒重试，仍失败则降级日历日程提醒。
        await this.clearAllReminders();
        try {
          reminderId = await reminderAgentManager.publishReminder(reminder);
        } catch (retryErr) {
          const retryBe: BusinessError = retryErr as BusinessError;
          Logger.warn('alarms publishReminder retry failed: code=' + retryBe.code);
          if (retryBe.code === 1700001) {
            throw new Error('notification_disabled');
          }
          needCalendarFallback = true;
        }
      } else {
        throw new Error(message.length > 0 ? message : 'publish_reminder_failed');
      }
    }
    if (needCalendarFallback) {
      Logger.info('alarms fallback to calendar event (device restricts agent reminders)');
      const ctx: common.UIAbilityContext | undefined = AppStorage.get<common.UIAbilityContext>('uiAbilityContext');
      if (ctx === undefined) {
        throw new Error('reminder_limit_reached');
      }
      try {
        eventId = await this.createViaCalendar(ctx, title, date);
        mode = 'calendar';
        Logger.info('alarms created via calendar eventId=' + eventId.toString());
      } catch (calErr) {
        const calBe: BusinessError = calErr as BusinessError;
        Logger.warn('alarms calendar fallback failed: code=' + calBe.code + ' ' + calBe.message);
        throw new Error('reminder_limit_reached');
      }
    }
    const id: string = uuid();
    const entry: AlarmEntry = {
      id: id, mode: mode, reminderId: reminderId, eventId: eventId,
      title: title, fireDate: fireDate, timeZone: timeZone
    };
    const list: AlarmEntry[] = this.load();
    list.push(entry);
    this.save(list);
    Logger.info('alarms created id=' + id.slice(0, 8) + ' mode=' + mode + ' fire=' + fireDate);
    const created: AlarmCreated = {
      id: id, title: title, fireDate: fireDate, timeZone: timeZone,
      state: 'scheduled', operationId: String(args.operationId), status: 'created'
    };
    if (this.receiptsV2()) {
      created.deliver = this.deliverOf(mode);
    }
    return created;
  }

  private async list(): Promise<AlarmListed> {
    await this.pruneExpired();
    const rows: AlarmRow[] = [];
    this.load().forEach((entry: AlarmEntry) => {
      const row: AlarmRow = {
        id: entry.id, title: entry.title, fireDate: entry.fireDate,
        timeZone: entry.timeZone, state: 'scheduled'
      };
      if (this.receiptsV2()) {
        row.deliver = this.deliverOf(entry.mode);
      }
      rows.push(row);
    });
    return {
      items: rows.slice(0, 100), truncated: rows.length > 100,
      source: 'whaleness-host-alarms'
    };
  }

  private async cancelAlarm(args: Record<string, Object>): Promise<AlarmCanceled> {
    const id: string = String(args.alarmId);
    const list: AlarmEntry[] = this.load();
    const index: number = list.findIndex((entry: AlarmEntry) => entry.id === id);
    if (index >= 0) {
      const entry: AlarmEntry = list[index];
      if (entry.mode === 'calendar') {
        if (entry.eventId > 0) {
          const context: common.UIAbilityContext | undefined = AppStorage.get<common.UIAbilityContext>('uiAbilityContext');
          if (context !== undefined) {
            const calendar: calendarManager.Calendar | undefined = await FallbackCalendar.find(context, ALARM_CALENDAR_ACCOUNT);
            if (calendar !== undefined) {
              try {
                await calendar.deleteEvent(entry.eventId);
              } catch (err) {
                Logger.warn('alarm calendar delete failed');
              }
            }
          }
        }
      } else {
        try {
          await reminderAgentManager.cancelReminder(entry.reminderId);
        } catch (err) {
          Logger.warn('alarm cancel failed');
        }
      }
      list.splice(index, 1);
      this.save(list);
    }
    return {
      id: id, operationId: String(args.operationId), status: 'cancelled'
    };
  }

  async invoke(tool: string, args: Record<string, Object>): Promise<Object> {
    if (tool === 'alarms.create') {
      return await this.create(args) as Object;
    }
    if (tool === 'alarms.list') {
      return await this.list() as Object;
    }
    if (tool === 'alarms.cancel') {
      return await this.cancelAlarm(args);
    }
    throw new Error('tool_unsupported');
  }

  cancel(invocationId: string): void {
  }
}

export const alarmsConnector: AlarmsConnector = new AlarmsConnector();

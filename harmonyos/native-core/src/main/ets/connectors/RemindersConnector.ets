import { abilityAccessCtrl, common, Permissions } from '@kit.AbilityKit';
import { reminderAgentManager } from '@kit.BackgroundTasksKit';
import { calendarManager } from '@kit.CalendarKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { ConnectorAdapter } from './DeviceConnectors';
import { Logger } from '../common/Logger';
import { NotificationService } from '../common/NotificationService';
import { FallbackCalendar } from './FallbackCalendar';

interface ReminderRow {
  title: string;
  completed: boolean;
  dueDate: string | null;
  /** 实际投递方式：agent-reminder=系统代理提醒，calendar-event=无权益时降级为日历提醒 */
  deliver?: string;
}

interface RemindersResult {
  items: ReminderRow[];
  collectedAt: string;
  timeZone: string;
  source: string;
}

interface CreatedReminder {
  id: string;
  title: string;
  dueDate: string | null;
  timeZone: string;
  notify: boolean;
  priority: number;
  operationId: string;
  status: string;
  /** 实际投递方式：agent-reminder=系统代理提醒，calendar-event=无权益时降级为日历提醒 */
  deliver?: string;
}

/** 提醒降级专用日历账户（仅管控设备兜底时使用，独立于用户自己的日历） */
const REMINDER_CALENDAR_ACCOUNT: calendarManager.CalendarAccount = {
  name: 'WhalenessReminders',
  type: calendarManager.CalendarType.LOCAL,
  displayName: 'Whaleness 提醒'
};

class RemindersConnector implements ConnectorAdapter {
  id: string = 'reminders';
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
      // 代理提醒依赖系统通知开关
      const notifications: boolean = await NotificationService.ensureAuthorized(context);
      this.authorized = result.authResults.every((code: number) => code === 0) && notifications;
      return this.authorized;
    } catch (err) {
      Logger.warn('reminders authorize failed');
      return false;
    }
  }

  /** 网关是否支持 deliver 回执字段（hello capabilities: device-tool-receipts-v2） */
  private receiptsV2(): boolean {
    return AppStorage.get<boolean>('deviceToolReceiptsV2') ?? false;
  }

  private async list(args: Record<string, Object>): Promise<RemindersResult> {
    const rows: ReminderRow[] = [];
    // 1) 系统代理提醒
    try {
      const reminders: reminderAgentManager.ReminderRequest[] = await reminderAgentManager.getValidReminders();
      reminders.forEach((item: reminderAgentManager.ReminderRequest) => {
        let due: string | null = null;
        if (item.reminderType === reminderAgentManager.ReminderType.REMINDER_TYPE_CALENDAR) {
          const calendar = item as reminderAgentManager.ReminderRequestCalendar;
          const date: Date = new Date(calendar.dateTime.year, calendar.dateTime.month - 1, calendar.dateTime.day,
            calendar.dateTime.hour, calendar.dateTime.minute, 0);
          due = date.toISOString();
        }
        const row: ReminderRow = {
          title: item.title !== undefined ? item.title : '提醒',
          completed: false,
          dueDate: due
        };
        if (this.receiptsV2()) {
          row.deliver = 'agent-reminder';
        }
        rows.push(row);
      });
    } catch (err) {
      Logger.warn('reminders agent list failed');
    }
    // 2) 降级通道创建的日程（管控设备上代理提醒不可用，提醒落在专属日历）
    const context: common.UIAbilityContext | undefined = AppStorage.get<common.UIAbilityContext>('uiAbilityContext');
    if (context !== undefined) {
      const calendar: calendarManager.Calendar | undefined = await FallbackCalendar.find(context, REMINDER_CALENDAR_ACCOUNT);
      if (calendar !== undefined) {
        try {
          const events: calendarManager.Event[] = await calendar.getEvents();
          events.forEach((event: calendarManager.Event) => {
            const row: ReminderRow = {
              title: event.title !== undefined && event.title.length > 0 ? event.title : '提醒',
              completed: false,
              dueDate: event.startTime !== undefined ? new Date(event.startTime).toISOString() : null
            };
            if (this.receiptsV2()) {
              row.deliver = 'calendar-event';
            }
            rows.push(row);
          });
        } catch (err) {
          Logger.warn('reminders calendar list failed');
        }
      }
    }
    return {
      items: rows.slice(0, 100),
      collectedAt: new Date().toISOString(),
      timeZone: String(args.timeZone),
      source: 'whaleness-agent-reminders'
    };
  }

  /**
   * 管控设备降级：在专属日历建一条带定点提醒的日程（官方推荐的代理提醒替代方案）。
   */
  private async createViaCalendar(context: common.UIAbilityContext, title: string, notes: string, startAt: Date): Promise<number> {
    const calendar: calendarManager.Calendar = await FallbackCalendar.obtain(context, REMINDER_CALENDAR_ACCOUNT);
    const event: calendarManager.Event = {
      type: calendarManager.EventType.NORMAL,
      title: title,
      startTime: startAt.getTime(),
      endTime: startAt.getTime() + 300000,
      isAllDay: false,
      description: notes.length > 0 ? notes : 'Whaleness 提醒',
      reminderTime: [0]
    };
    return await calendar.addEvent(event);
  }

  private async create(args: Record<string, Object>): Promise<CreatedReminder> {
    const title: string = String(args.title);
    const timeZone: string = String(args.timeZone);
    const notify: boolean = args.notify !== false;
    const priority: number = args.priority !== undefined ? Number(args.priority) : 0;
    const due: string | null = args.dueDate !== undefined ? String(args.dueDate) : null;
    const notes: string = args.notes !== undefined ? String(args.notes) : '';
    const reminder: reminderAgentManager.ReminderRequestTimer = {
      reminderType: reminderAgentManager.ReminderType.REMINDER_TYPE_TIMER,
      title: title,
      content: notes,
      notificationId: Math.floor(Math.random() * 100000) + 1,
      triggerTimeInSeconds: due !== null ? Math.max(1, Math.floor((Date.parse(due) - Date.now()) / 1000)) : 60
    };
    let id: string = '';
    let needCalendarFallback: boolean = false;
    try {
      id = String(await reminderAgentManager.publishReminder(reminder));
    } catch (err) {
      const be: BusinessError = err as BusinessError;
      const message: string = be.message ?? JSON.stringify(err);
      Logger.warn('reminders publish failed: code=' + be.code + ' ' + message);
      if (be.code === 1700001) {
        const ctx: common.UIAbilityContext | undefined = AppStorage.get<common.UIAbilityContext>('uiAbilityContext');
        const enabled: boolean = ctx !== undefined && await NotificationService.ensureAuthorized(ctx);
        if (!enabled) {
          throw new Error('notification_disabled');
        }
        try {
          id = String(await reminderAgentManager.publishReminder(reminder));
        } catch (retryErr) {
          const retryBe: BusinessError = retryErr as BusinessError;
          if (retryBe.code === 1700002) {
            needCalendarFallback = true;
          } else {
            throw new Error('notification_disabled');
          }
        }
      } else if (be.code === 1700002) {
        // 真机管控：三方未申请「代理提醒」权益时发布一律 1700002（与数量无关）。
        // 清一次再重试，仍失败降级为 Calendar Kit 日程提醒。
        Logger.warn('reminders over limit, cancel all before retry');
        try {
          await reminderAgentManager.cancelAllReminders();
        } catch (cancelErr) {
          Logger.warn('reminders cancelAll failed');
        }
        try {
          id = String(await reminderAgentManager.publishReminder(reminder));
        } catch (retryErr) {
          const retryBe: BusinessError = retryErr as BusinessError;
          if (retryBe.code === 1700001) {
            throw new Error('notification_disabled');
          }
          needCalendarFallback = true;
        }
      } else {
        throw new Error(message.length > 0 ? message : 'publish_reminder_failed');
      }
    }
    let deliverMode: string = 'agent';
    if (needCalendarFallback) {
      Logger.info('reminders fallback to calendar event (device restricts agent reminders)');
      const ctx: common.UIAbilityContext | undefined = AppStorage.get<common.UIAbilityContext>('uiAbilityContext');
      if (ctx === undefined) {
        throw new Error('reminder_limit_reached');
      }
      // 无到期时间的提醒：与代理提醒旧行为对齐，落在 60 秒后
      const startAt: Date = due !== null ? new Date(Date.parse(due)) : new Date(Date.now() + 60000);
      try {
        const eventId: number = await this.createViaCalendar(ctx, title, notes, startAt);
        id = String(eventId);
        deliverMode = 'calendar';
        Logger.info('reminders created via calendar eventId=' + eventId.toString());
      } catch (calErr) {
        const calBe: BusinessError = calErr as BusinessError;
        Logger.warn('reminders calendar fallback failed: code=' + calBe.code + ' ' + calBe.message);
        throw new Error('reminder_limit_reached');
      }
    }
    const created: CreatedReminder = {
      id: id,
      title: title,
      dueDate: due,
      timeZone: timeZone,
      notify: notify,
      priority: priority,
      operationId: String(args.operationId),
      status: 'created'
    };
    if (this.receiptsV2()) {
      created.deliver = deliverMode === 'calendar' ? 'calendar-event' : 'agent-reminder';
    }
    return created;
  }

  async invoke(tool: string, args: Record<string, Object>): Promise<Object> {
    if (tool === 'reminders.list') {
      return await this.list(args) as Object;
    }
    if (tool === 'reminders.create') {
      return await this.create(args) as Object;
    }
    throw new Error('tool_unsupported');
  }

  cancel(invocationId: string): void {
  }
}

export const remindersConnector: RemindersConnector = new RemindersConnector();

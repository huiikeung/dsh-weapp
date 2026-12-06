import { common } from '@kit.AbilityKit';
import { calendarManager } from '@kit.CalendarKit';
import { Logger } from '../common/Logger';

/**
 * 代理提醒的 Calendar Kit 降级通道。
 * 商用 HarmonyOS 设备（手机/平板/PC）对三方应用管控代理提醒：未在 AGC 申请
 * 「代理提醒」开放权益时，publishReminder 一律失败（报 1700002，与提醒数量无关）。
 * 官方指引此时用 Calendar Kit 日程提醒替代：维护应用专属日历账户（打开
 * enableReminder），日程设置 reminderTime 实现定点提醒。申请到权益后代理提醒
 * 主路径自动恢复，本通道仅作为降级。
 */
export class FallbackCalendar {
  /** 获取（不存在则创建）专属日历，并确保提醒开关打开。 */
  static async obtain(context: common.UIAbilityContext, account: calendarManager.CalendarAccount): Promise<calendarManager.Calendar> {
    const manager: calendarManager.CalendarManager = calendarManager.getCalendarManager(context);
    let calendar: calendarManager.Calendar;
    try {
      calendar = await manager.getCalendar(account);
    } catch (err) {
      calendar = await manager.createCalendar(account);
    }
    try {
      const config: calendarManager.CalendarConfig = calendar.getConfig();
      if (config.enableReminder !== true) {
        const enabled: calendarManager.CalendarConfig = { enableReminder: true };
        await calendar.setConfig(enabled);
      }
    } catch (err) {
      Logger.warn('fallback calendar setConfig failed');
    }
    return calendar;
  }

  /** 仅获取已存在的专属日历；不存在返回 undefined（避免只读操作创建账户）。 */
  static async find(context: common.UIAbilityContext, account: calendarManager.CalendarAccount): Promise<calendarManager.Calendar | undefined> {
    const manager: calendarManager.CalendarManager = calendarManager.getCalendarManager(context);
    try {
      return await manager.getCalendar(account);
    } catch (err) {
      return undefined;
    }
  }
}

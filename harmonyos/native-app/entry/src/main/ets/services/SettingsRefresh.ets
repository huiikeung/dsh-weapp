/**
 * 设置页「隧道卡片」刷新标记。
 *
 * 原因：设置页用 NavDestination 栈内返回时会被复用，ArkUI 在页面隐藏期间收到的
 * 状态/AppStorage 变更不会把这一帧标脏，导致从 Tailscale / EasyTier 二级页返回后，
 * 「连接」卡片里的两个隧道块状态还是旧值（必须退出设置再进才更新）。
 *
 * 做法：二级页离开时打标记，设置页 onShown 消费标记后用同路由重建自己一次，
 * 新实例在 aboutToAppear 里读到的就是最新状态。
 */
let settingsDirty: boolean = false;

export function markSettingsDirty(): void {
  settingsDirty = true;
}

export function consumeSettingsDirty(): boolean {
  const value: boolean = settingsDirty;
  settingsDirty = false;
  return value;
}

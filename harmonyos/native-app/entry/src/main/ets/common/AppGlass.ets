/**
 * APP 玻璃标准（Liquid Glass）
 *
 * 这是本 App 唯一的「xx 玻璃」标准样式，深色/浅色分档：
 *   深色：底色 rgba(0,0,0,0.72) + backdropBlur(44) + 描边 0.20（黑底透黑，接近页面黑 + 一点模糊）
 *   浅色：底色 rgba(248,248,250,0.78) + backdropBlur(26) + 描边 0.90（未改动）
 * 圆角 16 / 投影 radius 14 offsetY 6 两档一致。
 * 以后任何需求说「加个玻璃样式 / 做成玻璃效果」，默认直接用这里的常量与函数，不要再各写一套。
 *
 * 观感：中性半透明底 + 纯背景模糊（不叠系统主题材质）+ 白色高光细边 + 中性投影。
 *
 * 用法：
 *   .backgroundColor(appGlassFill(this.isDark))
 *   .backdropBlur(APP_GLASS_BLUR)
 *   .borderRadius(APP_GLASS_RADIUS)
 *   .clip(true)
 *   .border({ width: 1, color: appGlassBorderColor(this.isDark) })
 *   .shadow(appGlassShadow(this.isDark))
 */

/** 标准圆角（vp） */
/**
 * Native glass dialog style (system ImmersiveMaterial, same as sheets/menus).
 */
import { uiMaterial } from '@kit.ArkUI';

export const APP_GLASS_RADIUS: number = 16;

/** 标准背景模糊强度（浅色）；深色用 appGlassBlur() 的更强档以对齐原生菜单 */
export const APP_GLASS_BLUR: number = 26;

/** 深色下模糊更强：原生菜单（COMPONENT_THICK 材质）实测背景内容糊得更彻底，浅色不变 */
export function appGlassBlur(isDark: boolean): number {
  return isDark ? 44 : APP_GLASS_BLUR;
}

/**
 * 标准玻璃底色：直接对齐系统原生弹窗（右上角「⋯」菜单）的材质色/不透明度，
 * 深色 rgba(61,61,61,0.72)、浅色 rgba(248,248,250,0.78)；模糊由 backdropBlur 提供。
 */
export function appGlassFill(isDark: boolean): string {
  // 深色底：原生那种「透黑」——基色压暗、保留较多透光，靠中等模糊打散背景细节：
  // 深色对齐原生菜单的关键：底是「黑」而不是灰——纯黑页面上的合成就等于页面黑（面板融进黑背景），
  // 只有背后的亮部以 ~28% 透进来并被 44 的模糊摊开，形成原生那种「接近页面黑 + 一点模糊」的观感。
  return isDark ? 'rgba(0,0,0,0.72)' : 'rgba(248,248,250,0.78)';
}

/** 标准高光细边：深色 20% 白（实测原生菜单描边比旧值亮一档）、浅色 90% 白 */
export function appGlassBorderColor(isDark: boolean): string {
  return isDark ? 'rgba(255,255,255,0.20)' : 'rgba(255,255,255,0.90)';
}

/** 标准投影：与系统菜单同档悬浮感 */
export function appGlassShadow(isDark: boolean): ShadowOptions {
  return {
    radius: 14,
    color: isDark ? 'rgba(0,0,0,0.45)' : 'rgba(16,19,24,0.12)',
    offsetX: 0,
    offsetY: 6
  };
}

/**
 * 原生玻璃弹窗（系统材质档）：与鸿蒙原生 AlertDialog 同款观感——
 * 系统 Material 模糊（backgroundBlurStyle）+ 半透明底 + 发丝边 + 悬浮投影。
 * 用法：
 *   .backgroundColor(appGlassDialogFill(this.isDark))
 *   .backgroundBlurStyle(appGlassDialogBlurStyle(this.isDark),
 *     { colorMode: this.isDark ? ThemeColorMode.DARK : ThemeColorMode.LIGHT })
 *   .border({ width: 0.5, color: appGlassDialogBorderColor(this.isDark) })
 *   .shadow(appGlassShadow(this.isDark))
 *   .borderRadius(28)（会话页小弹窗用 APP_GLASS_RADIUS）
 */
export function appGlassDialogFill(isDark: boolean): string {
  return isDark ? 'rgba(44,46,52,0.70)' : 'rgba(255,255,255,0.72)';
}

/** 原生玻璃弹窗的系统材质模糊档：深色更厚（原生深色弹窗更实），浅色标准 */
export function appGlassDialogBlurStyle(isDark: boolean): BlurStyle {
  return isDark ? BlurStyle.COMPONENT_ULTRA_THICK : BlurStyle.COMPONENT_THICK;
}

/** 原生玻璃弹窗发丝边：深色 22% 白 / 浅色 65% 白 */
export function appGlassDialogBorderColor(isDark: boolean): string {
  return isDark ? 'rgba(255,255,255,0.22)' : 'rgba(255,255,255,0.65)';
}

/**
 * 原生沉浸光感玻璃材质（与系统半模态 / 系统菜单同款 THICK 玻璃）。
 * 设备不支持时返回 undefined，调用方回落 AppGlass 自绘玻璃。
 * 用法：
 *   .systemMaterial(appGlassDialogMaterial(this.isDark))
 *   .backgroundColor(supported ? '#00000000' : appGlassFill(this.isDark))
 */
export function appGlassDialogMaterial(isDark: boolean): uiMaterial.Material | undefined {
  try {
    if (!uiMaterial.isImmersiveMaterialSupported()) {
      return undefined;
    }
    return new uiMaterial.ImmersiveMaterial({
      style: uiMaterial.ImmersiveStyle.THICK,
      // 浅色叠白做「奶白」，深色几乎不叠白保持通透（与切换主机/团队半模态同参数）
      materialColor: isDark ? 'rgba(255,255,255,0.02)' : 'rgba(255,255,255,0.34)',
      colorInvert: true,
      applyShadow: true
    });
  } catch (err) {
    return undefined;
  }
}

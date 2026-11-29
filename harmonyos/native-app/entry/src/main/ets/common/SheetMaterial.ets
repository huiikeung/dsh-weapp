/**
 * 底部弹窗系统材质（与首页 Chief 卡同一套）：
 * 支持沉浸材质的系统用 ImmersiveMaterial（透明底 + 系统玻璃），否则退回半透明实色。
 */
import { uiMaterial } from '@kit.ArkUI';

export function immersiveSheetSupported(): boolean {
  try {
    return uiMaterial.isImmersiveMaterialSupported();
  } catch (error) {
    return false;
  }
}

/** 半模态同款材质参数：THICK + 赋色 + 颜色反转 + 系统投影 + 沉浸光感交互（bindSheet 与组件背板共用一份定义） */
function createSheetMaterial(isDark: boolean): uiMaterial.ImmersiveMaterial {
  return new uiMaterial.ImmersiveMaterial({
    style: uiMaterial.ImmersiveStyle.THICK,
    materialColor: isDark ? 'rgba(255,255,255,0.02)' : 'rgba(255,255,255,0.34)',
    colorInvert: true,
    applyShadow: true,
    // 沉浸光感：按压缩放形变 + 手指流光跟随（光随指动），与 HdsGlassSurface 同一套开关
    interactive: true,
    lightEffect: {}
  });
}

export function sheetSystemMaterial(isDark: boolean): uiMaterial.Material | undefined {
  if (!immersiveSheetSupported()) {
    return undefined;
  }
  return createSheetMaterial(isDark);
}

/**
 * 组件级（底部悬浮 TabBar 背板）用的半模态同款材质：
 * 参数与 sheetSystemMaterial 完全一致，只是返回类型收窄成 ImmersiveMaterial
 * （Tabs 的 barFloatingStyle.systemMaterial 只接这个子类型）。
 * 设备不支持沉浸材质时返回 undefined，调用方需退回实色底。
 */
export function sheetLookMaterial(isDark: boolean): uiMaterial.ImmersiveMaterial | undefined {
  if (!immersiveSheetSupported()) {
    return undefined;
  }
  return createSheetMaterial(isDark);
}

/**
 * 展开输入弹窗（bindPopup systemMaterial）专用材质：
 * REGULAR 级磨砂（比半模态的 THICK 更透，对齐系统菜单的透光感）+ 沉浸光感（按压缩放 + 光随指动），
 * 浅色低赋色 —— 卡体要能隐约看到页面内容，不是一块实色。
 */
function createComposerPopupMaterial(isDark: boolean): uiMaterial.ImmersiveMaterial {
  return new uiMaterial.ImmersiveMaterial({
    style: uiMaterial.ImmersiveStyle.REGULAR,
    materialColor: isDark ? 'rgba(255,255,255,0.02)' : 'rgba(255,255,255,0.22)',
    colorInvert: true,
    applyShadow: true,
    interactive: true,
    lightEffect: {}
  });
}

export function composerPopupMaterial(isDark: boolean): uiMaterial.Material | undefined {
  if (!immersiveSheetSupported()) {
    return undefined;
  }
  return createComposerPopupMaterial(isDark);
}

export function sheetFallbackColor(isDark: boolean): string {
  return isDark ? '#2E2E2E' : '#F7F8FA';
}

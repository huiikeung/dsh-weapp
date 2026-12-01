/**
 * libharness_bg.so：首页深海流体背景实时渲染器（XComponent surface + EGL/GLES3）。
 * 精确移植 iOS HarnessBackground.metal（harnessFluid），时钟复刻
 * HarnessBackgroundAnimationClock（2001 纪元墙钟 − 暂停累积，mod 4096）。
 */
export const setFluidPaused: (paused: boolean) => void;
export const setFluidTablet: (tablet: boolean) => void;
export const getFluidStatus: () => string;

import { deviceInfo } from '@kit.BasicServicesKit';
import { util } from '@kit.ArkTS';

/**
 * 手机身份名称（用于网关「可信设备」展示）。
 *
 * 网关只在握手头部 `X-DSH-Device-Name`（UTF-8 标准 Base64）或连接器登记帧里
 * 才能拿到名称；没有的话只能回退成「鸿蒙设备」这类平台名。这里取品牌 + 市场名
 * （优先 marketName，其次 productModel/productModelAlias），例如 "HUAWEI Mate 60"。
 */

function clean(value: string): string {
  if (typeof value !== 'string') {
    return '';
  }
  return value.replace(/[\u0000-\u001f\u007f]/g, '').trim();
}

/** 真实机型名，例如 "HUAWEI Mate 60"；信息缺失时退回 "HarmonyOS"。 */
export function deviceModelName(): string {
  const brand: string = clean(deviceInfo.brand);
  let model: string = clean(deviceInfo.marketName);
  if (model.length === 0) {
    model = clean(deviceInfo.productModel);
  }
  if (model.length === 0) {
    model = clean(deviceInfo.productModelAlias);
  }
  let name: string = model;
  if (model.length === 0) {
    name = brand;
  } else if (brand.length > 0 && !model.toLowerCase().startsWith(brand.toLowerCase())) {
    name = brand + ' ' + model;
  }
  if (name.length === 0) {
    name = 'HarmonyOS';
  }
  return name.slice(0, 80);
}

/** 握手头 `X-DSH-Device-Name` 的值：UTF-8 名称的标准 Base64。 */
export function deviceNameHeader(): string {
  const bytes: Uint8Array = new util.TextEncoder().encodeInto(deviceModelName());
  return new util.Base64Helper().encodeToStringSync(bytes);
}

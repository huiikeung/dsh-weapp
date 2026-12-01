/**
 * GenUI 卡片 action codec —— ArkTS 版
 *
 * 逐行对齐 Kotlin 参考实现：
 * shared/src/commonMain/kotlin/com/clarklevis/dsh/shared/projection/GenuiAction.kt
 *
 * 语义（fail-closed）：
 * - action JSON 来自 WebView 桥：`{"version":1,"action":"<name>","payload":{...}}`；
 * - 长度/深度/字段类型全部校验，任何一项不合法都返回 null（不能把畸形 action 送进网关）；
 * - action 名去 NUL、trim、≤128 字符且不允许换行；
 * - payload 必须对象且序列化后 ≤7000 字符；
 * - copy/copy-text → COPY_TEXT；expand/expand-details/details → EXPAND_DETAILS；
 *   其余 → SEND_MESSAGE，正文固定 `[genui-action] <name> <payloadJson>`，杜绝斜杠命令注入。
 *
 * ArkTS 严格模式：不使用 any/unknown，JSON.parse 后 as Object，再用 isRecord/recordString
 * 等辅助函数访问；JSON 对象用 Record<string, Object>，数组用 Object[]。
 */

/** 卡片 action 的语义分类。 */
export enum GenuiActionType {
  SEND_MESSAGE = 'SEND_MESSAGE',
  COPY_TEXT = 'COPY_TEXT',
  EXPAND_DETAILS = 'EXPAND_DETAILS'
}

/** 解码后的卡片 action。 */
export interface GenuiAction {
  type: GenuiActionType;
  blockId: string;
  text?: string;
  details?: string;
  action?: string;
  payloadJson?: string;
}

type JsonRecord = Record<string, Object>;

function isRecord(value: Object | null | undefined): boolean {
  return value !== null && value !== undefined && typeof value === 'object' && !Array.isArray(value);
}

function asRecord(value: Object | null | undefined): JsonRecord | null {
  return isRecord(value) ? value as JsonRecord : null;
}

function isBlank(text: string): boolean {
  return text.trim().length === 0;
}

/** JsonObject.string(name)：仅字符串原始值返回，缺失/非字符串返回 null。 */
function recordString(source: JsonRecord, name: string): string | null {
  const value: Object | undefined = source[name];
  return typeof value === 'string' ? value as string : null;
}

function parseJsonObject(rawJson: string): JsonRecord | null {
  try {
    const parsed: Object = JSON.parse(rawJson) as Object;
    return asRecord(parsed);
  } catch (_error) {
    return null;
  }
}

/** payload.textValue()：按 text / value / content / label / message 顺序找第一个字符串。 */
function payloadTextValue(payload: JsonRecord): string | null {
  const names: string[] = ['text', 'value', 'content', 'label', 'message'];
  for (const name of names) {
    const value: Object | undefined = payload[name];
    if (typeof value === 'string') {
      return value as string;
    }
  }
  return null;
}

/** payload.detailsValue()：字符串原样返回，对象/数组返回紧凑 JSON，其余 null。 */
function payloadDetailsValue(payload: JsonRecord): string | null {
  const value: Object | undefined = payload['details'];
  if (typeof value === 'string') {
    return value as string;
  }
  const record: JsonRecord | null = asRecord(value);
  if (record !== null) {
    return JSON.stringify(record);
  }
  if (Array.isArray(value)) {
    return JSON.stringify(value as Object[]);
  }
  return null;
}

/** cleanText：去 NUL、trim，非空且 ≤maxChars 才返回。 */
function cleanText(value: string | null, maxChars: number = 8192): string | null {
  if (value === null) {
    return null;
  }
  const cleaned: string = value.replace(/\u0000/g, '').trim();
  if (cleaned.length === 0 || cleaned.length > maxChars) {
    return null;
  }
  return cleaned;
}

/** 对齐 Kotlin safeJsonStructure：括号配平 + 字符串感知，深度 ≤32。 */
function safeJsonStructure(rawJson: string): boolean {
  const maxDepth: number = 32;
  let depth: number = 0;
  let inString: boolean = false;
  let escaped: boolean = false;
  let index: number = 0;
  while (index < rawJson.length) {
    const char: string = rawJson.charAt(index);
    index += 1;
    if (inString) {
      if (escaped) {
        escaped = false;
      } else if (char === '\\') {
        escaped = true;
      } else if (char === '"') {
        inString = false;
      }
      continue;
    }
    if (char === '"') {
      inString = true;
    } else if (char === '{' || char === '[') {
      depth += 1;
      if (depth > maxDepth) {
        return false;
      }
    } else if (char === '}' || char === ']') {
      depth -= 1;
      if (depth < 0) {
        return false;
      }
    }
  }
  return !inString && depth === 0;
}

/** GenuiActionCodec：严格照 Kotlin decode（长度上限、version 必须数字 1、action 名清洗、payload 上限）。 */
export class GenuiActionCodec {
  static readonly MAX_ACTION_CHARS: number = 16384;
  static readonly MAX_ACTION_NAME_CHARS: number = 128;
  static readonly MAX_TEXT_CHARS: number = 8192;
  static readonly MAX_PAYLOAD_CHARS: number = 7000;

  /**
   * 解码一条 GenUI action JSON。
   * @param actionJson WebView 桥上报的 action JSON 原文
   * @param expectedBlockId 期望的卡片段 id（null 表示不校验，对齐 Kotlin 可选参数）
   */
  static decode(actionJson: string, expectedBlockId: string | null = null): GenuiAction | null {
    try {
      if (actionJson.length > GenuiActionCodec.MAX_ACTION_CHARS || isBlank(actionJson)) {
        return null;
      }
      if (expectedBlockId !== null && (isBlank(expectedBlockId) || expectedBlockId.length > 512)) {
        return null;
      }
      if (!safeJsonStructure(actionJson)) {
        return null;
      }
      const root: JsonRecord | null = parseJsonObject(actionJson);
      if (root === null) {
        return null;
      }
      const version: Object | undefined = root['version'];
      const rawAction: string | null = recordString(root, 'action');
      const payloadValue: Object | undefined = root['payload'];
      const payload: JsonRecord | null = asRecord(payloadValue);
      if (typeof version !== 'number' || version !== 1 || rawAction === null || payload === null) {
        return null;
      }

      const action: string = rawAction.replace(/\u0000/g, '').trim();
      if (action.length === 0 || action.length > GenuiActionCodec.MAX_ACTION_NAME_CHARS ||
        action.indexOf('\n') >= 0 || action.indexOf('\r') >= 0
      ) {
        return null;
      }

      const payloadJson: string = JSON.stringify(payload);
      if (payloadJson.length > GenuiActionCodec.MAX_PAYLOAD_CHARS) {
        return null;
      }

      const suppliedText: string | null = payloadTextValue(payload);
      const blockId: string = expectedBlockId === null ? '' : expectedBlockId;
      const lowered: string = action.toLowerCase();

      if (lowered === 'copy' || lowered === 'copy-text') {
        const text: string | null = cleanText(suppliedText, GenuiActionCodec.MAX_TEXT_CHARS);
        if (text === null) {
          return null;
        }
        return {
          type: GenuiActionType.COPY_TEXT,
          blockId: blockId,
          text: text,
          action: action,
          payloadJson: payloadJson
        };
      }

      if (lowered === 'expand' || lowered === 'expand-details' || lowered === 'details') {
        const detailsSource: string | null = payloadDetailsValue(payload);
        const details: string | null = cleanText(
          detailsSource !== null ? detailsSource : suppliedText,
          GenuiActionCodec.MAX_TEXT_CHARS
        );
        if (details === null) {
          return null;
        }
        return {
          type: GenuiActionType.EXPAND_DETAILS,
          blockId: blockId,
          details: details,
          action: action,
          payloadJson: payloadJson
        };
      }

      // 保留 action 名与结构化 payload（choices/switch/slider/button/submit 的 answers/fields
      // 同名键不会被覆盖），统一 `[genui-action]` 前缀保证斜杠命令无法注入。
      const semanticText: string = Object.keys(payload).length === 0
        ? '[genui-action] ' + action
        : '[genui-action] ' + action + ' ' + payloadJson;
      const message: string | null = cleanText(semanticText, GenuiActionCodec.MAX_TEXT_CHARS);
      if (message === null) {
        return null;
      }
      return {
        type: GenuiActionType.SEND_MESSAGE,
        blockId: blockId,
        text: message,
        action: action,
        payloadJson: payloadJson
      };
    } catch (_error) {
      return null;
    }
  }
}

/**
 * 解码一条 GenUI action JSON（对齐 Kotlin GenuiActionCodec.decode 的便捷入口）。
 * expectedBlockId 必须是当前卡片段 id；空串/超 512 字符直接拒绝。
 */
export function decodeGenuiAction(actionJson: string, expectedBlockId: string): GenuiAction | null {
  return GenuiActionCodec.decode(actionJson, expectedBlockId);
}

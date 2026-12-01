/**
 * GenUI Markdown 分段解析器 —— ArkTS 版
 *
 * 逐行对齐 Kotlin 参考实现：
 * shared/src/commonMain/kotlin/com/clarklevis/dsh/shared/projection/GenuiSegments.kt
 *
 * 语义：
 * - 把 assistant Markdown 正文中的 ```dsh-ui / ```genui fenced 代码块切出来，归一化成
 *   `{"format":"dsh-genui","version":1,"spec":...,"state":...,"presentation":...}` 独立 artifact；
 * - 未闭合 fence 在流式阶段是 STREAMING，最终态/历史态降级为 INVALID（fail-closed，回落到原始 Markdown）；
 * - 只有 READY 且消息已 final 的块 interactive = true，才允许把点击 action 发送给网关；
 * - contentVersion = SHA-256(rendered artifact JSON) 的小写 hex，用于喂给宿主做「点击的是哪一版卡片」校验。
 *
 * ArkTS 严格模式：不使用 any/unknown，JSON.parse 后统一 as Object，再用 isRecord/recordString
 * 等辅助函数访问；JSON 对象用 Record<string, Object>，数组用 Object[]。
 */

/** 普通 Markdown 段（不包含 GenUI fence 的正文）。 */
export interface MarkdownSegment {
  text: string;
}

/** GenUI 卡片段生命周期状态（对齐 Kotlin GenuiSegmentState）。 */
export enum GenuiSegmentState {
  STREAMING = 'STREAMING',
  READY = 'READY',
  INVALID = 'INVALID'
}

/** 解析后的 GenUI 卡片段。 */
export interface GenuiSegment {
  id: string;
  /** READY 时是归一化后的 artifact JSON；其余状态为空串。 */
  rawJson: string;
  state: GenuiSegmentState;
  /** 原始 fence 文本；超过 MAX_INLINE_FALLBACK_CHARS 时为空串（用 fallbackMarkdown() 按位置回取）。 */
  fallbackMarkdown: string;
  fallbackStart: number;
  fallbackEnd: number;
  /** READY 时是 SHA-256(rendered artifact JSON) 的 64 位小写 hex；其余状态为空串。 */
  contentVersion: string;
  /** READY 且 isFinal 才可交互。 */
  interactive: boolean;
}

/** 会话正文分段：普通 Markdown 或 GenUI 卡片。 */
export type ConversationSegmentLike = MarkdownSegment | GenuiSegment;

/** 解析 fence 行：反引号或波浪线、最多 3 个前导空格。 */
interface Fence {
  character: string;
  length: number;
  info: string;
}

/** 闭合 fence 在 Markdown 中占据的区间 [start, end)。 */
interface FenceBounds {
  start: number;
  end: number;
}

type JsonRecord = Record<string, Object>;

const SHA256_K: number[] = [
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
];

const SHA256_H0: number[] = [
  0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
];

function isRecord(value: Object | null | undefined): boolean {
  return value !== null && value !== undefined && typeof value === 'object' && !Array.isArray(value);
}

function asRecord(value: Object | null | undefined): JsonRecord | null {
  return isRecord(value) ? value as JsonRecord : null;
}

function recordHas(source: JsonRecord, name: string): boolean {
  const keys: string[] = Object.keys(source);
  for (const key of keys) {
    if (key === name) {
      return true;
    }
  }
  return false;
}

/** JsonObject.string(name)：仅字符串原始值返回，缺失/非字符串返回 null。 */
function recordString(source: JsonRecord, name: string): string | null {
  const value: Object | undefined = source[name];
  return typeof value === 'string' ? value as string : null;
}

function isBlank(text: string): boolean {
  return text.trim().length === 0;
}

function removeSuffix(text: string, suffix: string): string {
  if (suffix.length > 0 && text.endsWith(suffix)) {
    return text.substring(0, text.length - suffix.length);
  }
  return text;
}

function containsIgnoreCase(text: string, needle: string): boolean {
  return text.toLowerCase().indexOf(needle) >= 0;
}

function parseJsonObject(rawJson: string): JsonRecord | null {
  try {
    const parsed: Object = JSON.parse(rawJson) as Object;
    return asRecord(parsed);
  } catch (_error) {
    return null;
  }
}

function parseJsonArray(value: Object | null | undefined): Object[] | null {
  if (Array.isArray(value)) {
    return value as Object[];
  }
  return null;
}

function fenceIsOpening(fence: Fence): boolean {
  return fence.length >= 3 && (fence.character !== '\u0060' || fence.info.indexOf('\u0060') < 0);
}

function fenceCloses(fence: Fence, other: Fence): boolean {
  return fence.character === other.character && fence.length >= other.length && isBlank(fence.info);
}

/** Kotlin lineSequence 近似：\r\n / \n / \r 都算换行。 */
function splitLines(text: string): string[] {
  const normalized: string = text.replace(/\r\n/g, '\n').replace(/\r/g, '\n');
  return normalized.split('\n');
}

/** UTF-8 编码（不依赖 @kit.ArkTS，方便 node 测试直接加载）。 */
function utf8Encode(text: string): number[] {
  const bytes: number[] = [];
  let index: number = 0;
  while (index < text.length) {
    let code: number = text.charCodeAt(index);
    index += 1;
    if (code >= 0xd800 && code <= 0xdbff && index < text.length) {
      const low: number = text.charCodeAt(index);
      if (low >= 0xdc00 && low <= 0xdfff) {
        code = 0x10000 + ((code - 0xd800) << 10) + (low - 0xdc00);
        index += 1;
      }
    }
    if (code < 0x80) {
      bytes.push(code);
    } else if (code < 0x800) {
      bytes.push(0xc0 | (code >> 6));
      bytes.push(0x80 | (code & 0x3f));
    } else if (code < 0x10000) {
      bytes.push(0xe0 | (code >> 12));
      bytes.push(0x80 | ((code >> 6) & 0x3f));
      bytes.push(0x80 | (code & 0x3f));
    } else {
      bytes.push(0xf0 | (code >> 18));
      bytes.push(0x80 | ((code >> 12) & 0x3f));
      bytes.push(0x80 | ((code >> 6) & 0x3f));
      bytes.push(0x80 | (code & 0x3f));
    }
  }
  return bytes;
}

function rightRotate(value: number, bits: number): number {
  return ((value >>> bits) | (value << (32 - bits))) >>> 0;
}

function sha256Digest(bytes: number[]): number[] {
  const bitLengthHi: number = Math.floor((bytes.length * 8) / 4294967296);
  const bitLengthLo: number = (bytes.length * 8) % 4294967296;
  const padded: number[] = bytes.slice();
  padded.push(0x80);
  while (padded.length % 64 !== 56) {
    padded.push(0);
  }
  padded.push((bitLengthHi >>> 24) & 0xff);
  padded.push((bitLengthHi >>> 16) & 0xff);
  padded.push((bitLengthHi >>> 8) & 0xff);
  padded.push(bitLengthHi & 0xff);
  padded.push((bitLengthLo >>> 24) & 0xff);
  padded.push((bitLengthLo >>> 16) & 0xff);
  padded.push((bitLengthLo >>> 8) & 0xff);
  padded.push(bitLengthLo & 0xff);

  let h0: number = SHA256_H0[0];
  let h1: number = SHA256_H0[1];
  let h2: number = SHA256_H0[2];
  let h3: number = SHA256_H0[3];
  let h4: number = SHA256_H0[4];
  let h5: number = SHA256_H0[5];
  let h6: number = SHA256_H0[6];
  let h7: number = SHA256_H0[7];

  let blockStart: number = 0;
  while (blockStart < padded.length) {
    const w: number[] = [];
    let i: number = 0;
    while (i < 16) {
      const offset: number = blockStart + i * 4;
      w[i] = ((padded[offset] << 24) | (padded[offset + 1] << 16) | (padded[offset + 2] << 8) | padded[offset + 3]) >>> 0;
      i += 1;
    }
    while (i < 64) {
      const s0: number = (rightRotate(w[i - 15], 7) ^ rightRotate(w[i - 15], 18) ^ (w[i - 15] >>> 3)) >>> 0;
      const s1: number = (rightRotate(w[i - 2], 17) ^ rightRotate(w[i - 2], 19) ^ (w[i - 2] >>> 10)) >>> 0;
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) >>> 0;
      i += 1;
    }
    let a: number = h0;
    let b: number = h1;
    let c: number = h2;
    let d: number = h3;
    let e: number = h4;
    let f: number = h5;
    let g: number = h6;
    let h: number = h7;
    i = 0;
    while (i < 64) {
      const sum1: number = (rightRotate(e, 6) ^ rightRotate(e, 11) ^ rightRotate(e, 25)) >>> 0;
      const choice: number = ((e & f) ^ ((~e) & g)) >>> 0;
      const temp1: number = (h + sum1 + choice + SHA256_K[i] + w[i]) >>> 0;
      const sum0: number = (rightRotate(a, 2) ^ rightRotate(a, 13) ^ rightRotate(a, 22)) >>> 0;
      const majority: number = ((a & b) ^ (a & c) ^ (b & c)) >>> 0;
      const temp2: number = (sum0 + majority) >>> 0;
      h = g;
      g = f;
      f = e;
      e = (d + temp1) >>> 0;
      d = c;
      c = b;
      b = a;
      a = (temp1 + temp2) >>> 0;
      i += 1;
    }
    h0 = (h0 + a) >>> 0;
    h1 = (h1 + b) >>> 0;
    h2 = (h2 + c) >>> 0;
    h3 = (h3 + d) >>> 0;
    h4 = (h4 + e) >>> 0;
    h5 = (h5 + f) >>> 0;
    h6 = (h6 + g) >>> 0;
    h7 = (h7 + h) >>> 0;
    blockStart += 64;
  }

  const state: number[] = [h0, h1, h2, h3, h4, h5, h6, h7];
  const digest: string[] = [];
  for (const word of state) {
    const hex: string = word.toString(16);
    let full: string = hex;
    while (full.length < 8) {
      full = '0' + full;
    }
    digest.push(full);
  }
  let out: string = '';
  for (const part of digest) {
    out += part;
  }
  const bytesOut: number[] = [];
  for (let k: number = 0; k < out.length; k += 2) {
    bytesOut.push(parseInt(out.substring(k, k + 2), 16));
  }
  return bytesOut;
}

function sha256Hex(text: string): string {
  const digest: number[] = sha256Digest(utf8Encode(text));
  let hex: string = '';
  for (const byte of digest) {
    const part: string = byte.toString(16);
    hex += part.length === 1 ? '0' + part : part;
  }
  return hex;
}

/** 判断分段是否为 GenuiSegment（ArkTS 接口无运行时类型，按特征字段识别）。 */
function isGenuiSegment(segment: ConversationSegmentLike): boolean {
  const record: JsonRecord | null = asRecord(segment as Object);
  if (record === null) {
    return false;
  }
  const rawJson: Object | undefined = record['rawJson'];
  const state: Object | undefined = record['state'];
  return typeof rawJson === 'string' && typeof state === 'string';
}

function appendMarkdown(segments: ConversationSegmentLike[], text: string): void {
  if (text.length > 0) {
    segments.push({ text: text });
  }
}

export class GenuiBlockParser {
  static readonly MAX_MARKDOWN_CHARS: number = 2000000;
  static readonly MAX_JSON_CHARS: number = 512000;
  static readonly MAX_INLINE_FALLBACK_CHARS: number = 32768;
  static readonly MAX_BLOCKS: number = 16;
  static readonly MAX_JSON_DEPTH: number = 64;
  static readonly MAX_JSON_CONTAINERS: number = 20000;
  static readonly MAX_JSON_ELEMENTS: number = 20000;

  private static readonly fencePattern: RegExp = /^ {0,3}(\u0060{3,}|~{3,})(.*)$/;
  private static readonly trailingTagPunctuation: string = '>:;,.';

  // 未打包 engine（mermaid、scene3d）不进入白名单，确定性 fail-closed 回落到原始 fence。
  private static readonly supportedTypes: Set<string> = new Set<string>([
    'text', 'row', 'col', 'grid', 'card', 'button', 'input', 'select', 'date-picker',
    'segmented-control', 'checkbox', 'link', 'carousel', 'image-group', 'entity-card',
    'popover', 'compare', 'choices', 'image', 'audio', 'video', 'badge', 'hero', 'stat',
    'progress', 'divider', 'list', 'table', 'chart', 'tabs', 'avatar', 'spacer', 'icon',
    'blocks', 'arrow', 'plot', 'callout', 'steps', 'keyvalue', 'diff', 'json', 'code',
    'radio', 'submit', 'switch', 'slider', 'textarea', 'accordion', 'copy',
    'svg', 'timeline', 'file-tree', 'breadcrumb', 'quiz', 'diagram', 'editor',
    'echart', 'map'
  ]);
  private static readonly nodeContainerTypes: Set<string> = new Set<string>(['row', 'col', 'grid', 'card', 'carousel']);
  // 对齐官方 @changfenhuang/dsh-genui COMPONENT_SCHEMAS 中自带 title 字段的组件。
  private static readonly componentTypesWithOwnTitle: Set<string> = new Set<string>([
    'callout', 'card', 'carousel', 'image-group', 'choices', 'compare',
    'diagram', 'echart', 'blocks', 'map', 'svg', 'plot', 'hero'
  ]);
  private static readonly envelopeKeys: Set<string> = new Set<string>(['format', 'version', 'spec']);
  private static readonly strippedSpecKeys: Set<string> = new Set<string>(['panel', 'append', 'state', 'presentation']);

  /**
   * 解析一条消息的全部 Markdown 分段。
   * 不包含 GenUI fence（或正文超长）时返回 null，调用方保留纯 Markdown 渲染路径。
   */
  static parseMessageSegments(messageId: string, markdown: string, isFinal: boolean = false): ConversationSegmentLike[] | null {
    if (markdown.length > GenuiBlockParser.MAX_MARKDOWN_CHARS ||
      (!containsIgnoreCase(markdown, 'dsh-ui') && !containsIgnoreCase(markdown, 'genui'))
    ) {
      return null;
    }
    return GenuiBlockParser.parseFrom(messageId, markdown, 0, 0, isFinal);
  }

  /**
   * 增量追加解析（对齐 Kotlin parseAppend）：只重解析尾部会变化的区间，
   * 已闭合的卡片不重新校验、不重新序列化。
   */
  static parseAppendSegments(
    messageId: string,
    previousText: string,
    delta: string,
    previousSegments: ConversationSegmentLike[] | null
  ): ConversationSegmentLike[] | null {
    if (delta.length === 0) {
      return previousSegments;
    }
    if (previousText.length + delta.length > GenuiBlockParser.MAX_MARKDOWN_CHARS) {
      return null;
    }
    const fullText: string = previousText + delta;
    let previous: ConversationSegmentLike[];
    if (previousSegments === null) {
      return GenuiBlockParser.mayOpenGenuiFence(previousText, delta)
        ? GenuiBlockParser.parseMessageSegments(messageId, fullText, false)
        : null;
    }
    previous = previousSegments;

    let lastGenuiIndex: number = -1;
    for (let index: number = previous.length - 1; index >= 0; index -= 1) {
      if (isGenuiSegment(previous[index])) {
        lastGenuiIndex = index;
        break;
      }
    }
    if (lastGenuiIndex < 0) {
      return GenuiBlockParser.mayOpenGenuiFence(previousText, delta)
        ? GenuiBlockParser.parseMessageSegments(messageId, fullText, false)
        : null;
    }

    const lastGenui: GenuiSegment = previous[lastGenuiIndex] as GenuiSegment;
    let priorBlockCount: number = 0;
    for (const segment of previous) {
      if (isGenuiSegment(segment)) {
        priorBlockCount += 1;
      }
    }

    const last: ConversationSegmentLike = previous[previous.length - 1];
    if (!isGenuiSegment(last)) {
      const lastMarkdown: MarkdownSegment = last as MarkdownSegment;
      if (GenuiBlockParser.mayOpenGenuiFence(previousText, delta)) {
        // 游标式尾部重解析：不重扫、不重校验已经闭合的历史块。
        const tail: ConversationSegmentLike[] | null =
          GenuiBlockParser.parseFrom(messageId, fullText, lastGenui.fallbackEnd, priorBlockCount, false);
        if (tail === null) {
          return null;
        }
        return previous.slice(0, lastGenuiIndex + 1).concat(tail);
      }
      const result: ConversationSegmentLike[] = previous.slice(0, previous.length - 1);
      result.push({ text: lastMarkdown.text + delta });
      return result;
    }

    const lastBlock: GenuiSegment = last as GenuiSegment;
    if (lastBlock.state === GenuiSegmentState.STREAMING) {
      const openingNewline: number = previousText.indexOf('\n', lastBlock.fallbackStart);
      if (openingNewline < 0 && !delta.startsWith('\n') && !delta.startsWith('\r\n')) {
        const tail: ConversationSegmentLike[] | null =
          GenuiBlockParser.parseFrom(messageId, fullText, lastBlock.fallbackStart, priorBlockCount - 1, false);
        if (tail === null) {
          return null;
        }
        return previous.slice(0, lastGenuiIndex).concat(tail);
      }
      if (GenuiBlockParser.mayCloseStreamingFence(previousText, delta, lastBlock)) {
        const tail: ConversationSegmentLike[] | null =
          GenuiBlockParser.parseFrom(messageId, fullText, lastBlock.fallbackStart, priorBlockCount - 1, false);
        if (tail === null) {
          return null;
        }
        return previous.slice(0, lastGenuiIndex).concat(tail);
      }
      return previous;
    }

    if (lastBlock.fallbackEnd !== previousText.length) {
      if (GenuiBlockParser.mayOpenGenuiFence(previousText, delta)) {
        const tail: ConversationSegmentLike[] | null =
          GenuiBlockParser.parseFrom(messageId, fullText, lastBlock.fallbackEnd, priorBlockCount, false);
        if (tail === null) {
          return null;
        }
        return previous.slice(0, lastGenuiIndex + 1).concat(tail);
      }
      return GenuiBlockParser.appendMarkdownSegment(previous, delta);
    }

    if (delta.startsWith('\r\n')) {
      const afterNewline: string = delta.substring(2);
      if (GenuiBlockParser.mayOpenGenuiFence('', afterNewline)) {
        const tail: ConversationSegmentLike[] | null =
          GenuiBlockParser.parseFrom(messageId, fullText, lastBlock.fallbackEnd + 2, priorBlockCount, false);
        if (tail === null) {
          return null;
        }
        return previous.slice(0, lastGenuiIndex + 1).concat(tail);
      }
      return GenuiBlockParser.appendMarkdownSegment(previous, afterNewline);
    }

    if (delta.startsWith('\n')) {
      const afterNewline: string = delta.substring(1);
      if (GenuiBlockParser.mayOpenGenuiFence('', afterNewline)) {
        const tail: ConversationSegmentLike[] | null =
          GenuiBlockParser.parseFrom(messageId, fullText, lastBlock.fallbackEnd + 1, priorBlockCount, false);
        if (tail === null) {
          return null;
        }
        return previous.slice(0, lastGenuiIndex + 1).concat(tail);
      }
      return GenuiBlockParser.appendMarkdownSegment(previous, afterNewline);
    }

    // 直接拼在 EOF 闭合 fence 行上的文本可能让 fence 失效，必须从块起点重解析。
    const tail: ConversationSegmentLike[] | null =
      GenuiBlockParser.parseFrom(messageId, fullText, lastBlock.fallbackStart, priorBlockCount - 1, false);
    if (tail === null) {
      return null;
    }
    return previous.slice(0, lastGenuiIndex).concat(tail);
  }

  /** 校验一个已归一化的 artifact JSON（format/version/presentation/spec/state 全部合法）。 */
  static isValidArtifact(rawJson: string): boolean {
    if (isBlank(rawJson) || rawJson.length > GenuiBlockParser.MAX_JSON_CHARS ||
      !GenuiBlockParser.hasSafeJsonStructure(rawJson)
    ) {
      return false;
    }
    const root: JsonRecord | null = parseJsonObject(rawJson);
    if (root === null) {
      return false;
    }
    return GenuiBlockParser.validArtifact(root);
  }

  /** SHA-256(rendered artifact JSON) 的 64 位小写 hex。 */
  static contentVersion(rawJson: string): string {
    return sha256Hex(rawJson);
  }

  /** 对齐 Kotlin isValidPayload：能渲染出合法 artifact 即视为合法 payload。 */
  static isValidPayload(rawJson: string): boolean {
    return GenuiBlockParser.renderArtifact(rawJson) !== null;
  }

  /** 取块的原始 fence 文本：优先用已缓存的 fallbackMarkdown，超长时按位置回取。 */
  static fallbackMarkdown(segment: GenuiSegment, source: string): string {
    if (segment.fallbackMarkdown.length > 0) {
      return segment.fallbackMarkdown;
    }
    let start: number = segment.fallbackStart;
    if (start < 0) {
      start = 0;
    }
    if (start > source.length) {
      start = source.length;
    }
    let end: number = segment.fallbackEnd;
    if (end < start) {
      end = start;
    }
    if (end > source.length) {
      end = source.length;
    }
    return source.substring(start, end);
  }

  /**
   * 把任意 GenUI spec 归一化成独立 artifact JSON 字符串。
   * 对齐 Kotlin renderArtifact（含 envelope / 单组件根 / 顶层 state·presentation 剥离）。
   */
  static renderArtifact(rawJson: string): string | null {
    if (isBlank(rawJson) || rawJson.length > GenuiBlockParser.MAX_JSON_CHARS ||
      !GenuiBlockParser.hasSafeJsonStructure(rawJson)
    ) {
      return null;
    }
    const root: JsonRecord | null = parseJsonObject(rawJson);
    if (root === null) {
      return null;
    }

    if (GenuiBlockParser.containsAnyKey(root, GenuiBlockParser.envelopeKeys)) {
      const specValue: Object | undefined = root['spec'];
      const spec: JsonRecord | null = asRecord(specValue);
      if (spec === null) {
        return null;
      }
      if (!GenuiBlockParser.isComponentRoot(spec)) {
        return GenuiBlockParser.validArtifact(root) ? rawJson : null;
      }
      const normalizedSpec: JsonRecord | null = GenuiBlockParser.wrapSingleComponentRoot(spec);
      if (normalizedSpec === null) {
        return null;
      }
      const normalizedArtifact: JsonRecord = GenuiBlockParser.replaceRecordValue(root, 'spec', normalizedSpec);
      const rendered: string = JSON.stringify(normalizedArtifact);
      if (rendered.length <= GenuiBlockParser.MAX_JSON_CHARS &&
        GenuiBlockParser.hasSafeJsonStructure(rendered) &&
        GenuiBlockParser.validArtifact(normalizedArtifact)
      ) {
        return rendered;
      }
      return null;
    }

    let state: JsonRecord = {};
    if (recordHas(root, 'state')) {
      const rawState: Object | undefined = root['state'];
      if (!GenuiBlockParser.validState(rawState)) {
        return null;
      }
      state = rawState as JsonRecord;
    }

    let sourcePresentation: JsonRecord | null = null;
    if (recordHas(root, 'presentation')) {
      const presentationValue: Object | undefined = root['presentation'];
      const presentationRecord: JsonRecord | null = asRecord(presentationValue);
      if (presentationRecord === null) {
        return null;
      }
      sourcePresentation = presentationRecord;
    }

    if (sourcePresentation !== null) {
      if (recordHas(sourcePresentation, 'locale') &&
        !GenuiBlockParser.isOneOf(recordString(sourcePresentation, 'locale'), ['en', 'zh'])
      ) {
        return null;
      }
      if (recordHas(sourcePresentation, 'theme') &&
        !GenuiBlockParser.isOneOf(recordString(sourcePresentation, 'theme'), ['light', 'dark'])
      ) {
        return null;
      }
    }

    let locale: string = 'en';
    if (sourcePresentation !== null) {
      const localeValue: string | null = recordString(sourcePresentation, 'locale');
      if (localeValue !== null) {
        locale = localeValue;
      }
    }
    let theme: string = 'light';
    if (sourcePresentation !== null) {
      const themeValue: string | null = recordString(sourcePresentation, 'theme');
      if (themeValue !== null) {
        theme = themeValue;
      }
    }

    const cleanRoot: JsonRecord = GenuiBlockParser.filterRecord(root, GenuiBlockParser.strippedSpecKeys, false);
    let cleanSpec: JsonRecord | null;
    if (GenuiBlockParser.isComponentRoot(cleanRoot)) {
      cleanSpec = GenuiBlockParser.wrapSingleComponentRoot(cleanRoot);
    } else {
      cleanSpec = cleanRoot;
    }
    if (cleanSpec === null) {
      return null;
    }
    if (!GenuiBlockParser.validNodeArray(cleanSpec['items'])) {
      return null;
    }

    const presentation: JsonRecord = {};
    presentation['locale'] = locale;
    presentation['theme'] = theme;
    const artifact: JsonRecord = {};
    artifact['format'] = 'dsh-genui';
    artifact['version'] = 1;
    artifact['spec'] = cleanSpec;
    artifact['state'] = state;
    artifact['presentation'] = presentation;
    const rendered: string = JSON.stringify(artifact);
    if (rendered.length <= GenuiBlockParser.MAX_JSON_CHARS &&
      GenuiBlockParser.hasSafeJsonStructure(rendered) &&
      GenuiBlockParser.validArtifact(artifact)
    ) {
      return rendered;
    }
    return null;
  }

  // ------------------------------------------------------------------
  // 内部实现（与 Kotlin private 函数一一对应）
  // ------------------------------------------------------------------

  private static parseFrom(
    messageId: string,
    markdown: string,
    startOffset: number,
    startBlockIndex: number,
    isFinal: boolean
  ): ConversationSegmentLike[] | null {
    const segments: ConversationSegmentLike[] = [];
    let markdownStart: number = startOffset;
    let cursor: number = startOffset;
    let ordinaryFence: Fence | null = null;
    let blockIndex: number = startBlockIndex;

    while (cursor < markdown.length) {
      const lineStart: number = cursor;
      const newline: number = markdown.indexOf('\n', lineStart);
      const lineEnd: number = newline < 0 ? markdown.length : newline;
      const nextLine: number = newline < 0 ? markdown.length : newline + 1;
      const line: string = removeSuffix(markdown.substring(lineStart, lineEnd), '\r');
      const fence: Fence = GenuiBlockParser.parseFence(line);

      if (ordinaryFence !== null) {
        if (fenceCloses(fence, ordinaryFence)) {
          ordinaryFence = null;
        }
      } else if (fenceIsOpening(fence)) {
        if (GenuiBlockParser.isGenuiFenceInfo(fence.info)) {
          if (blockIndex >= GenuiBlockParser.MAX_BLOCKS) {
            return null;
          }
          appendMarkdown(segments, markdown.substring(markdownStart, lineStart));
          const closing: FenceBounds | null = GenuiBlockParser.findClosingFence(markdown, nextLine, fence);
          const blockEnd: number = closing !== null ? closing.end : markdown.length;
          const contentEnd: number = closing !== null ? closing.start : markdown.length;
          const sourceJson: string = markdown.substring(nextLine, contentEnd).trim();
          const rendered: string | null = closing !== null ? GenuiBlockParser.renderArtifact(sourceJson) : null;
          let segmentState: GenuiSegmentState;
          if (closing === null && !isFinal) {
            segmentState = GenuiSegmentState.STREAMING;
          } else if (rendered !== null) {
            segmentState = GenuiSegmentState.READY;
          } else {
            segmentState = GenuiSegmentState.INVALID;
          }
          const fallback: string = markdown.substring(lineStart, blockEnd);
          const segment: GenuiSegment = {
            id: messageId + '-genui-' + blockIndex,
            rawJson: segmentState === GenuiSegmentState.READY ? rendered as string : '',
            state: segmentState,
            fallbackMarkdown: fallback.length <= GenuiBlockParser.MAX_INLINE_FALLBACK_CHARS ? fallback : '',
            fallbackStart: lineStart,
            fallbackEnd: blockEnd,
            contentVersion: segmentState === GenuiSegmentState.READY ? GenuiBlockParser.contentVersion(rendered as string) : '',
            interactive: segmentState === GenuiSegmentState.READY && isFinal
          };
          segments.push(segment);
          blockIndex += 1;
          cursor = blockEnd;
          markdownStart = blockEnd;
          continue;
        }
        ordinaryFence = fence;
      }
      cursor = nextLine;
    }

    if (blockIndex === startBlockIndex && startBlockIndex === 0) {
      return null;
    }
    appendMarkdown(segments, markdown.substring(markdownStart));
    return segments;
  }

  private static findClosingFence(markdown: string, start: number, opening: Fence): FenceBounds | null {
    let cursor: number = start;
    while (cursor < markdown.length) {
      const lineStart: number = cursor;
      const newline: number = markdown.indexOf('\n', cursor);
      const lineEnd: number = newline < 0 ? markdown.length : newline;
      const nextLine: number = newline < 0 ? markdown.length : newline + 1;
      const line: string = removeSuffix(markdown.substring(lineStart, lineEnd), '\r');
      if (fenceCloses(GenuiBlockParser.parseFence(line), opening)) {
        return { start: lineStart, end: nextLine };
      }
      cursor = nextLine;
    }
    return null;
  }

  private static parseFence(line: string): Fence {
    const match: RegExpExecArray | null = GenuiBlockParser.fencePattern.exec(line);
    if (match === null) {
      return { character: ' ', length: 0, info: '' };
    }
    const run: string = match[1];
    const info: string = match[2];
    return { character: run.charAt(0), length: run.length, info: info };
  }

  private static isGenuiFenceInfo(info: string): boolean {
    const tokens: string[] = [];
    for (const part of info.trim().split(/\s+/)) {
      if (part.length > 0) {
        tokens.push(part);
      }
    }
    if (tokens.length === 0) {
      return false;
    }
    const first: string = GenuiBlockParser.normalizeFenceTag(tokens[0]);
    if (first === 'dsh-ui' || first === 'genui') {
      return true;
    }
    if (first === 'json' && tokens.length >= 2) {
      const second: string = GenuiBlockParser.normalizeFenceTag(tokens[1]);
      return second === 'dsh-ui' || second === 'genui';
    }
    return false;
  }

  private static normalizeFenceTag(token: string): string {
    let normalized: string = token.toLowerCase();
    while (normalized.length > 0 &&
      GenuiBlockParser.trailingTagPunctuation.indexOf(normalized.charAt(normalized.length - 1)) >= 0
    ) {
      normalized = normalized.substring(0, normalized.length - 1);
    }
    return normalized;
  }

  private static mayOpenGenuiFence(previousText: string, delta: string): boolean {
    const lastNewline: number = previousText.lastIndexOf('\n');
    const lastLineStart: number = lastNewline < 0 ? 0 : lastNewline + 1;
    let linePrefix: string;
    if (previousText.length - lastLineStart <= 64) {
      linePrefix = previousText.substring(lastLineStart);
    } else {
      linePrefix = previousText.substring(previousText.length - 64);
    }
    const boundary: string = linePrefix + delta;
    for (const rawLine of splitLines(boundary)) {
      const text: string = removeSuffix(rawLine, '\r');
      const fence: Fence = GenuiBlockParser.parseFence(text);
      if (fenceIsOpening(fence) && GenuiBlockParser.isGenuiFenceInfo(fence.info)) {
        return true;
      }
    }
    return false;
  }

  private static mayCloseStreamingFence(previousText: string, delta: string, segment: GenuiSegment): boolean {
    const firstNewline: number = previousText.indexOf('\n', segment.fallbackStart);
    const firstLineEnd: number = firstNewline < 0 ? previousText.length : firstNewline;
    const opening: Fence = GenuiBlockParser.parseFence(
      removeSuffix(previousText.substring(segment.fallbackStart, firstLineEnd), '\r')
    );
    if (!fenceIsOpening(opening)) {
      return false;
    }
    const lastNewline: number = previousText.lastIndexOf('\n');
    const lastLineStart: number = lastNewline < segment.fallbackStart ? segment.fallbackStart : lastNewline + 1;
    const boundary: string = previousText.substring(lastLineStart) + delta;
    for (const rawLine of splitLines(boundary)) {
      if (fenceCloses(GenuiBlockParser.parseFence(removeSuffix(rawLine, '\r')), opening)) {
        return true;
      }
    }
    return false;
  }

  private static appendMarkdownSegment(previous: ConversationSegmentLike[], text: string): ConversationSegmentLike[] {
    if (text.length === 0) {
      return previous;
    }
    return previous.concat([{ text: text }]);
  }

  /** 对齐官方 @changfenhuang/dsh-genui isComponentRoot。 */
  private static isComponentRoot(root: JsonRecord): boolean {
    const type: string | null = recordString(root, 'type');
    if (type === null || type.length === 0) {
      return false;
    }
    const items: Object | undefined = root['items'];
    if (!Array.isArray(items)) {
      return true;
    }
    if (type === 'genui') {
      return false;
    }
    if (type === 'stack') {
      const children: Object | undefined = root['children'];
      if (Array.isArray(children)) {
        return false;
      }
    }
    return true;
  }

  /** 对齐官方 @changfenhuang/dsh-genui wrapSingleComponentRoot。 */
  private static wrapSingleComponentRoot(root: JsonRecord): JsonRecord | null {
    const type: string | null = recordString(root, 'type');
    if (type === null || type.length === 0) {
      return null;
    }
    let hoistedTitle: string | null = null;
    const title: string | null = recordString(root, 'title');
    if (title !== null &&
      GenuiBlockParser.supportedTypes.has(type) &&
      !GenuiBlockParser.componentTypesWithOwnTitle.has(type)
    ) {
      hoistedTitle = title;
    }
    const node: JsonRecord = GenuiBlockParser.filterRecord(
      root,
      GenuiBlockParser.strippedSpecKeys,
      hoistedTitle !== null
    );
    const items: Object[] = [node];
    const spec: JsonRecord = {};
    if (hoistedTitle !== null) {
      spec['title'] = hoistedTitle;
    }
    spec['items'] = items;
    return spec;
  }

  private static validArtifact(root: JsonRecord): boolean {
    if (recordString(root, 'format') !== 'dsh-genui') {
      return false;
    }
    const version: Object | undefined = root['version'];
    if (typeof version !== 'number' || version !== 1) {
      return false;
    }
    const presentationValue: Object | undefined = root['presentation'];
    const presentation: JsonRecord | null = asRecord(presentationValue);
    if (presentation === null) {
      return false;
    }
    if (!GenuiBlockParser.isOneOf(recordString(presentation, 'locale'), ['en', 'zh'])) {
      return false;
    }
    if (!GenuiBlockParser.isOneOf(recordString(presentation, 'theme'), ['light', 'dark'])) {
      return false;
    }
    if (recordHas(root, 'state')) {
      const state: Object | undefined = root['state'];
      if (!GenuiBlockParser.validState(state)) {
        return false;
      }
    }
    const specValue: Object | undefined = root['spec'];
    const spec: JsonRecord | null = asRecord(specValue);
    if (spec === null) {
      return false;
    }
    return GenuiBlockParser.validNodeArray(spec['items']);
  }

  private static validState(value: Object | null | undefined): boolean {
    const state: JsonRecord | null = asRecord(value);
    if (state === null) {
      return false;
    }
    if (recordHas(state, 'answers') && !GenuiBlockParser.validStringMap(state['answers'])) {
      return false;
    }
    if (recordHas(state, 'fields') && !GenuiBlockParser.validStringMap(state['fields'])) {
      return false;
    }
    if (recordHas(state, 'multiAnswers') && !GenuiBlockParser.validMultiAnswers(state['multiAnswers'])) {
      return false;
    }
    if (recordHas(state, 'locked')) {
      const locked: Object | undefined = state['locked'];
      if (typeof locked !== 'boolean') {
        return false;
      }
    }
    return true;
  }

  private static validStringMap(value: Object | null | undefined): boolean {
    const source: JsonRecord | null = asRecord(value);
    if (source === null) {
      return false;
    }
    for (const key of Object.keys(source)) {
      const entry: Object | undefined = source[key];
      if (typeof entry !== 'string') {
        return false;
      }
    }
    return true;
  }

  private static validMultiAnswers(value: Object | null | undefined): boolean {
    const source: JsonRecord | null = asRecord(value);
    if (source === null) {
      return false;
    }
    for (const key of Object.keys(source)) {
      const entry: Object | undefined = source[key];
      const list: Object[] | null = parseJsonArray(entry);
      if (list === null) {
        return false;
      }
      for (const item of list) {
        if (typeof item !== 'string') {
          return false;
        }
      }
    }
    return true;
  }

  private static validNodeArray(value: Object | null | undefined): boolean {
    const initial: Object[] | null = parseJsonArray(value);
    if (initial === null || initial.length === 0) {
      return false;
    }
    const pending: Object[] = [];
    for (const item of initial) {
      pending.push(item);
    }
    let visited: number = 0;
    let index: number = 0;
    while (index < pending.length) {
      const nodeValue: Object = pending[index];
      index += 1;
      const node: JsonRecord | null = asRecord(nodeValue);
      if (node === null) {
        return false;
      }
      const type: string | null = recordString(node, 'type');
      if (type === null || !GenuiBlockParser.supportedTypes.has(type)) {
        return false;
      }
      visited += 1;
      if (visited > GenuiBlockParser.MAX_JSON_CONTAINERS) {
        return false;
      }
      if (GenuiBlockParser.nodeContainerTypes.has(type)) {
        const items: Object[] | null = parseJsonArray(node['items']);
        if (items === null) {
          return false;
        }
        for (const item of items) {
          pending.push(item);
        }
      }
      if (type === 'tabs') {
        const holders: Object[] | null = parseJsonArray(node['tabs']);
        if (holders === null) {
          return false;
        }
        for (const holderValue of holders) {
          const holder: JsonRecord | null = asRecord(holderValue);
          if (holder === null) {
            return false;
          }
          if (recordHas(holder, 'items')) {
            const items: Object[] | null = parseJsonArray(holder['items']);
            if (items === null) {
              return false;
            }
            for (const item of items) {
              pending.push(item);
            }
          }
        }
      }
      if (type === 'accordion') {
        const holders: Object[] | null = parseJsonArray(node['items']);
        if (holders === null) {
          return false;
        }
        for (const holderValue of holders) {
          const holder: JsonRecord | null = asRecord(holderValue);
          if (holder === null) {
            return false;
          }
          const items: Object[] | null = parseJsonArray(holder['items']);
          if (items === null) {
            return false;
          }
          for (const item of items) {
            pending.push(item);
          }
        }
      }
      if (type === 'list') {
        const items: Object[] | null = parseJsonArray(node['items']);
        if (items === null) {
          return false;
        }
        for (const item of items) {
          const entry: JsonRecord | null = asRecord(item);
          if (entry !== null && recordHas(entry, 'type')) {
            pending.push(entry);
          }
        }
      }
      if (type === 'table') {
        if (recordHas(node, 'columns') && parseJsonArray(node['columns']) === null) {
          return false;
        }
        if (recordHas(node, 'rows') && parseJsonArray(node['rows']) === null) {
          return false;
        }
        if (recordHas(node, 'details')) {
          const details: Object[] | null = parseJsonArray(node['details']);
          if (details === null) {
            return false;
          }
          for (const rowValue of details) {
            if (rowValue === null) {
              continue;
            }
            const row: Object[] | null = parseJsonArray(rowValue);
            if (row === null) {
              return false;
            }
            for (const item of row) {
              pending.push(item);
            }
          }
        }
      }
    }
    return true;
  }

  private static hasSafeJsonStructure(rawJson: string): boolean {
    let depth: number = 0;
    let containers: number = 0;
    let elements: number = 0;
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
        containers += 1;
        elements += 1;
        if (depth > GenuiBlockParser.MAX_JSON_DEPTH ||
          containers > GenuiBlockParser.MAX_JSON_CONTAINERS ||
          elements > GenuiBlockParser.MAX_JSON_ELEMENTS
        ) {
          return false;
        }
      } else if (char === ',' || char === ':') {
        elements += 1;
        if (elements > GenuiBlockParser.MAX_JSON_ELEMENTS) {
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

  private static containsAnyKey(source: JsonRecord, names: Set<string>): boolean {
    for (const key of Object.keys(source)) {
      if (names.has(key)) {
        return true;
      }
    }
    return false;
  }

  private static isOneOf(value: string | null, allowed: string[]): boolean {
    if (value === null) {
      return false;
    }
    for (const candidate of allowed) {
      if (value === candidate) {
        return true;
      }
    }
    return false;
  }

  private static filterRecord(source: JsonRecord, excluded: Set<string>, dropTitle: boolean): JsonRecord {
    const out: JsonRecord = {};
    for (const key of Object.keys(source)) {
      if (excluded.has(key)) {
        continue;
      }
      if (dropTitle && key === 'title') {
        continue;
      }
      out[key] = source[key];
    }
    return out;
  }

  private static replaceRecordValue(source: JsonRecord, name: string, value: Object): JsonRecord {
    const out: JsonRecord = {};
    for (const key of Object.keys(source)) {
      out[key] = key === name ? value : source[key];
    }
    return out;
  }
}

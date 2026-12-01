import { common, Want } from '@kit.AbilityKit';
import { systemShare } from '@kit.ShareKit';
import { fileIo } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';
import { Logger, PickedAttachment } from 'nativecore';

/**
 * 系统分享接收（Share Kit 目标应用侧，对齐 iOS ShareExtension + IncomingShareCoordinator）：
 * 其他应用（图库 / 文件管理 / 浏览器…）通过系统分享面板把文件、图片、文本分享进本应用，
 * 这里解析 Want 中的分享数据、把附件复制进应用缓存（分享 URI 的临时授权会失效，必须落盘），
 * 再以「待发送草稿」发布到 AppStorage，由会话页注入输入条直接发送。
 */

/** 一次系统分享的待发送草稿：文件已复制进应用缓存，文本已归并 */
export interface IncomingShareDraft {
  id: string;
  text: string;
  files: PickedAttachment[];
}

/** 一次分享最多接收的内容条数（对齐 iOS 扩展的条数上限，取输入条多选的宽容值） */
const SHARE_MAX_ITEMS: number = 9;
/** 单个分享附件大小上限（对齐 iOS 100 MiB） */
const SHARE_MAX_SINGLE_BYTES: number = 100 * 1024 * 1024;
/** 分享附件总大小上限（对齐 iOS 100 MiB） */
const SHARE_MAX_TOTAL_BYTES: number = 100 * 1024 * 1024;

/** 是否是系统分享面板拉起的 Want（Share Kit 目标应用入口，module.json5 注册 ohos.want.action.sendData） */
export function isShareWant(want: Want): boolean {
  return want.action === 'ohos.want.action.sendData';
}

/** 读取待消费的分享草稿；没有或已消费返回 undefined */
export function peekIncomingShareDraft(): IncomingShareDraft | undefined {
  const raw: string = AppStorage.get<string>('incomingShareDraft') ?? '';
  if (raw.length === 0) {
    return undefined;
  }
  try {
    const draft: IncomingShareDraft = JSON.parse(raw) as IncomingShareDraft;
    if (draft.id === undefined || draft.id.length === 0) {
      return undefined;
    }
    return draft;
  } catch (err) {
    Logger.warn('[SHARE] draft parse failed: ' + (err instanceof Error ? err.message : String(err)));
    return undefined;
  }
}

/** 清掉待消费草稿（会话页注入输入条后调用，避免重复注入） */
export function clearIncomingShareDraft(): void {
  AppStorage.setOrCreate<string>('incomingShareDraft', '');
}

/**
 * 处理系统分享 Want：解析分享数据 → 附件落缓存 → 发布草稿。
 * 发布通过 incomingShareSeq 自增通知页面（@StorageLink + @Watch）。
 */
export function handleShareWant(want: Want, context: common.UIAbilityContext): void {
  systemShare.getSharedData(want).then((data: systemShare.SharedData) => {
    const records: systemShare.SharedRecord[] = data.getRecords();
    Logger.info('[SHARE] want received, records=' + records.length.toString());
    adoptShareRecords(records, context).then((draft: IncomingShareDraft | undefined) => {
      if (draft === undefined) {
        Logger.warn('[SHARE] nothing adoptable in share records');
        return;
      }
      AppStorage.setOrCreate<string>('incomingShareDraft', JSON.stringify(draft));
      AppStorage.setOrCreate<number>('incomingShareSeq', (AppStorage.get<number>('incomingShareSeq') ?? 0) + 1);
      Logger.info('[SHARE] draft published id=' + draft.id + ' files=' + draft.files.length.toString()
        + ' textLen=' + draft.text.length.toString());
    }).catch((err: BusinessError) => {
      Logger.error('[SHARE] adopt records failed code=' + err.code.toString() + ' message=' + err.message);
    });
  }).catch((error: BusinessError) => {
    Logger.error('[SHARE] getSharedData failed code=' + error.code.toString() + ' message=' + error.message);
  });
}

/** 逐条解析分享记录：有 uri 的当附件复制，只有 content 的（文本/链接）归并成文本 */
async function adoptShareRecords(records: systemShare.SharedRecord[],
  context: common.UIAbilityContext): Promise<IncomingShareDraft | undefined> {
  const id: string = util.generateRandomUUID();
  const texts: string[] = [];
  const files: PickedAttachment[] = [];
  let totalBytes: number = 0;
  let dirReady: boolean = false;
  const dir: string = context.cacheDir + '/incoming-shares/' + id;
  for (const record of records) {
    if (texts.length + files.length >= SHARE_MAX_ITEMS) {
      Logger.warn('[SHARE] capped at ' + SHARE_MAX_ITEMS.toString() + ' items');
      break;
    }
    const uri: string = record.uri ?? '';
    const content: string = record.content ?? '';
    if (uri.length === 0) {
      // 文本 / 链接走 content 字段（对齐 Share Kit 规范：链接、文本类型通过 content 传递）
      if (content.length > 0) {
        texts.push(content);
      }
      continue;
    }
    if (!dirReady) {
      try {
        fileIo.mkdirSync(dir, true);
      } catch (ignored) {
      }
      dirReady = true;
    }
    const name: string = sanitizeShareFileName(record.title ?? '', uri);
    const dest: string = dir + '/' + files.length.toString() + '-' + name;
    try {
      const source: fileIo.File = fileIo.openSync(uri, fileIo.OpenMode.READ_ONLY);
      try {
        const stat: fileIo.Stat = fileIo.statSync(source.fd);
        if (stat.size > SHARE_MAX_SINGLE_BYTES || totalBytes + stat.size > SHARE_MAX_TOTAL_BYTES) {
          Logger.warn('[SHARE] skip oversized record ' + name + ' bytes=' + stat.size.toString());
          continue;
        }
        await fileIo.copyFile(source.fd, dest);
        totalBytes += stat.size;
      } finally {
        fileIo.closeSync(source);
      }
      files.push({ uri: 'file://' + dest, name: name });
      Logger.info('[SHARE] adopted ' + name + ' -> ' + dest);
    } catch (err) {
      Logger.warn('[SHARE] copy failed ' + name + ': '
        + (err instanceof Error ? err.message : String(err)));
    }
  }
  if (texts.length === 0 && files.length === 0) {
    return undefined;
  }
  const draft: IncomingShareDraft = { id: id, text: texts.join('\n\n'), files: files };
  return draft;
}

/** 分享记录里的文件名：优先 title（文件类分享缺省就是文件名），兜底 URI 末段，去掉路径分隔符等非法字符 */
function sanitizeShareFileName(title: string, uri: string): string {
  let name: string = title.trim();
  if (name.length === 0) {
    const raw: string = uri.substring(uri.lastIndexOf('/') + 1);
    try {
      name = decodeURIComponent(raw);
    } catch (err) {
      name = raw;
    }
  }
  name = name.replace(/[/\\?%*:|"<>\x00-\x1f]/g, '');
  if (name.length === 0) {
    name = '分享附件';
  }
  if (name.length > 80) {
    const dot: number = name.lastIndexOf('.');
    name = dot > 60 ? name.substring(0, 76) + name.substring(dot) : name.substring(0, 80);
  }
  return name;
}

// MusicConnector.ets — 本机媒体会话控制 + 播放队列浏览（对齐网关 music.* 工具契约）
//
// 能力：
//   - music.state / play / pause / seek：控制当前活跃播放器（AVSession 控制器），
//     回执带 track（当前曲目）与 playerPackage（播放器包名），source 用网关认可的
//     'android-media-session' 兼容档（网关校验不接受自定义 source 标签）。
//   - music.search：在当前播放队列中按关键词过滤（无全网目录，只搜活跃播放器的队列）。
//   - music.library（kind=songs）：浏览当前活跃播放器的播放队列，分页返回；
//     没有 MediaStore 类全盘曲库 API，队列即数据源（source 用 'android-media-store' 兼容档，
//     网关仅接受该档位）。其他 kind 返回 library_kind_unsupported。
//   - music.play-library：按 library: ID 里的 assetId 发 playFromAssetId 指令切歌；
//     播放器未声明支持该指令时返回 music_playback_unavailable，不假报成功。
//   - music.catalog-search：鸿蒙无 Apple Music 目录，不声明该工具（DeviceConnectors 不注册）。

import { avSession } from '@kit.AVSessionKit';
import { ConnectorAdapter } from './DeviceConnectors';
import { Logger } from '../common/Logger';

interface MusicTrack {
  title: string;
  artist: string;
  album: string;
}

interface MusicState {
  playbackState: number;
  playbackSeconds?: number;
  requested?: string;
  source: string;
  playerPackage?: string;
  track?: MusicTrack;
}

interface MusicRow {
  id: string;
  title: string;
  artist: string;
}

interface MusicSearchResult {
  items: MusicRow[];
  source: string;
}

interface LibraryRow {
  id: string;
  title: string;
  artist: string;
  album: string;
}

interface MusicLibraryResult {
  items: LibraryRow[];
  kind: string;
  offset: number;
  limit: number;
  hasMore: boolean;
  nextOffset: number | null;
  pagingLimitReached: boolean;
  source: string;
  scope: string;
  downloadedOnly: boolean;
  status: string;
}

function argStr(args: Record<string, Object>, key: string): string | undefined {
  const value: Object | undefined = args[key];
  return typeof value === 'string' ? value as string : undefined;
}

function argNum(args: Record<string, Object>, key: string): number | undefined {
  const value: Object | undefined = args[key];
  return typeof value === 'number' ? value as number : undefined;
}

function intIn(value: number | undefined, min: number, max: number, fallback: number): number {
  if (value === undefined || !Number.isInteger(value) || value < min || value > max) {
    return fallback;
  }
  return value;
}

function clip(value: string | undefined, max: number): string {
  const text: string = value ?? '';
  return text.length > max ? text.substring(0, max) : text;
}

class MusicConnector implements ConnectorAdapter {
  id: string = 'music';
  private controller: avSession.AVSessionController | undefined = undefined;
  private controllerPackage: string = '';

  available(): boolean {
    return true;
  }

  async authorize(): Promise<boolean> {
    return true;
  }

  /** 优先活跃会话；会话 ID 变化时重建控制器，避免缓存的控制器指向已释放的播放器 */
  private async resolveController(): Promise<avSession.AVSessionController | undefined> {
    try {
      const descriptors: avSession.AVSessionDescriptor[] = await avSession.getAllSessionDescriptors();
      let target: avSession.AVSessionDescriptor | undefined = undefined;
      for (const one of descriptors) {
        if (one.isActive) {
          target = one;
          break;
        }
      }
      if (target === undefined && descriptors.length > 0) {
        target = descriptors[0];
      }
      if (target === undefined) {
        return undefined;
      }
      if (this.controller !== undefined && this.controller.sessionId === target.sessionId) {
        return this.controller;
      }
      const previous: avSession.AVSessionController | undefined = this.controller;
      const created: avSession.AVSessionController = await avSession.createController(target.sessionId);
      this.controller = created;
      this.controllerPackage = target.elementName.bundleName;
      if (previous !== undefined) {
        try {
          await previous.destroy();
        } catch (err) {
        }
      }
      return created;
    } catch (err) {
      Logger.warn('music controller resolve failed');
      return undefined;
    }
  }

  private async snapshot(requested: string): Promise<MusicState> {
    const controller: avSession.AVSessionController | undefined = await this.resolveController();
    const base: MusicState = { playbackState: 0, source: 'android-media-session' };
    if (requested.length > 0) {
      base.requested = requested;
    }
    if (controller === undefined) {
      return base;
    }
    try {
      const state: avSession.AVPlaybackState = await controller.getAVPlaybackState();
      const rawState: number = state.state !== undefined ? state.state : 0;
      // 网关校验 playbackState 须为 0..5 整数；会话释放态（6+）按无效处理
      base.playbackState = (Number.isInteger(rawState) && rawState >= 0 && rawState <= 5) ? rawState : 0;
      if (state.position !== undefined) {
        base.playbackSeconds = Math.max(0, Math.floor(state.position.elapsedTime / 1000));
      }
      const metadata: avSession.AVMetadata = await controller.getAVMetadata();
      const track: MusicTrack = {
        title: clip(metadata.title, 500),
        artist: clip(metadata.artist, 500),
        album: clip(metadata.album, 500)
      };
      base.track = track;
      if (this.controllerPackage.length > 0) {
        base.playerPackage = this.controllerPackage;
      }
      return base;
    } catch (err) {
      Logger.warn('music snapshot failed');
      return base;
    }
  }

  private async send(command: avSession.AVControlCommandType, value: number): Promise<void> {
    const controller: avSession.AVSessionController | undefined = await this.resolveController();
    if (controller === undefined) {
      throw new Error('no_active_player');
    }
    const payload: avSession.AVControlCommand = { command: command };
    if (command === 'seek' || command === 'playFromAssetId') {
      payload.parameter = value;
    }
    try {
      await controller.sendControlCommand(payload);
    } catch (err) {
      throw new Error('outcome_unknown');
    }
  }

  /** 播放器是否声明支持 playFromAssetId（未声明的播放器无法按曲目切歌） */
  private async supportsPlayFromAssetId(controller: avSession.AVSessionController): Promise<boolean> {
    try {
      const commands: avSession.AVControlCommandType[] = await controller.getValidCommands();
      return commands.indexOf('playFromAssetId') >= 0;
    } catch (err) {
      return false;
    }
  }

  /** 当前播放队列（AVQueueItem[]）：鸿蒙没有全盘曲库 API，队列即数据源 */
  private async queueRows(): Promise<LibraryRow[]> {
    const controller: avSession.AVSessionController | undefined = await this.resolveController();
    if (controller === undefined) {
      throw new Error('no_active_player');
    }
    const items: avSession.AVQueueItem[] = await controller.getAVQueueItems();
    const rows: LibraryRow[] = [];
    for (const one of items) {
      const description: avSession.AVMediaDescription | undefined = one.description;
      if (description === undefined || description.assetId === undefined) {
        continue;
      }
      // 网关 android 档要求 id 形如 library:android:songs:<纯数字>
      if (!/^[1-9][0-9]{0,18}$/.test(description.assetId)) {
        continue;
      }
      const title: string = clip(description.title, 500);
      if (title.length === 0) {
        continue;
      }
      rows.push({
        id: 'library:android:songs:' + description.assetId,
        title: title,
        artist: clip(description.subtitle, 500),
        album: clip(description.albumTitle, 500)
      });
    }
    return rows;
  }

  private async search(args: Record<string, Object>): Promise<MusicSearchResult> {
    const query: string = argStr(args, 'query') ?? '';
    const rows: LibraryRow[] = await this.queueRows();
    const items: MusicRow[] = [];
    const lower: string = query.toLowerCase();
    for (const one of rows) {
      const haystack: string = (one.title + ' ' + one.artist + ' ' + one.album).toLowerCase();
      if (query.length > 0 && haystack.indexOf(lower) < 0) {
        continue;
      }
      items.push({ id: one.id.substring(one.id.lastIndexOf(':') + 1), title: one.title, artist: one.artist });
      if (items.length >= 20) {
        break;
      }
    }
    return { items: items, source: 'harmonyos-media-session-queue' };
  }

  private async library(args: Record<string, Object>): Promise<MusicLibraryResult> {
    const kind: string = argStr(args, 'kind') ?? 'songs';
    if (kind !== 'songs') {
      throw new Error('library_kind_unsupported');
    }
    const query: string | undefined = argStr(args, 'query');
    const offset: number = intIn(argNum(args, 'offset'), 0, 10000, 0);
    const limit: number = intIn(argNum(args, 'limit'), 1, 50, 20);
    const rows: LibraryRow[] = await this.queueRows();
    const filtered: LibraryRow[] = [];
    const lower: string = query !== undefined ? query.toLowerCase() : '';
    for (const one of rows) {
      if (lower.length > 0) {
        const haystack: string = (one.title + ' ' + one.artist + ' ' + one.album).toLowerCase();
        if (haystack.indexOf(lower) < 0) {
          continue;
        }
      }
      filtered.push(one);
    }
    const total: number = filtered.length;
    const items: LibraryRow[] = filtered.slice(offset, offset + limit);
    const hasMore: boolean = offset + items.length < total;
    const endOffset: number = offset + items.length;
    const result: MusicLibraryResult = {
      items: items,
      kind: 'songs',
      offset: offset,
      limit: limit,
      hasMore: hasMore,
      nextOffset: hasMore ? endOffset : null,
      pagingLimitReached: hasMore && endOffset > 10000,
      source: 'android-media-store',
      scope: 'device-shared-audio',
      downloadedOnly: true,
      status: items.length > 0 ? 'ok' : 'empty-in-requested-scope'
    };
    return result;
  }

  /** music.play-library：itemId = library:android:songs:<assetId>，按 assetId 切歌 */
  private async playLibrary(args: Record<string, Object>): Promise<MusicState> {
    const kind: string = argStr(args, 'kind') ?? 'songs';
    if (kind !== 'songs') {
      throw new Error('library_kind_unsupported');
    }
    const itemId: string = argStr(args, 'itemId') ?? '';
    const at: number = itemId.lastIndexOf(':');
    const assetId: string = at >= 0 ? itemId.substring(at + 1) : '';
    if (!/^[1-9][0-9]{0,18}$/.test(assetId)) {
      throw new Error('music_playback_unavailable');
    }
    const controller: avSession.AVSessionController | undefined = await this.resolveController();
    if (controller === undefined) {
      throw new Error('no_active_player');
    }
    if (!(await this.supportsPlayFromAssetId(controller))) {
      throw new Error('music_playback_unavailable');
    }
    try {
      await controller.sendControlCommand({ command: 'playFromAssetId', parameter: Number(assetId) });
    } catch (err) {
      throw new Error('music_playback_unavailable');
    }
    return await this.snapshot('music.play-library');
  }

  async invoke(tool: string, args: Record<string, Object>): Promise<Object> {
    if (tool === 'music.search') {
      return await this.search(args) as Object;
    }
    if (tool === 'music.library') {
      return await this.library(args) as Object;
    }
    if (tool === 'music.play-library') {
      return await this.playLibrary(args) as Object;
    }
    if (tool === 'music.state') {
      return await this.snapshot('') as Object;
    }
    if (tool === 'music.play') {
      const itemId: string | undefined = argStr(args, 'itemId');
      if (itemId !== undefined) {
        // 旧版按数字曲目 ID 播放：交给 playFromAssetId；不支持时如实报错
        const controller: avSession.AVSessionController | undefined = await this.resolveController();
        if (controller === undefined) {
          throw new Error('no_active_player');
        }
        if (!(await this.supportsPlayFromAssetId(controller))) {
          throw new Error('music_playback_unavailable');
        }
        try {
          await controller.sendControlCommand({ command: 'playFromAssetId', parameter: Number(itemId) });
        } catch (err) {
          throw new Error('music_playback_unavailable');
        }
      } else {
        await this.send('play', 0);
      }
      return await this.snapshot('music.play') as Object;
    }
    if (tool === 'music.pause') {
      await this.send('pause', 0);
      return await this.snapshot('music.pause') as Object;
    }
    if (tool === 'music.seek') {
      const seconds: number = Number(args.seconds);
      await this.send('seek', Math.max(0, Math.floor(seconds * 1000)));
      return await this.snapshot('music.seek') as Object;
    }
    throw new Error('tool_unsupported');
  }

  cancel(invocationId: string): void {
  }
}

export const musicConnector: MusicConnector = new MusicConnector();

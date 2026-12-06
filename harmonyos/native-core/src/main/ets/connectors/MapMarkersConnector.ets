// MapMarkersConnector.ets — Whaleness 自有地点标记（对齐 iOS maps.markers.* 工具契约）
//
// 工具：maps.markers.create / list / update / delete（归属 location 模块，随位置开关生效）
// 存储：App 私有目录按主机隔离的 JSON 文件（filesDir/phone-map-markers/<hostId>.json），
//       「写临时文件 + rename」原子替换；标记与操作回执同一份落盘，存储失败不假报成功。
// 回执：create/update/delete 按 operationId 幂等——相同参数重试返回原快照（replayed=true），
//       改参数复用同一 operationId 返回 operation_conflict；回执是历史快照，不代表当前状态。
// 隔离：hostId = CredentialStore.activeGatewayId()（当前活动主机），切换主机各自读写。

import { fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { ConnectorAdapter } from './DeviceConnectors';
import { CredentialStore } from '../state/CredentialStore';
import { Logger } from '../common/Logger';
import { asRec, str, num, arr } from '../protocol/GatewayFrameCodec';

const MARKER_SOURCE = 'whaleness-host-markers';
const RECEIPT_CAP = 400;
const ABSENT = '\u0000absent';

interface MarkerRecord {
  id: string;
  name: string;
  latitude: number;
  longitude: number;
  address: string;
  notes: string;
  revision: number;
  createdAt: string;
  updatedAt: string;
}

interface MarkerReceipt {
  tool: string;
  operationId: string;
  fingerprint: string;
  status: string;
  marker: MarkerRecord | null;
  markerId: string;
  existed: boolean;
}

interface MarkerFile {
  markers: MarkerRecord[];
  receipts: MarkerReceipt[];
}

interface MarkerListResult {
  items: MarkerRecord[];
  total: number;
  offset: number;
  limit: number;
  hasMore: boolean;
  nextOffset: number | null;
  source: string;
}

interface MarkerWriteResult {
  marker: MarkerRecord;
  operationId: string;
  status: string;
  replayed: boolean;
  source: string;
}

interface MarkerDeleteResult {
  markerId: string;
  operationId: string;
  status: string;
  existed: boolean;
  replayed: boolean;
  source: string;
}

function isUuid(value: string): boolean {
  return /^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$/.test(value);
}

/** 与网关 markerText 一致：无 NUL、长度受限；allowEmpty=false 时必须非空 */
function markerTextOk(value: string | undefined, max: number, allowEmpty: boolean): boolean {
  if (typeof value !== 'string' || value.indexOf('\0') >= 0 || value.length > max) {
    return false;
  }
  return allowEmpty || value.trim().length > 0;
}

function argStr(args: Record<string, Object>, key: string): string | undefined {
  const value: Object | undefined = args[key];
  return typeof value === 'string' ? value as string : undefined;
}

function argNum(args: Record<string, Object>, key: string): number | undefined {
  const value: Object | undefined = args[key];
  return typeof value === 'number' ? value as number : undefined;
}

function intIn(value: number | undefined, min: number, max: number): number | undefined {
  if (value === undefined || !Number.isInteger(value) || value < min || value > max) {
    return undefined;
  }
  return value;
}

function cloneMarker(m: MarkerRecord): MarkerRecord {
  return {
    id: m.id,
    name: m.name,
    latitude: m.latitude,
    longitude: m.longitude,
    address: m.address,
    notes: m.notes,
    revision: m.revision,
    createdAt: m.createdAt,
    updatedAt: m.updatedAt
  };
}

/** 回执参数指纹：字段缺失用哨兵占位，区分「未提供」与「空串」 */
function fingerprint(parts: (string | undefined)[]): string {
  const joined: string[] = [];
  for (const one of parts) {
    joined.push(one === undefined ? ABSENT : one);
  }
  return 'v1|' + joined.join('\u0001');
}

class MapMarkersConnector implements ConnectorAdapter {
  id: string = 'markers';
  private hostId: string = '';
  private markers: MarkerRecord[] = [];
  private receipts: MarkerReceipt[] = [];
  private loaded: boolean = false;

  available(): boolean {
    return true;
  }

  async authorize(): Promise<boolean> {
    return true;
  }

  private storePath(context: common.UIAbilityContext): string {
    const safe: string = this.hostId.replace(/[^a-zA-Z0-9_-]/g, '').substring(0, 64);
    return context.filesDir + '/phone-map-markers/' + (safe.length > 0 ? safe : 'default') + '.json';
  }

  private ensureLoaded(): void {
    const host: string = CredentialStore.get().activeGatewayId();
    const current: string = host.length > 0 ? host : 'default';
    if (this.loaded && this.hostId === current) {
      return;
    }
    this.hostId = current;
    this.markers = [];
    this.receipts = [];
    this.loaded = true;
    const context: common.UIAbilityContext | undefined = AppStorage.get<common.UIAbilityContext>('uiAbilityContext');
    if (context === undefined) {
      return;
    }
    let path: string = '';
    try {
      path = this.storePath(context);
      if (!fs.accessSync(path)) {
        return;
      }
      const parsed: Object = JSON.parse(fs.readTextSync(path));
      const rawMarkers: Object[] | undefined = arr(parsed, 'markers');
      if (rawMarkers !== undefined) {
        for (const one of rawMarkers) {
          const marker: MarkerRecord | null = this.parseMarker(one);
          if (marker !== null) {
            this.markers.push(marker);
          }
        }
      }
      const rawReceipts: Object[] | undefined = arr(parsed, 'receipts');
      if (rawReceipts !== undefined) {
        for (const one of rawReceipts) {
          const receipt: MarkerReceipt | null = this.parseReceipt(one);
          if (receipt !== null) {
            this.receipts.push(receipt);
          }
        }
      }
    } catch (err) {
      Logger.warn('markers store load failed: ' + path);
      this.markers = [];
      this.receipts = [];
    }
  }

  private parseMarker(raw: Object): MarkerRecord | null {
    const id: string | undefined = str(raw, 'id');
    const name: string | undefined = str(raw, 'name');
    const latitude: number | undefined = num(raw, 'latitude');
    const longitude: number | undefined = num(raw, 'longitude');
    const address: string | undefined = str(raw, 'address');
    const notes: string | undefined = str(raw, 'notes');
    const revision: number | undefined = num(raw, 'revision');
    const createdAt: string | undefined = str(raw, 'createdAt');
    const updatedAt: string | undefined = str(raw, 'updatedAt');
    if (id === undefined || !isUuid(id) || name === undefined || latitude === undefined || longitude === undefined
      || address === undefined || notes === undefined || revision === undefined
      || createdAt === undefined || updatedAt === undefined) {
      return null;
    }
    return {
      id: id,
      name: name,
      latitude: latitude,
      longitude: longitude,
      address: address,
      notes: notes,
      revision: revision,
      createdAt: createdAt,
      updatedAt: updatedAt
    };
  }

  private parseReceipt(raw: Object): MarkerReceipt | null {
    const tool: string | undefined = str(raw, 'tool');
    const operationId: string | undefined = str(raw, 'operationId');
    const fp: string | undefined = str(raw, 'fingerprint');
    const status: string | undefined = str(raw, 'status');
    const markerId: string | undefined = str(raw, 'markerId');
    if (tool === undefined || operationId === undefined || !isUuid(operationId)
      || fp === undefined || status === undefined) {
      return null;
    }
    const rec: Record<string, Object> | undefined = asRec(raw);
    let marker: MarkerRecord | null = null;
    let existed: boolean = false;
    if (rec !== undefined) {
      const markerRaw: Object | undefined = rec['marker'];
      if (markerRaw !== undefined && markerRaw !== null) {
        marker = this.parseMarker(markerRaw);
      }
      const existedRaw: Object | undefined = rec['existed'];
      if (typeof existedRaw === 'boolean') {
        existed = existedRaw as boolean;
      }
    }
    return {
      tool: tool,
      operationId: operationId,
      fingerprint: fp,
      status: status,
      marker: marker,
      markerId: markerId !== undefined ? markerId : '',
      existed: existed
    };
  }

  /** 落盘：临时文件 + rename 原子替换；失败抛错，由调用方回滚 */
  private persist(): void {
    const context: common.UIAbilityContext | undefined = AppStorage.get<common.UIAbilityContext>('uiAbilityContext');
    if (context === undefined) {
      throw new Error('marker_store_unavailable');
    }
    const dir: string = context.filesDir + '/phone-map-markers';
    try {
      fs.mkdirSync(dir);
    } catch (err) {
    }
    const path: string = this.storePath(context);
    const tmp: string = path + '.tmp';
    const file: MarkerFile = { markers: this.markers, receipts: this.receipts };
    const payload: string = JSON.stringify(file);
    const handle = fs.openSync(tmp, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(handle.fd, payload);
    } finally {
      fs.closeSync(handle);
    }
    fs.renameSync(tmp, path);
  }

  private findReceipt(tool: string, operationId: string): MarkerReceipt | undefined {
    for (const one of this.receipts) {
      if (one.tool === tool && one.operationId === operationId) {
        return one;
      }
    }
    return undefined;
  }

  private pushReceipt(receipt: MarkerReceipt): void {
    this.receipts.push(receipt);
    while (this.receipts.length > RECEIPT_CAP) {
      this.receipts.splice(0, 1);
    }
  }

  private requireOperationId(args: Record<string, Object>): string {
    const operationId: string | undefined = argStr(args, 'operationId');
    if (operationId === undefined || !isUuid(operationId)) {
      throw new Error('invalid_request');
    }
    return operationId;
  }

  private async create(args: Record<string, Object>): Promise<Object> {
    const operationId: string = this.requireOperationId(args);
    const name: string | undefined = argStr(args, 'name');
    const latitude: number | undefined = argNum(args, 'latitude');
    const longitude: number | undefined = argNum(args, 'longitude');
    const address: string = argStr(args, 'address') ?? '';
    const notes: string = argStr(args, 'notes') ?? '';
    if (name === undefined || latitude === undefined || longitude === undefined) {
      throw new Error('invalid_request');
    }
    if (!markerTextOk(name, 200, false)
      || !Number.isFinite(latitude) || latitude < -90 || latitude > 90
      || !Number.isFinite(longitude) || longitude < -180 || longitude > 180
      || !markerTextOk(address, 400, true) || !markerTextOk(notes, 1000, true)) {
      throw new Error('invalid_request');
    }
    const fp: string = fingerprint([name, String(latitude), String(longitude), address, notes]);
    const existing: MarkerReceipt | undefined = this.findReceipt('maps.markers.create', operationId);
    if (existing !== undefined) {
      if (existing.fingerprint !== fp || existing.marker === null) {
        throw new Error('operation_conflict');
      }
      const replayed: MarkerWriteResult = {
        marker: cloneMarker(existing.marker),
        operationId: operationId,
        status: 'created',
        replayed: true,
        source: MARKER_SOURCE
      };
      return replayed as Object;
    }
    const now: string = new Date().toISOString();
    const marker: MarkerRecord = {
      id: util.generateRandomUUID(),
      name: name,
      latitude: latitude,
      longitude: longitude,
      address: address,
      notes: notes,
      revision: 1,
      createdAt: now,
      updatedAt: now
    };
    this.markers.push(marker);
    this.pushReceipt({
      tool: 'maps.markers.create',
      operationId: operationId,
      fingerprint: fp,
      status: 'created',
      marker: cloneMarker(marker),
      markerId: marker.id,
      existed: true
    });
    try {
      this.persist();
    } catch (err) {
      this.markers.pop();
      this.receipts.pop();
      throw new Error('marker_store_unavailable');
    }
    const result: MarkerWriteResult = {
      marker: cloneMarker(marker),
      operationId: operationId,
      status: 'created',
      replayed: false,
      source: MARKER_SOURCE
    };
    return result as Object;
  }

  private async update(args: Record<string, Object>): Promise<Object> {
    const operationId: string = this.requireOperationId(args);
    const markerId: string | undefined = argStr(args, 'markerId');
    if (markerId === undefined || !isUuid(markerId)) {
      throw new Error('invalid_request');
    }
    const name: string | undefined = argStr(args, 'name');
    const latitude: number | undefined = argNum(args, 'latitude');
    const longitude: number | undefined = argNum(args, 'longitude');
    const address: string | undefined = argStr(args, 'address');
    const notes: string | undefined = argStr(args, 'notes');
    const expectedRevision: number | undefined = intIn(argNum(args, 'expectedRevision'), 1, 2147483647);
    if (name === undefined && latitude === undefined && longitude === undefined
      && address === undefined && notes === undefined) {
      throw new Error('invalid_request');
    }
    if ((latitude === undefined) !== (longitude === undefined)) {
      throw new Error('invalid_request');
    }
    if (name !== undefined && !markerTextOk(name, 200, false)) {
      throw new Error('invalid_request');
    }
    if (address !== undefined && !markerTextOk(address, 400, true)) {
      throw new Error('invalid_request');
    }
    if (notes !== undefined && !markerTextOk(notes, 1000, true)) {
      throw new Error('invalid_request');
    }
    if (latitude !== undefined && (!Number.isFinite(latitude) || latitude < -90 || latitude > 90)) {
      throw new Error('invalid_request');
    }
    if (longitude !== undefined && (!Number.isFinite(longitude) || longitude < -180 || longitude > 180)) {
      throw new Error('invalid_request');
    }
    const fp: string = fingerprint([markerId,
      name !== undefined ? name : undefined,
      latitude !== undefined ? String(latitude) : undefined,
      longitude !== undefined ? String(longitude) : undefined,
      address !== undefined ? address : undefined,
      notes !== undefined ? notes : undefined,
      expectedRevision !== undefined ? String(expectedRevision) : undefined]);
    const existing: MarkerReceipt | undefined = this.findReceipt('maps.markers.update', operationId);
    if (existing !== undefined) {
      if (existing.fingerprint !== fp || existing.marker === null) {
        throw new Error('operation_conflict');
      }
      const replayed: MarkerWriteResult = {
        marker: cloneMarker(existing.marker),
        operationId: operationId,
        status: 'updated',
        replayed: true,
        source: MARKER_SOURCE
      };
      return replayed as Object;
    }
    const marker: MarkerRecord | undefined = this.findMarker(markerId);
    if (marker === undefined) {
      throw new Error('marker_not_found');
    }
    if (expectedRevision !== undefined && expectedRevision !== marker.revision) {
      throw new Error('marker_revision_conflict');
    }
    const before: MarkerRecord = cloneMarker(marker);
    if (name !== undefined) {
      marker.name = name;
    }
    if (latitude !== undefined && longitude !== undefined) {
      marker.latitude = latitude;
      marker.longitude = longitude;
    }
    if (address !== undefined) {
      marker.address = address;
    }
    if (notes !== undefined) {
      marker.notes = notes;
    }
    marker.revision = marker.revision + 1;
    marker.updatedAt = new Date().toISOString();
    this.pushReceipt({
      tool: 'maps.markers.update',
      operationId: operationId,
      fingerprint: fp,
      status: 'updated',
      marker: cloneMarker(marker),
      markerId: marker.id,
      existed: true
    });
    try {
      this.persist();
    } catch (err) {
      const index: number = this.markers.indexOf(marker);
      if (index >= 0) {
        this.markers[index] = before;
      }
      this.receipts.pop();
      throw new Error('marker_store_unavailable');
    }
    const result: MarkerWriteResult = {
      marker: cloneMarker(marker),
      operationId: operationId,
      status: 'updated',
      replayed: false,
      source: MARKER_SOURCE
    };
    return result as Object;
  }

  private async remove(args: Record<string, Object>): Promise<Object> {
    const operationId: string = this.requireOperationId(args);
    const markerId: string | undefined = argStr(args, 'markerId');
    if (markerId === undefined || !isUuid(markerId)) {
      throw new Error('invalid_request');
    }
    const expectedRevision: number | undefined = intIn(argNum(args, 'expectedRevision'), 1, 2147483647);
    const fp: string = fingerprint([markerId,
      expectedRevision !== undefined ? String(expectedRevision) : undefined]);
    const existing: MarkerReceipt | undefined = this.findReceipt('maps.markers.delete', operationId);
    if (existing !== undefined) {
      if (existing.fingerprint !== fp) {
        throw new Error('operation_conflict');
      }
      const replayed: MarkerDeleteResult = {
        markerId: existing.markerId,
        operationId: operationId,
        status: 'deleted',
        existed: existing.existed,
        replayed: true,
        source: MARKER_SOURCE
      };
      return replayed as Object;
    }
    const marker: MarkerRecord | undefined = this.findMarker(markerId);
    let existed: boolean = false;
    if (marker !== undefined) {
      if (expectedRevision !== undefined && expectedRevision !== marker.revision) {
        throw new Error('marker_revision_conflict');
      }
      const index: number = this.markers.indexOf(marker);
      if (index >= 0) {
        this.markers.splice(index, 1);
        existed = true;
      }
    }
    this.pushReceipt({
      tool: 'maps.markers.delete',
      operationId: operationId,
      fingerprint: fp,
      status: 'deleted',
      marker: null,
      markerId: markerId,
      existed: existed
    });
    try {
      this.persist();
    } catch (err) {
      if (marker !== undefined && existed) {
        this.markers.push(marker);
      }
      this.receipts.pop();
      throw new Error('marker_store_unavailable');
    }
    const result: MarkerDeleteResult = {
      markerId: markerId,
      operationId: operationId,
      status: 'deleted',
      existed: existed,
      replayed: false,
      source: MARKER_SOURCE
    };
    return result as Object;
  }

  private findMarker(markerId: string): MarkerRecord | undefined {
    for (const one of this.markers) {
      if (one.id === markerId) {
        return one;
      }
    }
    return undefined;
  }

  private async list(args: Record<string, Object>): Promise<Object> {
    const query: string | undefined = argStr(args, 'query');
    const offset: number = intIn(argNum(args, 'offset'), 0, 2147483647) ?? 0;
    const limit: number = intIn(argNum(args, 'limit'), 1, 20) ?? 20;
    const filtered: MarkerRecord[] = [];
    for (const one of this.markers) {
      if (query !== undefined && query.length > 0) {
        if (one.name.indexOf(query) < 0 && one.address.indexOf(query) < 0 && one.notes.indexOf(query) < 0) {
          continue;
        }
      }
      filtered.push(one);
    }
    filtered.sort((a: MarkerRecord, b: MarkerRecord): number => {
      if (a.updatedAt !== b.updatedAt) {
        return a.updatedAt < b.updatedAt ? 1 : -1;
      }
      return a.id < b.id ? -1 : (a.id > b.id ? 1 : 0);
    });
    const total: number = filtered.length;
    const items: MarkerRecord[] = filtered.slice(offset, offset + limit);
    const hasMore: boolean = offset + items.length < total;
    const result: MarkerListResult = {
      items: items,
      total: total,
      offset: offset,
      limit: limit,
      hasMore: hasMore,
      nextOffset: hasMore ? offset + items.length : null,
      source: MARKER_SOURCE
    };
    return result as Object;
  }

  async invoke(tool: string, args: Record<string, Object>): Promise<Object> {
    this.ensureLoaded();
    if (tool === 'maps.markers.create') {
      return await this.create(args);
    }
    if (tool === 'maps.markers.update') {
      return await this.update(args);
    }
    if (tool === 'maps.markers.delete') {
      return await this.remove(args);
    }
    if (tool === 'maps.markers.list') {
      return await this.list(args);
    }
    throw new Error('tool_unsupported');
  }

  cancel(invocationId: string): void {
    // 纯本地同步存储，无可取消任务
  }
}

export const mapMarkersConnector: MapMarkersConnector = new MapMarkersConnector();

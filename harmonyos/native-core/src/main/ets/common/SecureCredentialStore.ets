import { asset } from '@kit.AssetStoreKit';
import { utf8Decode, utf8Encode } from '../crypto/DshCrypto';

/**
 * HarmonyOS AssetStore wrapper for sensitive gateway credentials.
 * AssetStore 的 SECRET 单值上限 1024 字节，而多主机凭据 JSON 会超过该大小
 * （写入抛 "Value byte length[1178] of tag[asset.Tag.SECRET] is out of range"）。
 * 这里按 1000 字节分片：第 0 片用主 alias，其余用 <alias>.c1/.c2…；读回时拼接再解码。
 * Falls back to null when the device policy or asset service is unavailable;
 * callers can then migrate from the legacy Preferences record.
 */
export class SecureCredentialStore {
  private static readonly ALIAS: string = 'dsh.gateway.credentials.v1';
  private static readonly CHUNK_BYTES: number = 1000;
  private static readonly MAX_CHUNKS: number = 32;

  private static aliasFor(index: number): string {
    return index === 0 ? SecureCredentialStore.ALIAS
      : SecureCredentialStore.ALIAS + '.c' + index.toString();
  }

  private static readOne(alias: string): Uint8Array | null {
    try {
      const query: asset.AssetMap = new Map<asset.Tag, asset.Value>();
      query.set(asset.Tag.ALIAS, utf8Encode(alias));
      // 不显式要 ALL 时查询只回属性，不回 SECRET。
      query.set(asset.Tag.RETURN_TYPE, asset.ReturnType.ALL);
      const values: asset.AssetMap[] = asset.querySync(query);
      if (values.length === 0) return null;
      const secret: asset.Value | undefined = values[0].get(asset.Tag.SECRET);
      return secret instanceof Uint8Array ? secret : null;
    } catch (err) {
      return null;
    }
  }

  private static writeOne(alias: string, bytes: Uint8Array): boolean {
    try {
      const query: asset.AssetMap = new Map<asset.Tag, asset.Value>();
      query.set(asset.Tag.ALIAS, utf8Encode(alias));
      const updated: asset.AssetMap = new Map<asset.Tag, asset.Value>();
      updated.set(asset.Tag.SECRET, bytes);
      try {
        asset.updateSync(query, updated);
        return true;
      } catch (updateErr) {
      }
      const created: asset.AssetMap = new Map<asset.Tag, asset.Value>();
      created.set(asset.Tag.ALIAS, utf8Encode(alias));
      created.set(asset.Tag.SECRET, bytes);
      created.set(asset.Tag.ACCESSIBILITY, asset.Accessibility.DEVICE_POWERED_ON);
      asset.addSync(created);
      return true;
    } catch (err) {
      return false;
    }
  }

  private static removeOne(alias: string): boolean {
    try {
      const query: asset.AssetMap = new Map<asset.Tag, asset.Value>();
      query.set(asset.Tag.ALIAS, utf8Encode(alias));
      asset.removeSync(query);
      return true;
    } catch (err) {
      return false;
    }
  }

  static read(): string | null {
    const first: Uint8Array | null = SecureCredentialStore.readOne(SecureCredentialStore.ALIAS);
    if (first === null) {
      return null;
    }
    const chunks: Uint8Array[] = [first];
    for (let i = 1; i < SecureCredentialStore.MAX_CHUNKS; i++) {
      const part: Uint8Array | null = SecureCredentialStore.readOne(SecureCredentialStore.aliasFor(i));
      if (part === null) {
        break;
      }
      chunks.push(part);
    }
    let total: number = 0;
    for (const chunk of chunks) {
      total += chunk.length;
    }
    const all: Uint8Array = new Uint8Array(total);
    let offset: number = 0;
    for (const chunk of chunks) {
      all.set(chunk, offset);
      offset += chunk.length;
    }
    try {
      return utf8Decode(all);
    } catch (err) {
      return null;
    }
  }

  static write(value: string): boolean {
    const bytes: Uint8Array = utf8Encode(value);
    const count: number = Math.max(1, Math.ceil(bytes.length / SecureCredentialStore.CHUNK_BYTES));
    if (count > SecureCredentialStore.MAX_CHUNKS) {
      return false;
    }
    let ok: boolean = true;
    for (let i = 0; i < count; i++) {
      const start: number = i * SecureCredentialStore.CHUNK_BYTES;
      const end: number = Math.min(bytes.length, start + SecureCredentialStore.CHUNK_BYTES);
      const slice: Uint8Array = bytes.slice(start, end);
      if (!SecureCredentialStore.writeOne(SecureCredentialStore.aliasFor(i), slice)) {
        ok = false;
      }
    }
    // 清理上一次遗留的多余分片（凭据变短时）
    for (let i = count; i < SecureCredentialStore.MAX_CHUNKS; i++) {
      if (!SecureCredentialStore.removeOne(SecureCredentialStore.aliasFor(i))) {
        break;
      }
    }
    return ok;
  }

  static clear(): void {
    for (let i = 1; i < SecureCredentialStore.MAX_CHUNKS; i++) {
      if (!SecureCredentialStore.removeOne(SecureCredentialStore.aliasFor(i))) {
        break;
      }
    }
    SecureCredentialStore.removeOne(SecureCredentialStore.ALIAS);
  }
}

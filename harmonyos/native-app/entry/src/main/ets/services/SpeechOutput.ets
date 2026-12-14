import { media } from '@kit.MediaKit';
import { fileIo } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { common } from '@kit.AbilityKit';
import { promptAction } from '@kit.ArkUI';
import { GatewayClient, GatewayFrame, Logger, str } from 'nativecore';

const SPEECH_RATE: number = 24000;
const SPEECH_CHANNELS: number = 1;
const SPEECH_BITS: number = 16;

/** 去掉 Markdown 标记、界面配置块（dsh-ui/genui）和代码围栏，只保留可朗读的正文。 */
export function speechCleanText(raw: string): string {
  if (raw.length === 0) {
    return '';
  }
  let value: string = raw;
  value = value.replace(/```(?:dsh-ui|dsh-genui|genui|json)[\s\S]*?```/g, ' ');
  value = value.replace(/<!--[\s\S]*?-->/g, ' ');
  value = value.replace(/!?\[([^\]\n]*)\]\([^\n)]*\)/g, '$1');
  value = value.replace(/^[ \t]{0,3}(?:#{1,6}|>|[-+*]|\d+\.)[ \t]+/gm, '');
  value = value.replace(/[*_`~]{1,3}/g, '');
  value = value.replace(/[ \t]+/g, ' ');
  return value.trim();
}

/** 按句读切成 ≤120 字的片段（网关单次合成上限 160 字）。 */
export function splitSpeechTexts(texts: string[]): string[] {
  const out: string[] = [];
  for (const raw of texts) {
    const text: string = speechCleanText(raw);
    if (text.length === 0) {
      continue;
    }
    let start: number = 0;
    while (start < text.length) {
      let end: number = Math.min(text.length, start + 120);
      if (end < text.length) {
        let pause: number = -1;
        for (let i = end - 1; i >= start + 32; i--) {
          const ch: string = text.charAt(i);
          if ('。！？.!?\n，, '.indexOf(ch) >= 0) {
            pause = i;
            break;
          }
        }
        if (pause >= 0) {
          end = pause + 1;
        }
        const lastCode: number = text.charCodeAt(end - 1);
        if (end > start + 1 && lastCode >= 0xD800 && lastCode <= 0xDBFF) {
          end -= 1;
        }
      }
      const part: string = text.substring(start, end).trim();
      if (part.length > 0) {
        out.push(part);
      }
      start = end;
    }
  }
  return out;
}

/**
 * 朗读 Agent 回复：经网关 speech-synthesize 调主机 DeepSeek TTS，拿 PCM16/24k 单声道分片；
 * 本机写 WAV 到 cache 后用 AVPlayer 顺序播放。账号/API Key 只在主机，手机不保存任何凭证。
 */
export class SpeechOutput {
  private static instance: SpeechOutput | null = null;
  private activeId: string = '';
  private paused: boolean = false;
  private playing: boolean = false;
  private generation: number = 0;
  private seq: number = 0;
  private segments: string[] = [];
  private pendingRequestId: string = '';
  private bufferedPath: string = '';
  private player: media.AVPlayer | null = null;
  private playerFile: fileIo.File | null = null;
  private context: common.UIAbilityContext | null = null;
  private tempFiles: string[] = [];

  static get(): SpeechOutput {
    if (SpeechOutput.instance === null) {
      SpeechOutput.instance = new SpeechOutput();
    }
    return SpeechOutput.instance;
  }

  private publish(): void {
    AppStorage.setOrCreate<string>('speechActiveId', this.activeId);
    AppStorage.setOrCreate<boolean>('speechPaused', this.paused);
  }

  isActive(id: string): boolean {
    return this.activeId.length > 0 && this.activeId === id;
  }

  isPaused(): boolean {
    return this.paused;
  }

  /** 点喇叭：未读→开始读本轮；正在读→暂停；已暂停→继续；再次点其他回复→切到那一轮。 */
  async toggle(id: string, texts: string[], context: common.UIAbilityContext): Promise<void> {
    if (id.length === 0) {
      return;
    }
    if (this.activeId === id) {
      this.paused = !this.paused;
      this.publish();
      if (this.paused) {
        const p: media.AVPlayer | null = this.player;
        if (p !== null) {
          try {
            await p.pause();
          } catch (pauseErr) {
          }
        }
      } else {
        const p: media.AVPlayer | null = this.player;
        if (p !== null) {
          try {
            await p.play();
          } catch (resumeErr) {
          }
        } else if (this.bufferedPath.length > 0) {
          const path: string = this.bufferedPath;
          this.bufferedPath = '';
          this.playPath(path, this.generation);
        } else {
          this.playNext();
        }
      }
      return;
    }
    await this.stopInternal(true);
    this.context = context;
    this.activeId = id;
    this.paused = false;
    this.segments = splitSpeechTexts(texts);
    this.publish();
    if (this.segments.length === 0) {
      this.toast('这轮回复没有可朗读的正文');
      this.activeId = '';
      this.publish();
      return;
    }
    this.playNext();
  }

  /** 主动停止（离开对话页/切对话时调用）。 */
  async stop(): Promise<void> {
    await this.stopInternal(true);
  }

  private async stopInternal(sendStop: boolean): Promise<void> {
    this.generation += 1;
    const pending: string = this.pendingRequestId;
    this.pendingRequestId = '';
    if (sendStop && pending.length > 0) {
      this.seq += 1;
      const stopId: string = 'tts-stop-' + Date.now().toString() + '-' + this.seq.toString();
      GatewayClient.get().requestSpeechStop(pending, stopId).catch(() => {
      });
    }
    await this.releasePlayer();
    if (this.bufferedPath.length > 0) {
      this.removeFile(this.bufferedPath);
      this.bufferedPath = '';
    }
    for (const one of this.tempFiles) {
      this.removeFile(one);
    }
    this.tempFiles = [];
    this.segments = [];
    this.activeId = '';
    this.paused = false;
    this.playing = false;
    this.publish();
  }

  private async releasePlayer(): Promise<void> {
    const p: media.AVPlayer | null = this.player;
    this.player = null;
    const f: fileIo.File | null = this.playerFile;
    this.playerFile = null;
    if (p !== null) {
      try {
        await p.release();
      } catch (releaseErr) {
      }
    }
    if (f !== null) {
      try {
        fileIo.closeSync(f);
      } catch (closeErr) {
      }
    }
  }

  private playNext(): void {
    if (this.activeId.length === 0 || this.paused) {
      return;
    }
    if (this.playing) {
      return;
    }
    if (this.bufferedPath.length > 0) {
      const path: string = this.bufferedPath;
      this.bufferedPath = '';
      this.playPath(path, this.generation);
      return;
    }
    if (this.pendingRequestId.length > 0) {
      return;
    }
    if (this.segments.length === 0) {
      this.finish();
      return;
    }
    this.requestNextSegment(this.generation);
  }

  private requestNextSegment(gen: number): void {
    if (gen !== this.generation || this.activeId.length === 0) {
      return;
    }
    if (this.pendingRequestId.length > 0 || this.segments.length === 0) {
      return;
    }
    const text: string = this.segments.shift() as string;
    this.seq += 1;
    const requestId: string = 'tts-' + Date.now().toString() + '-' + this.seq.toString();
    this.pendingRequestId = requestId;
    GatewayClient.get().requestSpeechSynthesize(text, requestId).then((frame: GatewayFrame) => {
      if (gen !== this.generation || this.activeId.length === 0) {
        return;
      }
      if (this.pendingRequestId !== requestId) {
        return;
      }
      this.pendingRequestId = '';
      const pcm: string = str(frame, 'pcmBase64') ?? '';
      Logger.info('speech audio received base64Len=' + pcm.length.toString());
      if (pcm.length === 0) {
        this.fail('朗读失败：主机没有返回音频');
        return;
      }
      const path: string = this.writeWav(pcm);
      if (path.length === 0) {
        this.fail('朗读失败：无法保存音频');
        return;
      }
      if (gen !== this.generation || this.activeId.length === 0) {
        this.removeFile(path);
        return;
      }
      if (!this.playing && !this.paused) {
        this.playPath(path, gen);
      } else {
        if (this.bufferedPath.length > 0) {
          this.removeFile(this.bufferedPath);
        }
        this.bufferedPath = path;
      }
    }).catch((err: Error) => {
      if (gen !== this.generation) {
        return;
      }
      Logger.warn('speech synthesize failed: ' + (err instanceof Error ? err.message : String(err)));
      this.fail('朗读失败：请确认电脑端已登录 DeepSeek 并启用朗读语音');
    });
  }

  private playPath(path: string, gen: number): void {
    if (gen !== this.generation || this.activeId.length === 0) {
      this.removeFile(path);
      return;
    }
    if (this.paused) {
      this.bufferedPath = path;
      return;
    }
    this.openPlayer(path, gen).catch((err: Error) => {
      Logger.warn('speech player open failed: ' + String(err));
      this.removeFile(path);
      this.fail('朗读播放失败');
    });
  }

  private async openPlayer(path: string, gen: number): Promise<void> {
    const file: fileIo.File = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
    const size: number = fileIo.statSync(path).size;
    const player: media.AVPlayer = await media.createAVPlayer();
    if (gen !== this.generation || this.activeId.length === 0) {
      fileIo.closeSync(file);
      await player.release();
      this.removeFile(path);
      return;
    }
    this.player = player;
    this.playerFile = file;
    this.playing = true;
    player.on('stateChange', (state: string) => {
      this.onPlayerState(player, state, gen, path);
    });
    player.fdSrc = { fd: file.fd, offset: 0, length: size };
    // 播第一段时预取下一段，避免逐句之间空白过长
    if (this.segments.length > 0 && this.pendingRequestId.length === 0 && this.bufferedPath.length === 0) {
      this.requestNextSegment(gen);
    }
  }

  private onPlayerState(player: media.AVPlayer, state: string, gen: number, path: string): void {
    if (this.player !== player || gen !== this.generation) {
      return;
    }
    if (state === 'initialized') {
      player.prepare().catch(() => {
      });
    } else if (state === 'prepared') {
      Logger.info('speech player prepared');
      if (!this.paused) {
        player.play().catch(() => {
        });
      }
    } else if (state === 'completed') {
      this.segmentCompleted(player, path, gen);
    } else if (state === 'error') {
      Logger.warn('speech player error state');
      this.removeFile(path);
      this.fail('朗读播放失败');
    }
  }

  private segmentCompleted(player: media.AVPlayer, path: string, gen: number): void {
    if (this.player !== player || gen !== this.generation) {
      return;
    }
    Logger.info('speech segment completed');
    void this.releasePlayer();
    this.removeFile(path);
    this.playing = false;
    if (this.paused) {
      return;
    }
    this.playNext();
  }

  private finish(): void {
    this.activeId = '';
    this.paused = false;
    this.playing = false;
    this.bufferedPath = '';
    this.publish();
  }

  private writeWav(pcmBase64: string): string {
    if (this.context === null) {
      return '';
    }
    try {
      const pcm: Uint8Array = new util.Base64Helper().decodeSync(pcmBase64);
      if (pcm.length === 0) {
        return '';
      }
      const out: Uint8Array = new Uint8Array(44 + pcm.length);
      const view: DataView = new DataView(out.buffer);
      const writeText = (at: number, value: string): void => {
        for (let i = 0; i < value.length; i++) {
          out[at + i] = value.charCodeAt(i);
        }
      };
      writeText(0, 'RIFF');
      view.setUint32(4, out.byteLength - 8, true);
      writeText(8, 'WAVEfmt ');
      view.setUint32(16, 16, true);
      view.setUint16(20, 1, true);
      view.setUint16(22, SPEECH_CHANNELS, true);
      view.setUint32(24, SPEECH_RATE, true);
      view.setUint32(28, SPEECH_RATE * SPEECH_CHANNELS * SPEECH_BITS / 8, true);
      view.setUint16(32, SPEECH_CHANNELS * SPEECH_BITS / 8, true);
      view.setUint16(34, SPEECH_BITS, true);
      writeText(36, 'data');
      view.setUint32(40, pcm.length, true);
      out.set(pcm, 44);
      this.seq += 1;
      const path: string = this.context.cacheDir + '/speech-' + Date.now().toString() + '-' + this.seq.toString() + '.wav';
      const file: fileIo.File = fileIo.openSync(path,
        fileIo.OpenMode.CREATE | fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.TRUNC);
      fileIo.writeSync(file.fd, out.buffer);
      fileIo.closeSync(file);
      this.tempFiles.push(path);
      return path;
    } catch (err) {
      Logger.warn('speech wav write failed: ' + String(err));
      return '';
    }
  }

  private removeFile(path: string): void {
    if (path.length === 0) {
      return;
    }
    try {
      fileIo.unlinkSync(path);
    } catch (ignored) {
    }
  }

  private fail(message: string): void {
    this.toast(message);
    void this.stopInternal(false);
  }

  private toast(message: string): void {
    try {
      promptAction.showToast({ message: message, duration: 2500 });
    } catch (ignored) {
    }
  }
}

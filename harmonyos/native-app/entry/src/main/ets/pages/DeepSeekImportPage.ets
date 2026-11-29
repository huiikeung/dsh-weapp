import { common } from '@kit.AbilityKit';
import { promptAction, uiMaterial } from '@kit.ArkUI';
import { fileIo } from '@kit.CoreFileKit';
import { currentGlassMaterialLevel } from '../common/GlassMaterial';
import {
  DirCrumb, DirEntry, GatewayFrame, GatewayClient, Logger, PickedAttachment, SessionStore, WorkspaceRow, arr, field,
  importDeepSeekArchive, num, pickDocuments, str
} from 'nativecore';
import { HdsNavDestination, ScrollEffectType, hdsMaterial } from '@kit.UIDesignKit';
import { SETTINGS_MAX_WIDTH } from '../common/Responsive';
import { sheetFallbackColor, sheetSystemMaterial } from '../common/SheetMaterial';

/**
 * 导入 DeepSeek 会话记录（实验性，设置页开关控制入口）。
 * 内容与样式对齐 dsh 桌面端的导入弹窗、页面骨架对齐「自动化任务」页：
 *   说明文案 → 导出文件（选择 ZIP）→ 工作区（下拉）→ 取消 / 导入。
 * 导入请求走网关 sessions-import；电脑端网关未实现该接口时只提示失败，不影响连接。
 */
@Component
export struct DeepSeekImportPage {
  @StorageLink('isDark') isDark: boolean = false;
  @StorageLink('connectionState') connection: string = 'disconnected';
  @StorageLink('workspaces') workspaces: WorkspaceRow[] = [];
  @StorageLink('safeTopVp') safeTopStorage: number = 0;
  @Consume('pageStack') pageStack: NavPathStack;

  /** 已选 ZIP 文件名 / uri / 字节数 */
  @State zipName: string = '';
  @State zipUri: string = '';
  @State zipBytes: number = 0;
  /** 目标工作区下标（-1 = 未选） */
  @State workspaceIndex: number = -1;
  @State wsPickerOpen: boolean = false;
  /** 新建工作区（目录选择）半模态 */
  @State addWsOpen: boolean = false;
  @State addWsBusy: boolean = false;
  @State addWsNotice: string = '';
  @StorageLink('dirEntries') dirEntries: DirEntry[] = [];
  @StorageLink('dirCurrent') dirCurrent: string = '';
  @StorageLink('dirCrumbs') dirCrumbs: DirCrumb[] = [];
  @StorageLink('dirHome') dirHome: string = '';
  /** 导入中 */
  @State importing: boolean = false;
  /** 上传进度 0..96，宿主导入阶段停在 96，完成 100 */
  @State importProgress: number = 0;
  @State notice: string = '';

  aboutToAppear(): void {
    // 工作区列表由首页同步进 AppStorage；直接从设置页深链进来时主动拉一次
    if (this.workspaces.length === 0 && this.connection === 'connected') {
      GatewayClient.get().requestWorkspaces().catch((err: Error) => {
        Logger.warn('request workspaces failed: ' + err.message);
      });
    }
  }

  /** 半模态材质：与自动化任务页同一个系统沉浸材质，不支持时退回实色 */
  private sheetMaterial(): uiMaterial.Material | undefined {
    return sheetSystemMaterial(this.isDark);
  }

  private pageBg(): string {
    return this.isDark ? '#000000' : '#F2F2F4';
  }

  private cardBg(): string {
    return this.isDark ? 'rgba(28,28,30,0.72)' : '#FFFFFF';
  }

  private textColor(): string {
    return this.isDark ? '#F1F4FA' : '#101318';
  }

  private subColor(): string {
    return this.isDark ? 'rgba(241,244,250,0.62)' : 'rgba(16,19,24,0.55)';
  }

  private dividerColor(): string {
    return this.isDark ? 'rgba(255,255,255,0.10)' : 'rgba(16,19,24,0.08)';
  }

  private primary(): string {
    return '#2E6BE6';
  }

  private workspace(): WorkspaceRow | undefined {
    if (this.workspaceIndex >= 0 && this.workspaceIndex < this.workspaces.length) {
      return this.workspaces[this.workspaceIndex];
    }
    return undefined;
  }

  private workspaceLabel(): string {
    const ws: WorkspaceRow | undefined = this.workspace();
    if (ws === undefined) {
      return '选择工作区';
    }
    const title: string = ws.title.length > 0 ? ws.title : ws.path;
    return title.length > 0 ? title : '未命名工作区';
  }

  private sizeLabel(): string {
    if (this.zipName.length === 0) {
      return '未选择文件';
    }
    if (this.zipBytes <= 0) {
      return this.zipName;
    }
    const mb: number = this.zipBytes / (1024 * 1024);
    if (mb >= 1) {
      return this.zipName + ' · ' + mb.toFixed(1) + ' MB';
    }
    const kb: number = this.zipBytes / 1024;
    return this.zipName + ' · ' + kb.toFixed(0) + ' KB';
  }

  private toast(message: string): void {
    promptAction.showToast({ message: message, duration: 2500 });
  }

  private chooseFile(): void {
    if (this.importing) {
      return;
    }
    const context: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
    pickDocuments(context, 1).then((picked: PickedAttachment[]) => {
      if (picked.length === 0) {
        return;
      }
      const file: PickedAttachment = picked[0];
      this.zipName = file.name;
      this.zipUri = file.uri;
      this.zipBytes = 0;
      try {
        const info: fileIo.Stat = fileIo.statSync(file.uri);
        this.zipBytes = info.size;
      } catch (err) {
        this.zipBytes = 0;
      }
      if (this.zipName.toLowerCase().endsWith('.zip') === false) {
        this.notice = '请选择 DeepSeek 导出的 ZIP 文件（deepseek_data-*.zip）';
      } else {
        this.notice = '';
      }
    }).catch((err: Error) => {
      this.toast('选择文件失败：' + err.message);
    });
  }

  private cancel(): void {
    if (this.importing) {
      return;
    }
    this.pageStack.pop();
  }

  private doImport(): void {
    if (this.importing) {
      return;
    }
    if (this.zipName.length === 0) {
      this.notice = '请先选择 DeepSeek 导出的 ZIP 文件';
      return;
    }
    const ws: WorkspaceRow | undefined = this.workspace();
    if (ws === undefined) {
      this.notice = '请选择接收这些会话的工作区';
      return;
    }
    if (this.connection !== 'connected') {
      this.notice = '网关未连接，连接后才能导入';
      return;
    }
    const attachment: PickedAttachment = { uri: this.zipUri, name: this.zipName };
    this.importing = true;
    this.importProgress = 0;
    this.notice = '';
    importDeepSeekArchive(GatewayClient.get(), attachment, ws.workspaceId, (percent: number) => {
      this.importProgress = percent;
    }).then((frame: GatewayFrame) => {
      this.importing = false;
      this.importProgress = 100;
      // Host 结果：{ workspaceId, workspacePath, sessionIds, conversationCount, omittedByLimit, skipped }
      const value: Object | undefined = field(frame as Object, 'value');
      const ids: Object[] = value === undefined ? [] : (arr(value, 'sessionIds') ?? []);
      // 导入的会话保留原始时间，不会触发 session/created：主动刷新列表，稍后再补一次
      SessionStore.get().refreshSessionsNow();
      GatewayClient.get().requestWorkspaces().catch(() => { });
      setTimeout(() => {
        SessionStore.get().refreshSessionsNow();
      }, 1200);
      const omitted: number = value === undefined ? 0 : (num(value, 'omittedByLimit') ?? 0);
      const skipped: Object[] = value === undefined ? [] : (arr(value, 'skipped') ?? []);
      let summary: string = ids.length > 0
        ? '已导入 ' + ids.length.toString() + ' 个会话到「' + this.workspaceLabel() + '」'
        : '导入完成，但没有写入新会话';
      if (omitted > 0) {
        summary += '，另有 ' + omitted.toString() + ' 个超出单次上限未导入';
      }
      if (skipped.length > 0) {
        summary += '，' + skipped.length.toString() + ' 个无法解析已跳过';
      }
      this.toast(summary);
      this.pageStack.pop();
    }).catch((err: Error) => {
      this.importing = false;
      const message: string = err.message.length > 0 ? err.message : '未知错误';
      this.notice = '导入失败：' + message;
    });
  }

  @Builder
  infoRow(label: string) {
    Text(label)
      .fontSize(14)
      .fontColor(this.subColor())
      .width(64)
  }

  // ── 新建工作区：浏览电脑端目录 ──
  private browseDirs(path: string): void {
    if (this.connection !== 'connected') {
      this.addWsNotice = '网关未连接';
      return;
    }
    if (!GatewayClient.get().requestDirectories(path)) {
      this.addWsNotice = '读取目录失败，请确认已连接';
      return;
    }
    this.addWsNotice = '';
  }

  private openAddWorkspace(): void {
    this.wsPickerOpen = false;
    this.addWsOpen = true;
    this.addWsBusy = false;
    this.addWsNotice = '';
    const selected: WorkspaceRow | undefined = this.workspace();
    const start: string = selected !== undefined && selected.path.length > 0
      ? selected.path : (this.dirCurrent.length > 0 ? this.dirCurrent : this.dirHome);
    this.browseDirs(start);
  }

  private visibleDirEntries(): DirEntry[] {
    const out: DirEntry[] = [];
    for (const entry of this.dirEntries) {
      if (!entry.isDirectory || entry.hidden) {
        continue;
      }
      out.push(entry);
    }
    out.sort((a: DirEntry, b: DirEntry) => {
      const left: string = a.name.toLowerCase();
      const right: string = b.name.toLowerCase();
      return left < right ? -1 : (left > right ? 1 : 0);
    });
    return out;
  }

  private createWorkspaceHere(): void {
    if (this.addWsBusy || this.dirCurrent.length === 0) {
      return;
    }
    if (!GatewayClient.get().createWorkspace(this.dirCurrent)) {
      this.addWsNotice = '创建失败：网关未连接';
      return;
    }
    this.addWsBusy = true;
    this.addWsNotice = '正在创建…';
    const targetPath: string = this.dirCurrent;
    // Host 回 workspace-create 后 SessionStore 会自动拉一次工作区列表
    setTimeout(() => {
      let found: number = -1;
      for (let i = 0; i < this.workspaces.length; i++) {
        if (this.workspaces[i].path === targetPath) {
          found = i;
          break;
        }
      }
      this.addWsBusy = false;
      if (found >= 0) {
        this.workspaceIndex = found;
        this.addWsOpen = false;
        this.notice = '';
        this.toast('已新建工作区「' + this.workspaceLabel() + '」');
      } else {
        this.addWsNotice = '已提交创建，若列表未更新请重新打开选择器';
      }
    }, 1200);
  }

  /** 工作区选择：底部半模态列表（比 bindMenu 更稳，选中一定回写并关闭） */
  @Builder
  workspacePickerSheet() {
    Column({ space: 0 }) {
      Text('选择工作区')
        .fontSize(17)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.textColor())
        .width('100%')
        .padding({ left: 20, right: 20, top: 18, bottom: 12 })
      if (this.workspaces.length === 0) {
        Text(this.connection === 'connected' ? '正在读取工作区…' : '网关未连接，暂时读不到工作区')
          .fontSize(14)
          .fontColor(this.subColor())
          .width('100%')
          .padding({ left: 20, right: 20, top: 10, bottom: 30 })
      } else {
        List() {
          ForEach(this.workspaces, (ws: WorkspaceRow, index: number) => {
            ListItem() {
              Row({ space: 10 }) {
                Column({ space: 2 }) {
                  Text(ws.title.length > 0 ? ws.title : ws.path)
                    .fontSize(15)
                    .fontColor(this.textColor())
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                  if (ws.path.length > 0) {
                    Text(ws.path)
                      .fontSize(11)
                      .fontColor(this.subColor())
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                  }
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)
                if (this.workspaceIndex === index) {
                  Text('✓')
                    .fontSize(15)
                    .fontColor(this.primary())
                }
              }
              .width('100%')
              .padding({ left: 20, right: 20, top: 12, bottom: 12 })
              .onClick(() => {
                this.workspaceIndex = index;
                this.notice = '';
                this.wsPickerOpen = false;
              })
            }
          }, (ws: WorkspaceRow) => ws.workspaceId)
        }
        .width('100%')
        .layoutWeight(1)
        .scrollBar(BarState.Off)
      }
      Divider().color(this.dividerColor()).strokeWidth(0.6).margin({ left: 20, right: 20 })
      Row({ space: 8 }) {
        Text('＋')
          .fontSize(16)
          .fontColor(this.primary())
        Text('新建工作区…')
          .fontSize(15)
          .fontColor(this.primary())
          .layoutWeight(1)
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 14, bottom: 14 })
      .onClick(() => {
        this.openAddWorkspace();
      })
    }
    .width('100%')
    .height('100%')
    .alignItems(HorizontalAlign.Start)
    // 这里不能铺实色：实色会盖住 bindSheet 的系统沉浸玻璃材质
    .backgroundColor(Color.Transparent)
  }

  /** 新建工作区：电脑端目录浏览 + 在当前目录创建工作区 */
  @Builder
  addWorkspaceSheet() {
    Column({ space: 0 }) {
      Text('新建工作区')
        .fontSize(17)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.textColor())
        .width('100%')
        .padding({ left: 20, right: 20, top: 18, bottom: 8 })
      Text(this.dirCurrent.length > 0 ? this.dirCurrent : '选择电脑端的一个目录')
        .fontSize(12)
        .fontColor(this.subColor())
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')
        .padding({ left: 20, right: 20, bottom: 8 })
      if (this.addWsNotice.length > 0) {
        Text(this.addWsNotice)
          .fontSize(12)
          .fontColor('#D9413A')
          .width('100%')
          .padding({ left: 20, right: 20, bottom: 6 })
      }
      List() {
        ForEach(this.visibleDirEntries(), (entry: DirEntry) => {
          ListItem() {
            Row({ space: 10 }) {
              Text('📁').fontSize(14)
              Text(entry.name)
                .fontSize(15)
                .fontColor(this.textColor())
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .layoutWeight(1)
              Text('›').fontSize(15).fontColor(this.subColor())
            }
            .width('100%')
            .padding({ left: 20, right: 20, top: 12, bottom: 12 })
            .onClick(() => {
              this.browseDirs(entry.path);
            })
          }
        }, (entry: DirEntry) => entry.path)
      }
      .width('100%')
      .layoutWeight(1)
      .scrollBar(BarState.Off)
      Row({ space: 10 }) {
        Button('上一级')
          .buttonStyle(ButtonStyleMode.NORMAL)
          .fontSize(14)
          .fontColor(this.textColor())
          .height(36)
          .backgroundColor(this.isDark ? 'rgba(255,255,255,0.08)' : 'rgba(16,19,24,0.05)')
          .onClick(() => {
            if (this.dirCrumbs.length >= 2) {
              this.browseDirs(this.dirCrumbs[this.dirCrumbs.length - 2].path);
            } else if (this.dirHome.length > 0) {
              this.browseDirs(this.dirHome);
            }
          })
        Blank()
        Button(this.addWsBusy ? '处理中…' : '在此新建工作区')
          .buttonStyle(ButtonStyleMode.NORMAL)
          .fontSize(14)
          .fontColor('#FFFFFF')
          .height(36)
          .backgroundColor(this.primary())
          .enabled(!this.addWsBusy && this.dirCurrent.length > 0)
          .opacity(!this.addWsBusy && this.dirCurrent.length > 0 ? 1 : 0.5)
          .onClick(() => {
            this.createWorkspaceHere();
          })
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 10, bottom: 18 })
    }
    .width('100%')
    .height('100%')
    .alignItems(HorizontalAlign.Start)
    .backgroundColor(Color.Transparent)
  }

  @Builder
  fieldValueButton(text: string, onTap: () => void) {
    Row({ space: 6 }) {
      Text(text)
        .fontSize(14)
        .fontColor(this.textColor())
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
      Text('›')
        .fontSize(15)
        .fontColor(this.subColor())
    }
    .constraintSize({ minWidth: 140, maxWidth: 220 })
    .padding({ left: 12, right: 10, top: 7, bottom: 7 })
    .borderRadius(9)
    .border({ width: 1, color: this.dividerColor() })
    .backgroundColor(this.isDark ? 'rgba(255,255,255,0.05)' : 'rgba(16,19,24,0.03)')
    .onClick(() => {
      onTap();
    })
  }

  build() {
    HdsNavDestination() {
      Column() {
        // 第二个半模态（新建工作区）单独挂隐形锚点：同一节点挂两个 bindSheet 会互相覆盖
        Column()
          .width(1)
          .height(1)
          .opacity(0.01)
          .bindSheet($$this.addWsOpen, this.addWorkspaceSheet(), {
            height: 440,
            dragBar: true,
            showClose: false,
            preferType: SheetType.BOTTOM,
            backgroundColor: this.sheetMaterial() !== undefined ? Color.Transparent : sheetFallbackColor(this.isDark),
            systemMaterial: this.sheetMaterial(),
            onDisappear: () => {
              this.addWsOpen = false;
            }
          })
        Scroll() {
          Column({ space: 12 }) {
            // 说明卡片
            Column({ space: 8 }) {
              Text('导入 DeepSeek 会话记录')
                .fontSize(17)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.textColor())
                .width('100%')
              Text('选择从 DeepSeek 官网导出的 ZIP 文件（deepseek_data-*.zip），以及接收这些会话的工作区。')
                .fontSize(14)
                .lineHeight(21)
                .fontColor(this.subColor())
                .width('100%')
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
            .padding(16)
            .backgroundColor(this.cardBg())
            .border({ width: 1, color: this.dividerColor() })
            .borderRadius(14)

            // 表单卡片
            Column({ space: 0 }) {
              Row() {
                this.infoRow('导出文件')
                Blank()
                // 同样内联读 this.sizeLabel()：选完文件立即显示文件名 + 大小
                Row({ space: 6 }) {
                  Text(this.sizeLabel())
                    .fontSize(14)
                    .fontColor(this.zipName.length > 0 ? this.textColor() : this.subColor())
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .layoutWeight(1)
                  Text('›')
                    .fontSize(15)
                    .fontColor(this.subColor())
                }
                .constraintSize({ minWidth: 140, maxWidth: 220 })
                .padding({ left: 12, right: 10, top: 7, bottom: 7 })
                .borderRadius(9)
                .border({ width: 1, color: this.dividerColor() })
                .backgroundColor(this.isDark ? 'rgba(255,255,255,0.05)' : 'rgba(16,19,24,0.03)')
                .onClick(() => {
                  this.chooseFile();
                })
              }
              .width('100%')
              .padding({ left: 16, right: 16, top: 12, bottom: 12 })
              .alignItems(VerticalAlign.Center)

              Divider().color(this.dividerColor()).strokeWidth(0.6).margin({ left: 16, right: 16 })

              Row() {
                this.infoRow('工作区')
                Blank()
                // 直接内联读 this.workspaceLabel()，选中后这里一定跟着刷新
                Row({ space: 6 }) {
                  Text(this.workspaceLabel())
                    .fontSize(14)
                    .fontColor(this.textColor())
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .layoutWeight(1)
                  Text('›')
                    .fontSize(15)
                    .fontColor(this.subColor())
                }
                .constraintSize({ minWidth: 140, maxWidth: 220 })
                .padding({ left: 12, right: 10, top: 7, bottom: 7 })
                .borderRadius(9)
                .border({ width: 1, color: this.dividerColor() })
                .backgroundColor(this.isDark ? 'rgba(255,255,255,0.05)' : 'rgba(16,19,24,0.03)')
                .onClick(() => {
                  this.wsPickerOpen = true;
                })
              }
              .width('100%')
              .padding({ left: 16, right: 16, top: 12, bottom: 12 })
              .alignItems(VerticalAlign.Center)
            }
            .width('100%')
            .backgroundColor(this.cardBg())
            .border({ width: 1, color: this.dividerColor() })
            .borderRadius(14)
            .clip(true)

            if (this.importing) {
              Column({ space: 6 }) {
                Text(this.importProgress >= 96 ? '电脑端正在导入会话… ' + this.importProgress.toString() + '%'
                  : '正在上传压缩包… ' + this.importProgress.toString() + '%')
                  .fontSize(12)
                  .fontColor(this.subColor())
                  .width('100%')
                Progress({ value: this.importProgress, total: 100, type: ProgressType.Linear })
                  .width('100%')
                  .height(6)
                  .color(this.primary())
              }
              .width('100%')
              .padding({ left: 4, right: 4 })
            }
            if (this.notice.length > 0) {
              Text(this.notice)
                .fontSize(12)
                .lineHeight(18)
                .fontColor('#D9413A')
                .width('100%')
                .padding({ left: 4, right: 4 })
            }
            if (this.connection !== 'connected') {
              Text('网关未连接，连接后才能导入')
                .fontSize(12)
                .fontColor(this.isDark ? '#FFB05C' : '#B26A00')
                .width('100%')
                .padding(10)
                .borderRadius(9)
                .backgroundColor(this.isDark ? 'rgba(255,149,0,0.12)' : 'rgba(255,149,0,0.10)')
            }

            // 底部按钮（右侧）
            Row({ space: 10 }) {
              Blank()
              Button('取消')
                .buttonStyle(ButtonStyleMode.NORMAL)
                .fontSize(15)
                .fontColor(this.textColor())
                .backgroundColor(this.isDark ? 'rgba(255,255,255,0.08)' : 'rgba(16,19,24,0.05)')
                .height(38)
                .padding({ left: 20, right: 20 })
                .onClick(() => {
                  this.cancel();
                })
              Button(this.importing ? '导入中…' : '导入')
                .buttonStyle(ButtonStyleMode.NORMAL)
                .fontSize(15)
                .fontColor('#FFFFFF')
                .backgroundColor(this.importing ? 'rgba(46,107,230,0.55)' : this.primary())
                .height(38)
                .padding({ left: 22, right: 22 })
                .enabled(!this.importing)
                .onClick(() => {
                  this.doImport();
                })
            }
            .width('100%')
            .padding({ top: 4, bottom: 8 })
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
          .padding({ left: 16, right: 16, bottom: 28 })
          .constraintSize({ maxWidth: SETTINGS_MAX_WIDTH })
        }
        .width('100%')
        .layoutWeight(1)
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.None)
        .align(Alignment.Top)
        .padding({ top: (this.safeTopStorage > 0 ? this.safeTopStorage : 38.9) + 68 })
      }
      .width('100%')
      .height('100%')
    }
    .bindSheet($$this.wsPickerOpen, this.workspacePickerSheet(), {
      height: 420,
      dragBar: true,
      showClose: false,
      preferType: SheetType.BOTTOM,
      // 与自动化任务页同一套：系统沉浸材质半模态；不支持时退回实色底
      backgroundColor: this.sheetMaterial() !== undefined ? Color.Transparent : sheetFallbackColor(this.isDark),
      systemMaterial: this.sheetMaterial()
    })
    .titleBar({
      avoidLayoutSafeArea: true,
      content: { title: { mainTitle: '导入会话记录' } },
      style: {
        scrollEffectOpts: {
          enableScrollEffect: true,
          scrollEffectType: ScrollEffectType.GRADIENT_BLUR
        },
        systemMaterialEffect: {
          materialType: hdsMaterial.MaterialType.IMMERSIVE,
          materialLevel: currentGlassMaterialLevel()
        },
        originalStyle: { contentStyle: { titleStyle: { mainTitleColor: $r('sys.color.font_primary') } } },
        scrollEffectStyle: { contentStyle: { titleStyle: { mainTitleColor: $r('sys.color.font_primary') } } }
      }
    })
    .backgroundColor(this.pageBg())
  }
}

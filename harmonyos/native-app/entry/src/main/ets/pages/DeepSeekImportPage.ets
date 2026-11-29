import { common } from '@kit.AbilityKit';
import { display, promptAction, uiMaterial } from '@kit.ArkUI';
import { fileIo } from '@kit.CoreFileKit';
import { currentGlassMaterialLevel } from '../common/GlassMaterial';
import {
  GatewayFrame, GatewayClient, Logger, PickedAttachment, SessionStore, WorkspaceRow, arr, field,
  importDeepSeekArchive, num, pickDocuments, str
} from 'nativecore';
import { HdsNavDestination, ScrollEffectType, hdsMaterial } from '@kit.UIDesignKit';
import { SETTINGS_MAX_WIDTH } from '../common/Responsive';
import { sheetFallbackColor, sheetSystemMaterial } from '../common/SheetMaterial';
import { WorkspaceDirSheet } from '../components/WorkspaceDirSheet';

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
  /** 工作区选择：与首页工作区卡片同一个系统下拉菜单 */
  @State wsMenuOpen: boolean = false;
  /** 添加工作区：与首页同一个底部目录弹窗（内容见 WorkspaceDirSheet） */
  @State addWsOpen: boolean = false;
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

  // ── 添加工作区：首页同款底部目录弹窗（WorkspaceDirSheet 负责全部 UI/交互）──
  private openAddWorkspace(): void {
    this.wsMenuOpen = false;
    this.addWsOpen = true;
  }

  private onWorkspaceCreated(workspacePath: string): void {
    this.addWsOpen = false;
    setTimeout(() => {
      for (let i = 0; i < this.workspaces.length; i++) {
        if (this.workspaces[i].path === workspacePath) {
          this.workspaceIndex = i;
          this.notice = '';
          this.toast('已新建工作区「' + this.workspaceLabel() + '」');
          return;
        }
      }
    }, 800);
  }

  /** 与首页工作区菜单同一套行样式：图标/勾选 + 文案 + 行高 */
  @Builder
  menuRow(icon: Resource, label: string, selected: boolean) {
    Row({ space: this.rpx(24) }) {
      Image(selected ? $r('app.media.check_fill_white') : icon)
        .width(this.rpx(36))
        .height(this.rpx(36))
        .objectFit(ImageFit.Contain)
        .colorFilter(this.iconTint(this.iconColor()))
      Text(label)
        .fontSize(this.rpx(32))
        .fontColor(this.labelColor())
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
    }
    .width(this.rpx(520))
    .height(this.rpx(84))
    .padding({ left: this.rpx(48), right: this.rpx(48) })
  }

  private rpx(value: number): number {
    try {
      const screenW: number = this.getUIContext().px2vp(display.getDefaultDisplaySync().width);
      return value * screenW / 750;
    } catch (err) {
      return value * 0.53;
    }
  }

  private labelColor(): string {
    return this.isDark ? 'rgba(255,255,255,0.92)' : 'rgba(0,0,0,0.90)';
  }

  private iconColor(): string {
    return this.isDark ? '#FFFFFF' : '#000000';
  }

  private iconTint(color: string): number[] {
    const text: string = color.trim();
    let red: number = 255;
    let green: number = 255;
    let blue: number = 255;
    if (text.startsWith('#')) {
      const hex: string = text.substring(1);
      const value: number = parseInt(hex, 16);
      if (hex.length === 8) {
        red = (value >> 16) & 255;
        green = (value >> 8) & 255;
        blue = value & 255;
      } else {
        red = (value >> 16) & 255;
        green = (value >> 8) & 255;
        blue = value & 255;
      }
    }
    return [
      0, 0, 0, 0, red / 255,
      0, 0, 0, 0, green / 255,
      0, 0, 0, 0, blue / 255,
      0, 0, 0, 1, 0
    ];
  }

  /** 工作区选择：与首页工作区卡片走同一个系统菜单 */
  @Builder
  workspaceMenuBuilder() {
    Menu() {
      MenuItemGroup() {
        ForEach(this.workspaces, (ws: WorkspaceRow) => {
          MenuItem(this.menuRow($r('app.media.workspace_folder_white'),
            ws.title.length > 0 ? ws.title : ws.path,
            this.workspace() !== undefined && (this.workspace() as WorkspaceRow).workspaceId === ws.workspaceId))
            .id('import-ws-' + ws.workspaceId)
            .onClick(() => {
              for (let i = 0; i < this.workspaces.length; i++) {
                if (this.workspaces[i].workspaceId === ws.workspaceId) {
                  this.workspaceIndex = i;
                  break;
                }
              }
              this.notice = '';
              this.wsMenuOpen = false;
            })
        }, (ws: WorkspaceRow) => ws.workspaceId)
      }
      MenuItemGroup() {
        MenuItem(this.menuRow($r('app.media.plus_white'), '添加工作区', false))
          .id('import-ws-add')
          .onClick(() => {
            this.openAddWorkspace();
          })
      }
    }
  }

  /** 底部目录弹窗内容：直接复用首页的 WorkspaceDirSheet */
  @Builder
  workspaceDirSheetHost() {
    WorkspaceDirSheet({
      onClose: () => {
        this.addWsOpen = false;
      },
      onCreated: (workspacePath: string) => {
        this.onWorkspaceCreated(workspacePath);
      }
    })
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
        // 添加工作区弹窗锚点：bindSheet 挂在隐形节点上，避免和页面根节点其它浮层互相覆盖
        Column()
          .width(1)
          .height(1)
          .opacity(0.01)
          .bindSheet($$this.addWsOpen, this.workspaceDirSheetHost(), {
            height: '82%',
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
                  this.wsMenuOpen = !this.wsMenuOpen;
                })
                .bindMenu(this.wsMenuOpen, this.workspaceMenuBuilder(), {
                  outlineColor: this.dividerColor(),
                  outlineWidth: 1,
                  onWillDisappear: () => {
                    this.wsMenuOpen = false;
                  },
                  onDisappear: () => {
                    this.wsMenuOpen = false;
                  }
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

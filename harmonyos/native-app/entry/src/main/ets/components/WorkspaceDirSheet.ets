import { display } from '@kit.ArkUI';
import { DirCrumb, DirEntry, GatewayClient, WorkspaceRow } from 'nativecore';

/**
 * 「选择工作区目录」弹窗内容 —— 与首页「添加工作区」底部弹窗完全同一套 UI/交互。
 * 宿主页把它放进自己的 bindSheet 里；关闭 / 创建完成通过 onClose / onCreated 回传。
 */
@Component
export struct WorkspaceDirSheet {
  @StorageLink('isDark') isDark: boolean = false;
  @StorageLink('connectionState') connection: string = 'connected';
  @StorageLink('dirEntries') @Watch('onDirEntriesChanged') dirEntries: DirEntry[] = [];
  @StorageLink('dirCurrent') dirCurrent: string = '';
  @StorageLink('dirCrumbs') dirCrumbs: DirCrumb[] = [];
  @StorageLink('dirHome') dirHome: string = '';
  @StorageLink('workspaces') @Watch('onWorkspacesChanged') workspaces: WorkspaceRow[] = [];
  @State dirLoading: boolean = false;
  @State dirError: string = '';
  @State dirShowHidden: boolean = false;
  @State dirCreatingWs: boolean = false;
  @State dirCreatingDir: boolean = false;
  @State dirNewFolderOpen: boolean = false;
  @State dirNewFolderName: string = '';
  @State dirNewFolderError: string = '';
  @State dirJumpOpen: boolean = false;
  @State dirJumpValue: string = '';
  @State dirJumpError: string = '';
  @State dirLocationsOpen: boolean = false;
  private dirAutoHome: boolean = false;
  onClose: () => void = () => { };
  onCreated: (workspacePath: string) => void = (workspacePath: string) => { };

  aboutToAppear(): void {
    this.openDirSheet();
  }

  private openDirSheet(): void {
    this.dirShowHidden = false;
    this.dirLoading = true;
    this.dirError = '';
    this.dirNewFolderOpen = false;
    this.dirJumpOpen = false;
    this.dirLocationsOpen = false;
    this.dirAutoHome = true;
    this.browseDirs(this.dirHome.length > 0 ? this.dirHome : '');
  }

  private close(): void {
    this.dirNewFolderOpen = false;
    this.dirJumpOpen = false;
    this.dirLocationsOpen = false;
    this.onClose();
  }

  private browseDirs(path: string): void {
    this.dirLoading = true;
    this.dirError = '';
    if (!GatewayClient.get().requestDirectories(path)) {
      this.dirLoading = false;
      this.dirError = '请先连接 flukit Harness';
    }
  }

  private dirVisible(): DirEntry[] {
    const out: DirEntry[] = [];
    for (const entry of this.dirEntries) {
      if (!this.dirShowHidden && entry.hidden) {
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

  private dirHiddenCount(): number {
    let hidden: number = 0;
    for (const entry of this.dirEntries) {
      if (entry.hidden) {
        hidden += 1;
      }
    }
    return hidden;
  }

  private dirParentPath(): string {
    if (this.dirCrumbs.length < 2) {
      return '';
    }
    return this.dirCrumbs[this.dirCrumbs.length - 2].path;
  }

  private dirRootPath(): string {
    return this.dirCrumbs.length > 0 ? this.dirCrumbs[0].path : '';
  }

  private dirCrumbLabel(crumb: DirCrumb): string {
    if (crumb.path === '/') {
      return '电脑';
    }
    if (this.dirHome.length > 0 && crumb.path === this.dirHome) {
      return '主目录';
    }
    return crumb.name.length > 0 ? crumb.name : crumb.path;
  }

  private confirmNewFolder(): void {
    const name: string = this.dirNewFolderName.trim();
    if (name.length === 0) {
      this.dirNewFolderError = '请输入文件夹名称';
      return;
    }
    this.dirNewFolderError = '';
    this.dirNewFolderName = '';
    this.dirNewFolderOpen = false;
    this.dirCreatingDir = true;
    if (!GatewayClient.get().createDirectory(this.dirCurrent, name)) {
      this.dirCreatingDir = false;
      this.dirError = '请先连接 flukit Harness';
    }
  }

  private submitDirJump(): void {
    let value: string = this.dirJumpValue.trim();
    if (value.length === 0) {
      this.dirJumpError = '请输入绝对路径';
      return;
    }
    if (value === '~') {
      value = this.dirHome;
    } else if (value.indexOf('~/') === 0 || value.indexOf('~\\') === 0) {
      value = this.dirHome + value.slice(1);
    }
    const posix: boolean = value.charAt(0) === '/';
    const windows: boolean = /^[A-Za-z]:[\\/]/.test(value);
    if (!posix && !windows) {
      this.dirJumpError = '请输入以 / 或盘符开头的绝对路径';
      return;
    }
    this.dirJumpError = '';
    this.dirJumpOpen = false;
    this.browseDirs(value);
  }

  private createWorkspaceHere(): void {
    if (this.dirCurrent.length === 0 || this.dirCreatingWs) {
      return;
    }
    this.dirCreatingWs = true;
    if (!GatewayClient.get().createWorkspace(this.dirCurrent)) {
      this.dirCreatingWs = false;
      this.dirError = '请先连接 flukit Harness';
      return;
    }
    setTimeout(() => {
      if (this.dirCreatingWs) {
        this.dirCreatingWs = false;
        this.close();
      }
    }, 4000);
  }

  onDirEntriesChanged(): void {
    this.dirLoading = false;
    this.dirCreatingDir = false;
    if (this.dirAutoHome) {
      this.dirAutoHome = false;
      if (this.dirHome.length > 0 && this.dirCurrent !== this.dirHome && this.dirCrumbs.length <= 1) {
        this.browseDirs(this.dirHome);
      }
    }
  }

  onWorkspacesChanged(): void {
    if (!this.dirCreatingWs) {
      return;
    }
    this.dirCreatingWs = false;
    const created: string = this.dirCurrent;
    this.close();
    this.onCreated(created);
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
    // 鸿蒙主文字：黑/白 90%
    return this.isDark ? 'rgba(255,255,255,0.92)' : 'rgba(0,0,0,0.90)';
  }
  private secondaryLabel(): string {
    // 鸿蒙次要文字：黑/白 60%
    return this.isDark ? 'rgba(255,255,255,0.60)' : 'rgba(0,0,0,0.55)';
  }
  private iconColor(): string {
    return this.isDark ? '#FFFFFF' : '#000000';
  }
  private iconColorSecondary(): string {
    return this.isDark ? '#A0A0A8' : '#8A8A8E';
  }
  private iconTint(color: string): number[] {
    const text: string = color.trim();
    let alpha: number = 1;
    let red: number = 255;
    let green: number = 255;
    let blue: number = 255;
    if (text.startsWith('#')) {
      const hex: string = text.substring(1);
      const value: number = parseInt(hex, 16);
      if (hex.length === 8) {
        alpha = ((value >>> 24) & 255) / 255;
        red = (value >> 16) & 255;
        green = (value >> 8) & 255;
        blue = value & 255;
      } else {
        red = (value >> 16) & 255;
        green = (value >> 8) & 255;
        blue = value & 255;
      }
    } else if (text.startsWith('rgb')) {
      const inner: string = text.substring(text.indexOf('(') + 1, text.lastIndexOf(')'));
      const parts: string[] = inner.split(',');
      if (parts.length >= 3) {
        red = Math.round(parseFloat(parts[0].trim()));
        green = Math.round(parseFloat(parts[1].trim()));
        blue = Math.round(parseFloat(parts[2].trim()));
        if (parts.length >= 4) {
          alpha = parseFloat(parts[3].trim());
        }
      }
    }
    // 注意：颜色矩阵的偏移列是 0~1 归一化值（不是 0~255），否则会被截断成白色
    return [
      0, 0, 0, 0, red / 255,
      0, 0, 0, 0, green / 255,
      0, 0, 0, 0, blue / 255,
      0, 0, 0, alpha, 0
    ];
  }

  build() {
    this.dirSheetContent()
  }

  /** 添加工作区（系统半模态 bindSheet + ImmersiveMaterial，与「切换主机」同款） */
  @Builder
  dirSheetContent() {
    Stack({ alignContent: Alignment.TopStart }) {
      Column({ space: 0 }) {
        // 抓手（对齐 .dir-sheet-handle：76rpx × 10rpx）
        Column() {
          Column()
            .width(38)
            .height(5)
            .borderRadius(999)
            .backgroundColor(this.isDark ? 'rgba(255,255,255,0.24)' : 'rgba(0,0,0,0.20)')
        }
        .width('100%')
        .height(17)
        .justifyContent(FlexAlign.Center)

        // 头部：新建文件夹（左） / 选择工作区目录（居中） / 取消（右）
        Stack({ alignContent: Alignment.Center }) {
          Text('选择工作区目录')
            .fontSize(17)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.labelColor())
          Row() {
            Row() {
              Image($r('app.media.plus_white'))
                .width(19)
                .height(19)
                .objectFit(ImageFit.Contain)
                .colorFilter(this.iconTint(this.iconColor()))
            }
            .width(36)
            .height(36)
            .borderRadius(18)
            .justifyContent(FlexAlign.Center)
            .backgroundColor(this.isDark ? 'rgba(255,255,255,0.08)' : 'rgba(255,255,255,0.55)')
            .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.14)' : 'rgba(255,255,255,0.85)' })
            .onClick(() => {
              this.dirNewFolderName = '';
              this.dirNewFolderError = '';
              this.dirNewFolderOpen = true;
            })
            Blank()
            Text('取消')
              .fontSize(14)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.labelColor())
              .height(36)
              .padding({ left: 15, right: 15 })
              .borderRadius(999)
              .backgroundColor(this.isDark ? 'rgba(255,255,255,0.08)' : 'rgba(255,255,255,0.55)')
              .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.14)' : 'rgba(255,255,255,0.85)' })
              .onClick(() => {
                this.close();
              })
          }
          .width('100%')
          .height(66)
          .padding({ left: 16, right: 16 })
          .alignItems(VerticalAlign.Center)
        }
        .width('100%')
        .height(66)

        // 位置 + 面包屑 + 编辑路径（对齐 .dir-loc-row）
        Row({ space: 6 }) {
          Row({ space: 4 }) {
            Image($r('app.media.server_white'))
              .width(14)
              .height(14)
              .objectFit(ImageFit.Contain)
              .colorFilter(this.iconTint(this.iconColor()))
            Text('位置')
              .fontSize(12)
              .fontColor(this.labelColor())
          }
          .height(30)
          .padding({ left: 10, right: 10 })
          .borderRadius(999)
          .backgroundColor(this.isDark ? 'rgba(255,255,255,0.08)' : 'rgba(255,255,255,0.55)')
          .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.14)' : 'rgba(255,255,255,0.85)' })
          .onClick(() => {
            this.dirLocationsOpen = true;
          })
          Scroll() {
            Row() {
              ForEach(this.dirCrumbs, (crumb: DirCrumb, index: number) => {
                Row() {
                  if (index > 0) {
                    Text('›')
                      .fontSize(12)
                      .fontColor(this.secondaryLabel())
                      .padding({ left: 2, right: 2 })
                  }
                  Text(this.dirCrumbLabel(crumb))
                    .fontSize(12)
                    .fontColor(index === this.dirCrumbs.length - 1 ? this.labelColor() : this.secondaryLabel())
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .constraintSize({ maxWidth: 130 })
                    .height(26)
                    .padding({ left: 6, right: 6 })
                    .borderRadius(7)
                    .backgroundColor(index === this.dirCrumbs.length - 1 ? (this.isDark ? 'rgba(255,255,255,0.10)' : 'rgba(0,0,0,0.06)') : 'rgba(0,0,0,0)')
                    .onClick(() => {
                      if (index !== this.dirCrumbs.length - 1) {
                        this.browseDirs(crumb.path);
                      }
                    })
                }
              }, (crumb: DirCrumb) => crumb.path)
            }
            .height(30)
            .padding({ left: 2, right: 2 })
            .alignItems(VerticalAlign.Center)
            // 路径短时也保持左对齐（Scroll 子内容默认会居中）
            .constraintSize({ minWidth: '100%' })
          }
          .layoutWeight(1)
          .height(30)
          .scrollable(ScrollDirection.Horizontal)
          .scrollBar(BarState.Off)
          .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
          Row() {
            Image($r('app.media.pencil_edit_white'))
              .width(14)
              .height(14)
              .objectFit(ImageFit.Contain)
              .fillColor(this.iconColor())
          }
          .width(30)
          .height(30)
          .borderRadius(15)
          .justifyContent(FlexAlign.Center)
          .backgroundColor(this.isDark ? 'rgba(255,255,255,0.08)' : 'rgba(255,255,255,0.55)')
          .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.14)' : 'rgba(255,255,255,0.85)' })
          .onClick(() => {
            this.dirJumpValue = this.dirCurrent;
            this.dirJumpError = '';
            this.dirJumpOpen = true;
          })
        }
        .width('100%')
        .padding({ left: 16, right: 16 })
        .alignItems(VerticalAlign.Center)

        // 显示隐藏文件（对齐 .dir-filter-row）
        Row() {
          Row({ space: 4 }) {
            Text('显示隐藏文件')
              .fontSize(11)
              .fontColor(this.dirShowHidden ? this.labelColor() : this.secondaryLabel())
            if (!this.dirShowHidden && this.dirHiddenCount() > 0) {
              Text(this.dirHiddenCount().toString())
                .fontSize(10)
                .fontColor(this.secondaryLabel())
                .padding({ left: 4, right: 4 })
                .borderRadius(999)
                .backgroundColor(this.isDark ? 'rgba(255,255,255,0.10)' : 'rgba(0,0,0,0.06)')
            }
          }
          .height(24)
          .padding({ left: 8, right: 8 })
          .borderRadius(999)
          .backgroundColor(this.dirShowHidden ? (this.isDark ? 'rgba(255,255,255,0.12)' : 'rgba(0,0,0,0.08)') : (this.isDark ? 'rgba(255,255,255,0.04)' : 'rgba(255,255,255,0.40)'))
          .onClick(() => {
            this.dirShowHidden = !this.dirShowHidden;
          })
        }
        .width('100%')
        .justifyContent(FlexAlign.End)
        .padding({ left: 16, right: 16 })
        .margin({ top: 6 })

        // 目录列表（对齐 .dir-body / .dir-list-card）
        Scroll() {
          Column() {
            Column() {
            if (this.dirLoading) {
              Row({ space: 10 }) {
                LoadingProgress()
                  .width(20)
                  .height(20)
                  .color(this.iconColor())
                Text('正在读取远程目录…')
                  .fontSize(15)
                  .fontColor(this.secondaryLabel())
              }
              .width('100%')
              .justifyContent(FlexAlign.Center)
              .padding({ top: 40, bottom: 40 })
            } else if (this.dirError.length > 0) {
              Text(this.dirError)
                .fontSize(13)
                .fontColor('#FF8A8A')
                .width('100%')
                .padding({ top: 30, bottom: 30 })
                .textAlign(TextAlign.Center)
            } else {
              if (this.dirParentPath().length > 0) {
                this.dirEntryRow('..', '返回上一级', false, this.dirParentPath())
                if (this.dirVisible().length > 0) {
                  this.dirDividerRow()
                }
              }
              ForEach(this.dirVisible(), (entry: DirEntry, index: number) => {
                this.dirEntryRow(entry.name, entry.hidden ? '隐藏目录' : '', entry.hidden, entry.path)
                if (index < this.dirVisible().length - 1) {
                  this.dirDividerRow()
                }
              }, (entry: DirEntry) => entry.path)
              if (this.dirVisible().length === 0) {
                Text(this.dirEntries.length > 0 ? '没有可显示的目录，打开“显示隐藏文件”查看' : '此目录为空')
                  .fontSize(13)
                  .fontColor(this.secondaryLabel())
                  .lineHeight(20)
                  .width('100%')
                  .textAlign(TextAlign.Center)
                  .padding({ top: 32, bottom: 32 })
              }
            }
          }
          .width('100%')
          .padding({ left: 8, right: 8, top: 5, bottom: 5 })
          .backgroundColor(this.isDark ? 'rgba(255,255,255,0.06)' : 'rgba(255,255,255,0.45)')
          .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.10)' : 'rgba(255,255,255,0.80)' })
            .borderRadius(16)
            .margin({ top: 10, bottom: 4 })
            }
            .width('100%')
            // 内容不足一屏时也靠上，不垂直居中
            .constraintSize({ minHeight: '100%' })
            .justifyContent(FlexAlign.Start)
            .padding({ left: 12, right: 12 })
        }
        .layoutWeight(1)
        .width('100%')
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })

        // 底部：当前路径 + 在当前目录创建工作区（对齐 .dir-create-bar）
        Column() {
          Text(this.dirCurrent.length > 0 ? this.dirCurrent : '选择要添加为工作区的目录')
            .fontSize(12)
            .fontColor(this.secondaryLabel())
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
            .textAlign(TextAlign.Center)
            .margin({ bottom: 8 })
          Row({ space: 6 }) {
            if (this.dirCreatingWs) {
              LoadingProgress()
                .width(15)
                .height(15)
                .color(this.iconColor())
            } else {
              Image($r('app.media.plus_white'))
                .width(15)
                .height(15)
                .objectFit(ImageFit.Contain)
                .colorFilter(this.iconTint(this.iconColor()))
            }
            Text(this.dirCreatingWs ? '正在创建…' : '在当前目录创建工作区')
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.labelColor())
          }
          .width('100%')
          .height(42)
          .justifyContent(FlexAlign.Center)
          .borderRadius(14)
          .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.30)' : 'rgba(0,0,0,0.18)' })
          .backgroundColor('rgba(0,0,0,0)')
          .enabled(this.dirCurrent.length > 0 && !this.dirCreatingWs && !this.dirLoading)
          .opacity(this.dirCurrent.length > 0 && !this.dirCreatingWs && !this.dirLoading ? 1 : 0.45)
          .onClick(() => {
            this.createWorkspaceHere();
          })
          if (this.dirCreatingDir) {
            Row({ space: 7 }) {
              LoadingProgress()
                .width(12)
                .height(12)
                .color(this.iconColor())
              Text('正在创建文件夹…')
                .fontSize(12)
                .fontColor(this.secondaryLabel())
            }
            .width('100%')
            .justifyContent(FlexAlign.Center)
            .margin({ top: 8 })
          }
        }
        .width('100%')
        .padding({ left: 20, right: 20, top: 9 })
        .alignItems(HorizontalAlign.Center)
      }
      .width('100%')
      .height('100%')
      .padding({ bottom: 8 })
      // 角标弹窗放在弹层内部，避免被半模态层级遮挡
      if (this.dirNewFolderOpen) {
        this.dirNewFolderPrompt()
      }
      if (this.dirJumpOpen) {
        this.dirJumpPrompt()
      }
      if (this.dirLocationsOpen) {
        this.dirLocationsPrompt()
      }
    }
    .width('100%')
    .height('100%')
  }

  /** 目录行（对齐小程序 .dir-row） */
  @Builder
  dirEntryRow(name: string, sub: string, hidden: boolean, path: string) {
    Row() {
      Row() {
        Image($r('app.media.workspace_folder_white'))
          .width(21)
          .height(21)
          .objectFit(ImageFit.Contain)
          .colorFilter(this.iconTint(this.iconColor()))
          .opacity(hidden ? 0.86 : 1)
      }
      .width(29)
      .justifyContent(FlexAlign.Center)
      Column() {
        Text(name)
          .fontSize(16)
          .fontColor(this.labelColor())
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
        if (sub.length > 0) {
          Text(sub)
            .fontSize(12)
            .fontColor(this.secondaryLabel())
            .maxLines(1)
            .margin({ top: 1 })
            .width('100%')
        }
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      .margin({ left: 6 })
      Image($r('app.media.ic_dir_chevron_mist'))
        .width(16)
        .height(16)
        .colorFilter(this.iconTint(this.iconColorSecondary()))
        .opacity(0.92)
    }
    .width('100%')
    .padding({ top: 11, bottom: 11, left: 8, right: 8 })
    .borderRadius(10)
    .onClick(() => {
      if (this.dirLoading || path.length === 0) {
        return;
      }
      this.browseDirs(path);
    })
  }

  /** 目录分隔线（对齐小程序 .dir-divider） */
  @Builder
  dirDividerRow() {
    Row() {
      Row()
        .width('100%')
        .height(0.5)
        .backgroundColor(this.isDark ? 'rgba(255,255,255,0.08)' : 'rgba(0,0,0,0.06)')
    }
    .width('100%')
    .padding({ left: 54 })
  }

  /** 新建文件夹弹窗（对齐小程序 .dir-prompt-sheet） */
  @Builder
  dirNewFolderPrompt() {
    Stack({ alignContent: Alignment.Center }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('rgba(0,0,0,0.45)')
        .onClick(() => {
          this.dirNewFolderOpen = false;
        })
      Column() {
        Text('新建文件夹')
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.labelColor())
          .width('100%')
        Text('将在当前目录中创建一个新的子文件夹。')
          .fontSize(12)
          .fontColor(this.secondaryLabel())
          .lineHeight(18)
          .width('100%')
          .margin({ top: 5 })
        TextInput({ text: this.dirNewFolderName, placeholder: '文件夹名称' })
          .caretStyle({ width: 1 })
          .height(42)
          .margin({ top: 13 })
          .padding({ left: 12, right: 12 })
          .borderRadius(9)
          .backgroundColor(this.isDark ? 'rgba(255,255,255,0.10)' : 'rgba(0,0,0,0.06)')
          .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.18)' : 'rgba(255,255,255,0.85)' })
          .fontSize(14)
          .fontColor(this.labelColor())
          .placeholderColor(this.secondaryLabel())
          .onChange((value: string) => {
            this.dirNewFolderName = value;
            this.dirNewFolderError = '';
          })
        if (this.dirNewFolderError.length > 0) {
          Text(this.dirNewFolderError)
            .fontSize(12)
            .fontColor('#FF8A8A')
            .width('100%')
            .margin({ top: 6 })
        }
        Row({ space: 10 }) {
          Button('取消')
            .layoutWeight(1)
            .height(42)
            .fontSize(14)
            .fontColor(this.labelColor())
            .backgroundColor(this.isDark ? 'rgba(255,255,255,0.08)' : 'rgba(255,255,255,0.55)')
            .borderRadius(9)
            .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.16)' : 'rgba(255,255,255,0.85)' })
            .onClick(() => {
              this.dirNewFolderOpen = false;
            })
          Button(this.dirCreatingDir ? '正在创建…' : '创建')
            .layoutWeight(1)
            .height(42)
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.labelColor())
            .backgroundColor('rgba(0,0,0,0)')
            .borderRadius(9)
            .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.30)' : 'rgba(0,0,0,0.18)' })
            .enabled(!this.dirCreatingDir)
            .opacity(this.dirCreatingDir ? 0.7 : 1)
            .onClick(() => {
              this.confirmNewFolder();
            })
        }
        .width('100%')
        .margin({ top: 14 })
      }
      .width(310)
      .padding({ left: 18, right: 18, top: 20, bottom: 14 })
      .borderRadius(16)
      // 玻璃材质对齐会话设置弹窗：半透明底 + 亮边 + 背景模糊
      .backgroundColor(this.isDark ? 'rgba(30,33,40,0.72)' : 'rgba(255,255,255,0.90)')
      .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.22)' : 'rgba(255,255,255,0.85)' })
      .backdropBlur(16)
      .shadow({ radius: 24, color: 'rgba(3,14,30,0.26)', offsetY: 6 })
    }
    .width('100%')
    .height('100%')
  }

  /** 编辑路径弹窗（对齐小程序 .dir-prompt-sheet） */
  @Builder
  dirJumpPrompt() {
    Stack({ alignContent: Alignment.Center }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('rgba(0,0,0,0.45)')
        .onClick(() => {
          this.dirJumpOpen = false;
        })
      Column() {
        Text('编辑路径')
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.labelColor())
          .width('100%')
        Text('输入绝对路径，例如 /Users/… 或 D:/…')
          .fontSize(12)
          .fontColor(this.secondaryLabel())
          .lineHeight(18)
          .width('100%')
          .margin({ top: 5 })
        TextInput({ text: this.dirJumpValue, placeholder: '输入绝对路径' })
          .caretStyle({ width: 1 })
          .height(42)
          .margin({ top: 13 })
          .padding({ left: 12, right: 12 })
          .borderRadius(9)
          .backgroundColor(this.isDark ? 'rgba(255,255,255,0.10)' : 'rgba(0,0,0,0.06)')
          .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.18)' : 'rgba(255,255,255,0.85)' })
          .fontSize(14)
          .fontColor(this.labelColor())
          .placeholderColor(this.secondaryLabel())
          .onChange((value: string) => {
            this.dirJumpValue = value;
            this.dirJumpError = '';
          })
        if (this.dirJumpError.length > 0) {
          Text(this.dirJumpError)
            .fontSize(12)
            .fontColor('#FF8A8A')
            .width('100%')
            .margin({ top: 6 })
        }
        Row({ space: 10 }) {
          Button('取消')
            .layoutWeight(1)
            .height(42)
            .fontSize(14)
            .fontColor(this.labelColor())
            .backgroundColor(this.isDark ? 'rgba(255,255,255,0.08)' : 'rgba(255,255,255,0.55)')
            .borderRadius(9)
            .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.16)' : 'rgba(255,255,255,0.85)' })
            .onClick(() => {
              this.dirJumpOpen = false;
            })
          Button('前往')
            .layoutWeight(1)
            .height(42)
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.labelColor())
            .backgroundColor('rgba(0,0,0,0)')
            .borderRadius(9)
            .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.30)' : 'rgba(0,0,0,0.18)' })
            .onClick(() => {
              this.submitDirJump();
            })
        }
        .width('100%')
        .margin({ top: 14 })
      }
      .width(310)
      .padding({ left: 18, right: 18, top: 20, bottom: 14 })
      .borderRadius(16)
      // 玻璃材质对齐会话设置弹窗：半透明底 + 亮边 + 背景模糊
      .backgroundColor(this.isDark ? 'rgba(30,33,40,0.72)' : 'rgba(255,255,255,0.90)')
      .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.22)' : 'rgba(255,255,255,0.85)' })
      .backdropBlur(16)
      .shadow({ radius: 24, color: 'rgba(3,14,30,0.26)', offsetY: 6 })
    }
    .width('100%')
    .height('100%')
  }

  /** 位置面板：电脑 / 主目录（对齐小程序 .dir-prompt-sheet 位置） */
  @Builder
  dirLocationsPrompt() {
    Stack({ alignContent: Alignment.Center }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('rgba(0,0,0,0.45)')
        .onClick(() => {
          this.dirLocationsOpen = false;
        })
      Column() {
        Text('位置')
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.labelColor())
          .width('100%')
        Scroll() {
          Column() {
            if (this.dirRootPath().length > 0) {
              Row({ space: 10 }) {
                Image($r('app.media.server_white'))
                  .width(18)
                  .height(18)
                  .objectFit(ImageFit.Contain)
                Column() {
                  Text('电脑')
                    .fontSize(14)
                    .fontColor('#F1F4FA')
                    .width('100%')
                  Text(this.dirRootPath())
                    .fontSize(11)
                    .fontColor('rgba(241,244,250,0.40)')
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .width('100%')
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)
              }
              .width('100%')
              .padding({ top: 10, bottom: 10, left: 6, right: 6 })
              .borderRadius(10)
              .onClick(() => {
                this.dirLocationsOpen = false;
                this.browseDirs(this.dirRootPath());
              })
            }
            if (this.dirHome.length > 0) {
              Row({ space: 10 }) {
                Image($r('app.media.workspace_folder_white'))
                  .width(18)
                  .height(18)
                  .objectFit(ImageFit.Contain)
                Column() {
                  Text('主目录')
                    .fontSize(14)
                    .fontColor('#F1F4FA')
                    .width('100%')
                  Text(this.dirHome)
                    .fontSize(11)
                    .fontColor('rgba(241,244,250,0.40)')
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .width('100%')
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)
              }
              .width('100%')
              .padding({ top: 10, bottom: 10, left: 6, right: 6 })
              .borderRadius(10)
              .onClick(() => {
                this.dirLocationsOpen = false;
                this.browseDirs(this.dirHome);
              })
            }
          }
          .width('100%')
          .margin({ top: 8 })
        }
        .constraintSize({ maxHeight: 320 })
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
        Row({ space: 10 }) {
          Button('取消')
            .layoutWeight(1)
            .height(42)
            .fontSize(14)
            .fontColor(this.labelColor())
            .backgroundColor(this.isDark ? 'rgba(255,255,255,0.08)' : 'rgba(255,255,255,0.55)')
            .borderRadius(9)
            .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.16)' : 'rgba(255,255,255,0.85)' })
            .onClick(() => {
              this.dirLocationsOpen = false;
            })
        }
        .width('100%')
        .margin({ top: 14 })
      }
      .width(310)
      .padding({ left: 18, right: 18, top: 20, bottom: 14 })
      .borderRadius(16)
      // 玻璃材质对齐会话设置弹窗：半透明底 + 亮边 + 背景模糊
      .backgroundColor(this.isDark ? 'rgba(30,33,40,0.72)' : 'rgba(255,255,255,0.90)')
      .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.22)' : 'rgba(255,255,255,0.85)' })
      .backdropBlur(16)
      .shadow({ radius: 24, color: 'rgba(3,14,30,0.26)', offsetY: 6 })
    }
    .width('100%')
    .height('100%')
  }
}

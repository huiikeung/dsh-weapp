/**
 * 查找 Bot（对齐 iOS BotManagementView 的「查找 Bot」页）：
 * 搜索名称/角色 → 点行直接打开该 Bot 的聊天。
 * 从侧边栏隐藏的 Bot 也能在这里找到，点开前先 set-flags 恢复侧边栏入口；
 * 主机不可写时隐藏 Bot 不可点（恢复不了）。
 */
import { BotChat, BotSnapshot, BotStore, emptyBotSnapshot } from 'nativecore';

function ink(dark: boolean): string {
  return dark ? '#F2EEF6' : '#252332';
}

function secondary(dark: boolean): string {
  return dark ? '#D8D2E1' : '#5C536C';
}

function canvas(dark: boolean): string {
  return dark ? '#17161F' : '#F4F1FA';
}

function card(dark: boolean): string {
  return dark ? '#292733' : '#FFFFFF';
}

function line(dark: boolean): string {
  return dark ? '#484354' : '#DAD6E3';
}

function lavenderSoft(dark: boolean): string {
  return dark ? '#333044' : '#ECE7F7';
}

function purple(dark: boolean): string {
  return dark ? '#C8B5E8' : '#7760B4';
}

@Component
export struct BotFindPage {
  @Consume('pageStack') pageStack: NavPathStack;
  @StorageLink('isDark') isDark: boolean = false;
  @StorageLink('safeTopVp') safeTop: number = 0;
  @StorageLink('safeBottomVp') safeBottom: number = 0;
  @StorageLink('botState') state: BotSnapshot = emptyBotSnapshot();
  @State search: string = '';

  private topInset(): number {
    return this.safeTop > 0 ? this.safeTop : 38.9;
  }

  /** 候选：非群聊的 Bot（含已隐藏），按名称/角色过滤 */
  private candidates(): BotChat[] {
    const query: string = this.search.trim().toLowerCase();
    const out: BotChat[] = [];
    for (const chat of this.state.chats) {
      if (chat.room) {
        continue;
      }
      if (query.length > 0 && chat.name.toLowerCase().indexOf(query) < 0
        && chat.role.toLowerCase().indexOf(query) < 0) {
        continue;
      }
      out.push(chat);
    }
    return out;
  }

  private hasImage(chat: BotChat): boolean {
    const image: string | undefined = chat.image;
    return image !== undefined && image.length > 0;
  }

  private isMainBot(chat: BotChat): boolean {
    if (chat.id === (this.state.mainBotId ?? '')) {
      return true;
    }
    return this.state.mainBotIds.indexOf(chat.id) >= 0;
  }

  /** 隐藏 Bot 在主机不可写时无法恢复入口，直接禁用 */
  private rowDisabled(chat: BotChat): boolean {
    return chat.hidden && !this.state.writable;
  }

  private openChat(chat: BotChat): void {
    if (this.rowDisabled(chat)) {
      return;
    }
    if (chat.hidden) {
      BotStore.get().restoreHiddenBot(chat.id);
    }
    BotStore.get().selectChat(chat.id);
    // 直接替换当前页：先 pop 再 push 在系统菜单关闭的同帧里会丢目标页，停在首页
    this.pageStack.replacePathByName('bot-chat', chat.id);
  }

  @Builder
  header() {
    Row({ space: 10 }) {
      Button({ type: ButtonType.Circle }) {
        Text('‹')
          .fontSize(24)
          .fontColor(ink(this.isDark))
          .offset({ y: -1 })
      }
      .width(36)
      .height(36)
      .backgroundColor(card(this.isDark))
      .shadow({ radius: 8, color: this.isDark ? 'rgba(0,0,0,0.4)' : 'rgba(37,35,50,0.10)', offsetX: 0, offsetY: 3 })
      .onClick(() => {
        this.pageStack.pop();
      })
      Text('查找 Bot')
        .fontSize(17)
        .fontWeight(FontWeight.Medium)
        .fontColor(ink(this.isDark))
        .layoutWeight(1)
    }
    .width('100%')
    .padding({ left: 14, right: 16, top: this.topInset() + 6, bottom: 8 })
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  searchField() {
    Row({ space: 8 }) {
      // 与首页搜索条同一枚细线放大镜（深色用白色变体）
      Image(this.isDark ? $r('app.media.search_white_thin') : $r('app.media.search_ink_thin'))
        .width(20)
        .height(20)
        .objectFit(ImageFit.Contain)
        .opacity(0.68)
      TextInput({ text: this.search, placeholder: '搜索名称或角色' })
        .fontSize(15)
        .fontColor(ink(this.isDark))
        .placeholderColor(secondary(this.isDark))
        .backgroundColor(Color.Transparent)
        .padding({ left: 0, right: 0 })
        .layoutWeight(1)
        .height(42)
        .onChange((value: string) => {
          this.search = value;
        })
    }
    .width('100%')
    .padding({ left: 14, right: 10 })
    .backgroundColor(card(this.isDark))
    .borderRadius(13)
    .border({ width: 0.8, color: line(this.isDark) })
  }

  @Builder
  botRow(chat: BotChat) {
    Row({ space: 10 }) {
      Stack({ alignContent: Alignment.Center }) {
        if (this.hasImage(chat)) {
          Image(chat.image)
            .width(36)
            .height(36)
            .objectFit(ImageFit.Cover)
            .draggable(false)
        } else if (this.isMainBot(chat)) {
          Image($r('app.media.dsh_whale'))
            .width(36 * 0.82)
            .height(36 * 0.82)
            .objectFit(ImageFit.Contain)
        } else {
          Text(chat.name.length > 0 ? chat.name.substring(0, 1) : 'B')
            .fontSize(36 * 0.56)
            .fontWeight(FontWeight.Bold)
            .fontColor('#2E6BE6')
        }
      }
      .width(36)
      .height(36)
      .borderRadius(12)
      .clip(true)

      Column({ space: 2 }) {
        Row({ space: 6 }) {
          Text(chat.name)
            .fontSize(16)
            .fontColor(ink(this.isDark))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          if (chat.hidden) {
            Text('已隐藏')
              .fontSize(10)
              .fontColor(secondary(this.isDark))
          }
        }
        .width('100%')
        Text(chat.role.length > 0 ? chat.role : 'Bot')
          .fontSize(12.5)
          .fontColor(secondary(this.isDark))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      Text('›')
        .fontSize(16)
        .fontColor(secondary(this.isDark))
        .opacity(0.7)
    }
    .width('100%')
    .constraintSize({ minHeight: 60 })
    .padding({ left: 14, right: 14, top: 10, bottom: 10 })
    .opacity(this.rowDisabled(chat) ? 0.45 : 1)
    .onClick(() => {
      this.openChat(chat);
    })
  }

  build() {
    NavDestination() {
      Column() {
        this.header()

        Scroll() {
          Column({ space: 12 }) {
            this.searchField()

            Column() {
              if (this.candidates().length === 0) {
                Text(this.search.trim().length > 0 ? '没有找到相关 Bot' : '还没有可查找的 Bot')
                  .fontSize(13)
                  .fontColor(secondary(this.isDark))
                  .width('100%')
                  .textAlign(TextAlign.Center)
                  .padding(24)
              } else {
                ForEach(this.candidates(), (chat: BotChat, index: number) => {
                  Column() {
                    this.botRow(chat)
                    if (index !== this.candidates().length - 1) {
                      Column()
                        .width('100%')
                        .height(0.6)
                        .backgroundColor(line(this.isDark))
                        .opacity(0.45)
                        .margin({ left: 60 })
                    }
                  }
                  .width('100%')
                }, (chat: BotChat) => chat.id + ':' + (chat.hidden ? '1' : '0'))
              }
            }
            .width('100%')
            .borderRadius(20)
            .backgroundColor(card(this.isDark))
            .border({ width: 0.8, color: this.isDark ? '#777184' : Color.Transparent })
            .clip(true)

            Text('可选择已从侧边栏隐藏的 Bot。')
              .fontSize(12)
              .fontColor(secondary(this.isDark))
              .width('100%')
              .padding({ left: 4, bottom: 12 + this.safeBottom })

            Row().width('100%').height(12)
          }
          .width('100%')
          .padding({ left: 20, right: 20, top: 8 })
          .alignItems(HorizontalAlign.Start)
        }
        .layoutWeight(1)
        .width('100%')
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
        .align(Alignment.Top)
      }
      .width('100%')
      .height('100%')
      .backgroundColor(canvas(this.isDark))
    }
    .hideTitleBar(true)
  }
}

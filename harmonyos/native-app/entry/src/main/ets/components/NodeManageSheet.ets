import { pasteboard } from '@kit.BasicServicesKit';
import { CredentialStore, GatewayClient, SavedGateway } from 'nativecore';

/** 主机行视图模型 */
interface NodeRowView {
  id: string;
  name: string;
  online: boolean;
  active: boolean;
  /** 这一行背后的凭据记录 id（同一主机可能存了局域网 / tailnet / 中继多条，删除要一起删） */
  recordIds: string[];
}

/**
 * 主机管理底部弹窗内容（对齐小程序 settings 页「管理 → 主机管理」）。
 *
 * 从独立路由页改为 bindSheet 底部弹窗：外层由调用方给系统沉浸光感材质
 * （uiMaterial.ImmersiveMaterial），这里只负责内容排版 —— 顶部拖动条 + 标题行，
 * 列表卡片与「添加主机」虚线按钮沿用设置页的玻璃卡片风格。
 */
@Component
export struct NodeManageSheet {
  @StorageLink('isDark') isDark: boolean = false;
  @StorageLink('connectionState') connection: string = 'disconnected';
  @StorageLink('gatewayName') gatewayName: string = '';
  @StorageLink('safeBottomVp') safeBottomStorage: number = 0;

  @State nodes: NodeRowView[] = [];
  @State copiedHint: string = '';

  /** 关闭弹窗（点「完成」） */
  onClose: () => void = () => {
  };
  /** 去添加主机（调用方先收起弹窗再推路由） */
  onAddNode: () => void = () => {
  };

  aboutToAppear(): void {
    this.refresh();
  }

  private textColor(): string {
    return this.isDark ? '#F1F4FA' : '#101318';
  }

  private subColor(): string {
    return this.isDark ? 'rgba(241,244,250,0.55)' : 'rgba(16,19,24,0.55)';
  }

  private cardBg(): string {
    return this.isDark ? '#1C1C1E' : '#FFFFFF';
  }

  private dividerColor(): string {
    return this.isDark ? 'rgba(255,255,255,0.10)' : 'rgba(16,19,24,0.08)';
  }

  private innerFill(): string {
    return this.isDark ? 'rgba(255,255,255,0.06)' : 'rgba(16,19,24,0.05)';
  }

  private refresh(): void {
    const activeId: string = CredentialStore.get().activeGatewayId();
    // 与首页「切换主机」同一条去重规则：先按网关名，再退化到主机名（不含端口）。
    // 同一台主机的局域网 / tailnet / 中继档案都归成一行，组内优先当前连接的档案，
    // 否则取最近连接的那条；删除时把组内所有凭据一起删。
    const keys: string[] = [];
    const groups: SavedGateway[][] = [];
    for (const saved of CredentialStore.get().list()) {
      const key: string = this.hostGroupKey(saved);
      const idx: number = keys.indexOf(key);
      if (idx < 0) {
        keys.push(key);
        groups.push([saved]);
      } else {
        groups[idx].push(saved);
      }
    }
    const order: SavedGateway[] = [];
    const rows: NodeRowView[] = [];
    for (const group of groups) {
      let kept: SavedGateway = group[0];
      for (const item of group) {
        if (item.id === activeId) {
          kept = item;
          break;
        }
      }
      if (kept.id !== activeId) {
        for (const item of group) {
          if (item.lastConnectedAt > kept.lastConnectedAt) {
            kept = item;
          }
        }
      }
      const recordIds: string[] = [];
      for (const item of group) {
        recordIds.push(item.id);
      }
      const nodeId: string = kept.relayNodeId.length > 0 ? kept.relayNodeId : kept.wsUrl;
      const active: boolean = kept.id === activeId || nodeId === activeId;
      order.push(kept);
      rows.push({
        id: nodeId,
        name: kept.name.length > 0 ? kept.name : (this.gatewayName.length > 0 ? this.gatewayName : '未命名主机'),
        online: active && this.connection === 'connected',
        active: active,
        recordIds: recordIds
      });
    }
    // 和切换主机列表一样按最近连接排序
    for (let i = 0; i < rows.length; i++) {
      for (let j = i + 1; j < rows.length; j++) {
        if (order[j].lastConnectedAt > order[i].lastConnectedAt) {
          const swapRow: NodeRowView = rows[i];
          rows[i] = rows[j];
          rows[j] = swapRow;
          const swapHost: SavedGateway = order[i];
          order[i] = order[j];
          order[j] = swapHost;
        }
      }
    }
    this.nodes = rows;
  }

  /** 与首页「切换主机」一致的归组键：优先网关名，其次 url 主机名（忽略端口） */
  private hostGroupKey(gateway: SavedGateway): string {
    const name: string = gateway.name.trim().toLowerCase();
    if (name.length > 0) {
      return 'name:' + name;
    }
    const url: string = gateway.wsUrl;
    const start: number = url.indexOf('://') >= 0 ? url.indexOf('://') + 3 : 0;
    const rest: string = url.substring(start);
    const slash: number = rest.indexOf('/') >= 0 ? rest.indexOf('/') : rest.length;
    let hostEnd: number = slash;
    const colon: number = rest.indexOf(':');
    if (colon >= 0 && colon < slash) {
      hostEnd = colon;
    }
    return 'url:' + rest.substring(0, hostEnd).toLowerCase();
  }

  private onlineCount(): number {
    let n: number = 0;
    for (const row of this.nodes) {
      if (row.online) {
        n += 1;
      }
    }
    return n;
  }

  /** 删除一台主机（先确认）：同一主机的多条档案一起删；删的是当前连接主机时把连接断开 */
  private confirmRemoveNode(row: NodeRowView): void {
    AlertDialog.show({
      title: '删除这台主机？',
      message: row.active
        ? '这是当前正在连接的主机：删除后连接会断开，下次需要重新扫码配对。'
        : '删除后需要重新扫码配对才能连回这台主机。',
      autoCancel: true,
      primaryButton: {
        value: '取消',
        action: () => {
        }
      },
      secondaryButton: {
        value: '删除',
        fontColor: '#E5484D',
        action: () => {
          this.removeNode(row);
        }
      }
    });
  }

  private removeNode(row: NodeRowView): void {
    let removed: boolean = false;
    for (const recordId of row.recordIds) {
      if (CredentialStore.get().remove(recordId)) {
        removed = true;
      }
    }
    if (row.active) {
      try {
        GatewayClient.get().disconnect();
      } catch (disconnectErr) {
      }
    }
    this.copiedHint = removed ? '已删除主机' : '删除失败';
    setTimeout(() => {
      this.copiedHint = '';
    }, 1600);
    this.refresh();
  }

  private copyNodeId(id: string): void {
    try {
      const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, id);
      pasteboard.getSystemPasteboard().setData(data).then(() => {
        this.copiedHint = '已复制主机 ID';
        setTimeout(() => {
          this.copiedHint = '';
        }, 1600);
      }).catch((err: Error) => {
        this.copiedHint = '复制失败';
      });
    } catch (err) {
      this.copiedHint = '复制失败';
    }
  }

  build() {
    Column({ space: 0 }) {
      // 顶部拖动条（系统半模态同款视觉）
      Column() {
        Column()
          .width(36)
          .height(4)
          .borderRadius(2)
          .backgroundColor(this.isDark ? 'rgba(255,255,255,0.35)' : 'rgba(0,0,0,0.22)')
      }
      .width('100%')
      .height(16)
      .justifyContent(FlexAlign.Center)

      // 标题行：仅居中标题（下拉或点遮罩关闭，不再要左上角「完成」）
      Row() {
        Text('主机管理')
          .fontSize(17)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.textColor())
          .layoutWeight(1)
          .textAlign(TextAlign.Center)
      }
      .width('100%')
      .height(48)

      // 组头：在线数 + 刷新
      Row() {
        Text(this.onlineCount().toString() + ' 在线 · ' + this.nodes.length.toString() + ' 台主机')
          .fontSize(13.5)
          .fontColor(this.subColor())
        Blank()
        Text('刷新')
          .fontSize(13.5)
          .fontColor('#2E6BE6')
          .onClick(() => {
            this.refresh();
          })
      }
      .width('100%')
      .padding({ left: 18, right: 18, bottom: 10 })

      Scroll() {
        Column({ space: 0 }) {
          // 主机卡片
          Column({ space: 0 }) {
            if (this.nodes.length === 0) {
              Column({ space: 4 }) {
                Text('还没有已配对主机')
                  .fontSize(15)
                  .fontWeight(FontWeight.Bold)
                  .fontColor(this.textColor())
                Text('点击下方「添加主机」，按引导完成电脑端准备后扫码配对。')
                  .fontSize(12.5)
                  .lineHeight(18)
                  .fontColor(this.subColor())
              }
              .width('100%')
              .alignItems(HorizontalAlign.Start)
              .padding({ left: 18, right: 18, top: 16, bottom: 16 })
            } else {
              ForEach(this.nodes, (row: NodeRowView, index: number) => {
                Column({ space: 0 }) {
                  Row({ space: 8 }) {
                    Circle({ width: 7, height: 7 })
                      .fill(row.online ? '#2EB85C' : (this.isDark ? 'rgba(255,255,255,0.32)' : 'rgba(16,19,24,0.28)'))
                    Column({ space: 3 }) {
                      Row({ space: 6 }) {
                        Text(row.name)
                          .fontSize(15)
                          .fontWeight(FontWeight.Medium)
                          .fontColor(this.textColor())
                          .maxLines(1)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                        if (row.active) {
                          Text('当前')
                            .fontSize(10.5)
                            .fontColor('#2E6BE6')
                            .backgroundColor(this.isDark ? 'rgba(46,107,230,0.22)' : 'rgba(46,107,230,0.10)')
                            .borderRadius(999)
                            .padding({ left: 6, right: 6, top: 1, bottom: 1 })
                        }
                      }
                      .width('100%')
                      Text(row.id)
                        .fontSize(11.5)
                        .fontColor(this.subColor())
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .width('100%')
                    }
                    .alignItems(HorizontalAlign.Start)
                    .layoutWeight(1)

                    Column({ space: 6 }) {
                      Text(row.online ? '在线' : '离线')
                        .fontSize(12)
                        .fontColor(row.online ? '#2EB85C' : this.subColor())
                      Row({ space: 12 }) {
                        Text('复制 ID')
                          .fontSize(12)
                          .fontColor('#2E6BE6')
                          .onClick(() => {
                            this.copyNodeId(row.id);
                          })
                        Text('删除')
                          .fontSize(12)
                          .fontColor('#E5484D')
                          .onClick(() => {
                            this.confirmRemoveNode(row);
                          })
                      }
                      .alignItems(VerticalAlign.Center)
                    }
                    .alignItems(HorizontalAlign.End)
                  }
                  .width('100%')
                  .padding({ left: 18, right: 18, top: 12, bottom: 12 })

                  if (index < this.nodes.length - 1) {
                    Row()
                      .width('100%')
                      .height(1)
                      .backgroundColor(this.dividerColor())
                      .margin({ left: 18 })
                  }
                }
                .width('100%')
                // 当前连接主机：明显的蓝色底（弹窗玻璃底上 innerFill 几乎看不出）
                .backgroundColor(row.active
                  ? (this.isDark ? 'rgba(46,107,230,0.24)' : 'rgba(46,107,230,0.10)')
                  : Color.Transparent)
              }, (row: NodeRowView) => row.id)
            }
          }
          .width('100%')
          .backgroundColor(this.cardBg())
          .borderRadius(14)
          .clip(true)

          // 添加主机（虚线按钮，与设置页强调色一致）
          Row({ space: 6 }) {
            Text('＋')
              .fontSize(17)
              .fontColor('#2E6BE6')
            Text('添加主机')
              .fontSize(15.5)
              .fontColor('#2E6BE6')
          }
          .width('100%')
          .height(50)
          .justifyContent(FlexAlign.Center)
          .border({ width: 1, color: 'rgba(46,107,230,0.35)', style: BorderStyle.Dashed })
          .borderRadius(12)
          .margin({ top: 14 })
          .onClick(() => {
            this.onAddNode();
          })

          if (this.copiedHint.length > 0) {
            Text(this.copiedHint)
              .fontSize(12)
              .fontColor(this.subColor())
              .width('100%')
              .textAlign(TextAlign.Center)
              .margin({ top: 10 })
          }
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 4, bottom: this.safeBottomStorage > 0 ? this.safeBottomStorage + 20 : 30 })
      }
      .layoutWeight(1)
      .align(Alignment.Top)
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
    }
    .width('100%')
    .height('100%')
  }
}

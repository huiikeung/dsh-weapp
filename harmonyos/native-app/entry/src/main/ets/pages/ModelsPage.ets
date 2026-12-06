import { HdsNavDestination, ScrollEffectType, hdsMaterial } from '@kit.UIDesignKit';
import { uiMaterial } from '@kit.ArkUI';
import { appGlassShadow } from '../common/AppGlass';
import { GatewayClient, Logger } from 'nativecore';
import type { GatewayFrame, PluginNamespace, ProviderRow, ModelRow, DiscoveredModel } from 'nativecore';
import {
  PI_NS, buildProviderRows, parseNamespace,
  appendModelsMutation, removeModelMutation, editModelMutation, providerRemoveMutation,
  parseDiscoveredModels, discoveredModelPayload
} from 'nativecore';
import { SETTINGS_MAX_WIDTH } from '../common/Responsive';

/** 推理等级可选档位（对齐 REASONING_LEVELS） */
const REASONING_LEVELS: string[] = ['minimal', 'low', 'medium', 'high', 'xhigh', 'max'];

/** 推理档位草稿行（对齐小程序 reasoningRows） */
interface ReasoningRowDraft {
  level: string;
  value: string;
}

/**
 * 模型管理（二级页面）：对齐小程序 pages/models/models
 * 提供商卡片 + 模型增删 + 添加模型表单。
 */
@Component
export struct ModelsPage {
  @Consume('pageStack') pageStack: NavPathStack;
  @StorageLink('isDark') isDark: boolean = false;
  @StorageLink('connectionState') connection: string = 'disconnected';
  @StorageLink('safeTopVp') safeTopStorage: number = 0;
  @StorageLink('safeBottomVp') safeBottomStorage: number = 0;
  @State sheetVisible: boolean = false;
  @State sheetKind: string = 'add';
  @StorageLink('defaultModel') defaultModelValue: string = '';

  @State providers: ProviderRow[] = [];
  @State expandedId: string = '';
  @State loading: boolean = true;
  @State error: string = '';
  @State hint: string = '';
  @State saving: boolean = false;

  // 添加模型表单
  @State addOpen: boolean = false;
  @State addProviderId: string = '';
  @State addProviderName: string = '';
  @State formId: string = '';
  @State formName: string = '';
  @State formContext: string = '';
  @State formMaxTokens: string = '';
  @State formText: boolean = true;
  @State formImage: boolean = false;
  @State formReasoning: boolean = false;
  @State formReasoningRows: ReasoningRowDraft[] = [];
  @State formError: string = '';

  // 模型行内编辑
  @State expandedModelKey: string = '';
  @State editName: string = '';
  @State editContext: string = '';
  @State editMaxTokens: string = '';
  @State editImage: boolean = false;
  @State editReasoning: boolean = false;
  @State editReasoningRows: ReasoningRowDraft[] = [];
  @State editReasoningTouched: boolean = false;
  @State editError: string = '';
  private editProviderId: string = '';
  private editModelId: string = '';
  private editOriginalReasoning: Object | undefined = undefined;

  // 获取模型（发现弹层）
  @State discoverOpen: boolean = false;
  @State discoverLoading: boolean = false;
  @State discoverError: string = '';
  /** 发现失败是因为该提供商没有内置目录：引导手动添加模型 */
  @State discoverNeedsManual: boolean = false;
  /** 删除确认弹窗 */
  @State deleteOpen: boolean = false;
  @State deleteKind: string = '';
  @State deleteProviderId: string = '';
  @State deleteProviderName: string = '';
  @State deleteModelId: string = '';
  @State deleteModelName: string = '';
  @State discoverRows: DiscoveredModel[] = [];
  @State discoverSelected: string[] = [];
  private discoverProviderId: string = '';
  private discoverProviderName: string = '';

  private immersiveSupported(): boolean {
    try {
      return uiMaterial.isImmersiveMaterialSupported();
    } catch (err) {
      return false;
    }
  }

  /** 与切换主机一致的半模态材质：浅色奶白、深色通透。 */
  private sheetMaterial(): uiMaterial.Material | undefined {
    if (!this.immersiveSupported()) {
      return undefined;
    }
    return new uiMaterial.ImmersiveMaterial({
      style: uiMaterial.ImmersiveStyle.THICK,
      materialColor: this.isDark ? 'rgba(255,255,255,0.02)' : 'rgba(255,255,255,0.34)',
      colorInvert: true,
      applyShadow: true
    });
  }

  /** 关闭所有模型弹层（原实现自己调自己导致无限递归） */
  private closeSheets(): void {
    this.discoverOpen = false;
    this.addOpen = false;
    this.discoverSelected = [];
  }

  private providersFrame: GatewayFrame | undefined = undefined;
  private namespace: PluginNamespace = { value: undefined, revision: -1, valid: false };
  private rawProviders: Object | undefined = undefined;

  private textColor(): string {
    return this.isDark ? '#F1F4FA' : '#101318';
  }

  private subColor(): string {
    return this.isDark ? 'rgba(241,244,250,0.55)' : 'rgba(16,19,24,0.55)';
  }

  private pageBg(): string {
    return this.isDark ? '#000000' : '#F2F2F7';
  }

  /** 小程序 --surface：#FFFFFF / #1C1C1E */
  private cardBg(): string {
    return this.isDark ? '#1C1C1E' : '#FFFFFF';
  }

  private dividerColor(): string {
    return this.isDark ? 'rgba(255,255,255,0.10)' : 'rgba(16,19,24,0.08)';
  }

  /** 小程序 --fill */
  private fieldBg(): string {
    return this.isDark ? 'rgba(255,255,255,0.06)' : 'rgba(16,19,24,0.05)';
  }

  /** 虚线新增入口底色/描边（与预设弹窗添加卡片一致） */
  private dashBg(): string {
    return this.isDark ? 'rgba(255,255,255,0.05)' : 'rgba(16,19,24,0.03)';
  }

  private dashEdge(): string {
    return this.isDark ? 'rgba(255,255,255,0.18)' : 'rgba(16,19,24,0.12)';
  }

  private formChipBg(selected: boolean): string {
    return selected
      ? (this.isDark ? 'rgba(46,107,230,0.18)' : 'rgba(46,107,230,0.08)')
      : this.fieldBg();
  }

  private formChipEdge(selected: boolean): string {
    return selected
      ? (this.isDark ? 'rgba(122,156,255,0.34)' : 'rgba(46,107,230,0.24)')
      : this.dividerColor();
  }

  private providerStatusColor(status: string): string {
    if (status === 'ready' || status === 'ok') return '#34C759';
    if (status === 'empty') return '#FFAE1F';
    return '#8E8E93';
  }

  private levelLabels(): Record<string, string> {
    const labels: Record<string, string> = {
      'minimal': '最小', 'low': '低', 'medium': '中', 'high': '高', 'xhigh': '极高', 'max': '最高'
    };
    return labels;
  }

  aboutToAppear(): void {
    this.refresh();
  }

  /** 拉取 providers 帧 + llm 命名空间 */
  private refresh(): void {
    if (this.connection !== 'connected') {
      this.loading = false;
      this.error = '请先连接 flukit Harness';
      return;
    }
    this.loading = true;
    this.error = '';
    const client: GatewayClient = GatewayClient.get();
    client.requestProviders().then((frame: GatewayFrame) => {
      this.providersFrame = frame;
      return client.requestPluginSettings(PI_NS);
    }).then((nsFrame: GatewayFrame) => {
      this.namespace = parseNamespace(nsFrame);
      this.rebuildRows();
      this.loading = false;
    }).catch((err: Error) => {
      this.loading = false;
      this.error = err.message.length > 0 ? err.message : '无法读取模型配置';
    });
  }

  private rebuildRows(): void {
    if (this.providersFrame === undefined) {
      this.providers = [];
      return;
    }
    // 保存原始 providers 供变更使用
    const value: Object | undefined = this.namespace.value;
    this.rawProviders = value !== undefined ? (value as Record<string, Object>)['providers'] : undefined;
    const rows: ProviderRow[] = buildProviderRows(this.providersFrame, this.namespace, '', this.defaultModelValue, this.levelLabels());
    this.providers = rows;
  }

  private toggleProvider(id: string): void {
    this.expandedId = this.expandedId === id ? '' : id;
    this.expandedModelKey = '';
  }

  /** 通用变更：重读命名空间 → 构建 ops → 提交 → 刷新 */
  private mutate(buildOps: (freshProviders: Record<string, Object>, revision: number) => Object[] | null,
                 okHint: string,
                 onSuccess: () => void): void {
    if (this.saving) {
      return;
    }
    this.saving = true;
    this.hint = '';
    const client: GatewayClient = GatewayClient.get();
    client.requestPluginSettings(PI_NS).then((nsFrame: GatewayFrame) => {
      const ns: PluginNamespace = parseNamespace(nsFrame);
      if (!ns.valid) {
        throw new Error('当前网关未提供模型配置，请升级网关后重试。');
      }
      this.namespace = ns;
      const value: Object | undefined = ns.value;
      const providers: Object | undefined = value !== undefined ? (value as Record<string, Object>)['providers'] : undefined;
      if (providers === undefined) {
        throw new Error('当前网关未提供模型配置，请升级网关后重试。');
      }
      const ops: Object[] | null = buildOps(providers as Record<string, Object>, ns.revision);
      if (ops === null) {
        throw new Error('操作未产生变更');
      }
      return client.mutatePluginSettings(PI_NS, ns.revision, ops);
    }).then(() => {
      this.saving = false;
      this.hint = okHint;
      onSuccess();
      this.refresh();
    }).catch((err: Error) => {
      this.saving = false;
      const msg: string = err.message.length > 0 ? err.message : '保存失败，请重试';
      if (this.addOpen) {
        this.formError = msg;
      } else if (this.expandedModelKey.length > 0) {
        this.editError = msg;
      } else {
        this.hint = msg;
      }
      this.refresh();
    });
  }

  /** 删除模型 */
  private deleteModel(providerId: string, modelId: string): void {
    this.mutate((freshProviders: Record<string, Object>, revision: number) => {
      const provider: Object | undefined = freshProviders[providerId];
      if (provider === undefined) {
        return null;
      }
      const rawModels: Object | undefined = (provider as Record<string, Object>)['models'];
      const models: Object[] = rawModels !== undefined && Array.isArray(rawModels) ? rawModels as Object[] : [];
      let index: number = -1;
      for (let i = 0; i < models.length; i++) {
        const id: string = String((models[i] as Record<string, Object>)['id']);
        if (id === modelId) {
          index = i;
          break;
        }
      }
      if (index < 0) {
        return null;
      }
      return removeModelMutation(providerId, index, revision);
    }, '已删除模型「' + modelId + '」', () => {
      if (this.expandedModelKey === this.modelEditKey(providerId, modelId)) {
        this.expandedModelKey = '';
      }
    });
  }

  /** 删除提供商 */
  private deleteProvider(providerId: string): void {
    this.mutate((freshProviders: Record<string, Object>, revision: number) => {
      if (freshProviders[providerId] === undefined) {
        return null;
      }
      return providerRemoveMutation(providerId, revision);
    }, '已删除提供商「' + providerId + '」', () => {
      this.expandedId = '';
    });
  }

  private openDeleteProvider(provider: ProviderRow): void {
    this.deleteKind = 'provider';
    this.deleteProviderId = provider.id;
    this.deleteProviderName = provider.name;
    this.deleteModelId = '';
    this.deleteModelName = '';
    this.deleteOpen = true;
  }

  private openDeleteModel(providerId: string, providerName: string, model: ModelRow): void {
    this.deleteKind = 'model';
    this.deleteProviderId = providerId;
    this.deleteProviderName = providerName;
    this.deleteModelId = model.id;
    this.deleteModelName = model.name;
    this.deleteOpen = true;
  }

  private closeDelete(): void {
    this.deleteOpen = false;
  }

  private deleteTitle(): string {
    return this.deleteKind === 'provider' ? '删除模型提供商？' : '删除模型？';
  }

  private deleteMessage(): string {
    if (this.deleteKind === 'provider') {
      return '将删除「' + this.deleteProviderName + '」及其全部模型配置，DSH 端会同步移除。';
    }
    return '将从「' + this.deleteProviderName + '」移除模型「' + this.deleteModelName + '」，DSH 端会同步移除。';
  }

  private confirmDelete(): void {
    this.deleteOpen = false;
    if (this.deleteKind === 'provider') {
      this.deleteProvider(this.deleteProviderId);
    } else {
      this.deleteModel(this.deleteProviderId, this.deleteModelId);
    }
  }

  /** 打开添加模型表单 */
  private openAddModel(providerId: string, providerName: string): void {
    this.addProviderId = providerId;
    this.addProviderName = providerName;
    this.sheetKind = 'add';
    this.formId = '';
    this.formName = '';
    this.formContext = '';
    this.formMaxTokens = '';
    this.formText = true;
    this.formImage = false;
    this.formError = '';
    this.addOpen = true;
  }

  /** 提交添加模型（对齐 validateNewModel + appendModelsMutation） */
  private submitAddModel(): void {
    const id: string = this.formId.trim();
    if (id.length === 0) {
      this.formError = '请输入模型 ID';
      return;
    }
    if (!this.formText && !this.formImage) {
      this.formError = '至少选择一种输入类型';
      return;
    }
    const providerId: string = this.addProviderId;
    const contextText: string = this.formContext.trim();
    const maxText: string = this.formMaxTokens.trim();
    this.formError = '';

    this.mutate((freshProviders: Record<string, Object>, revision: number) => {
      const provider: Object | undefined = freshProviders[providerId];
      if (provider === undefined) {
        return null;
      }
      const rawModels: Object | undefined = (provider as Record<string, Object>)['models'];
      const models: Object[] = rawModels !== undefined && Array.isArray(rawModels) ? rawModels as Object[] : [];
      for (const one of models) {
        if (String((one as Record<string, Object>)['id']) === id) {
          return null;
        }
      }
      // 构造模型对象
      const model: Record<string, Object> = { 'id': id };
      const name: string = this.formName.trim();
      if (name.length > 0) {
        model['name'] = name;
      }
      if (contextText.length > 0) {
        const parsed: number = Number(contextText);
        if (!Number.isSafeInteger(parsed) || parsed <= 0) {
          return null;
        }
        model['contextWindow'] = parsed;
      }
      if (maxText.length > 0) {
        const parsed2: number = Number(maxText);
        if (!Number.isSafeInteger(parsed2) || parsed2 <= 0) {
          return null;
        }
        model['maxTokens'] = parsed2;
      }
      const inputs: string[] = [];
      if (this.formText) {
        inputs.push('text');
      }
      if (this.formImage) {
        inputs.push('image');
      }
      model['input'] = inputs;
      if (this.formReasoning) {
        const parts: string[] = ['\"off\":null'];
        const seen: string[] = [];
        let declared: number = 0;
        for (const row of this.formReasoningRows) {
          if (row.level === 'off' || seen.indexOf(row.level) >= 0) {
            continue;
          }
          seen.push(row.level);
          const wire: string = row.value.trim().length > 0 ? row.value.trim() : row.level;
          parts.push('\"' + row.level + '\":\"' + wire + '\"');
          declared += 1;
        }
        if (declared === 0) {
          return null;
        }
        model['reasoningEfforts'] = JSON.parse('{' + parts.join(',') + '}') as Object;
      } else {
        model['reasoningEfforts'] = false;
      }
      return appendModelsMutation(providerId, models.length, [model], revision);
    }, '模型已添加', () => {
      this.closeSheets();
    });
  }

  private modelEditKey(providerId: string, modelId: string): string {
    return providerId + '|' + modelId;
  }

  private rawModel(providerId: string, modelId: string): Object | undefined {
    if (this.rawProviders === undefined) {
      return undefined;
    }
    const provider: Object | undefined = (this.rawProviders as Record<string, Object>)[providerId];
    if (provider === undefined) {
      return undefined;
    }
    const models: Object | undefined = (provider as Record<string, Object>)['models'];
    if (models === undefined || !Array.isArray(models)) {
      return undefined;
    }
    for (const one of models as Object[]) {
      if (String((one as Record<string, Object>)['id']) === modelId) {
        return one;
      }
    }
    return undefined;
  }

  private reasoningRowsFromEfforts(efforts: Object | undefined): ReasoningRowDraft[] {
    if (efforts === undefined || efforts === false || efforts === null) {
      return [];
    }
    const source: Record<string, Object> = efforts as Record<string, Object>;
    const rows: ReasoningRowDraft[] = [];
    if (source['off'] !== undefined) {
      rows.push({ level: 'off', value: source['off'] === null ? '' : String(source['off']) });
    }
    for (const level of REASONING_LEVELS) {
      if (source[level] !== undefined) {
        rows.push({ level: level, value: source[level] === null ? '' : String(source[level]) });
      }
    }
    return rows;
  }

  private buildReasoningEfforts(rows: ReasoningRowDraft[]): Object | undefined {
    const parts: string[] = ['"off":null'];
    const seen: string[] = [];
    let declared: number = 0;
    for (const row of rows) {
      if (row.level === 'off' || seen.indexOf(row.level) >= 0) {
        continue;
      }
      seen.push(row.level);
      const wire: string = row.value.trim().length > 0 ? row.value.trim() : row.level;
      parts.push('"' + row.level + '":' + JSON.stringify(wire));
      declared += 1;
    }
    if (declared === 0) {
      return undefined;
    }
    return JSON.parse('{' + parts.join(',') + '}') as Object;
  }

  private toggleModelEdit(provider: ProviderRow, model: ModelRow): void {
    const key: string = this.modelEditKey(provider.id, model.id);
    if (this.expandedModelKey === key) {
      this.expandedModelKey = '';
      return;
    }
    const raw: Object | undefined = this.rawModel(provider.id, model.id);
    if (raw === undefined) {
      this.hint = '无法读取模型配置，请刷新后重试';
      return;
    }
    const source: Record<string, Object> = raw as Record<string, Object>;
    const efforts: Object | undefined = source['reasoningEfforts'];
    this.editProviderId = provider.id;
    this.editModelId = model.id;
    this.editName = source['name'] === undefined ? '' : String(source['name']);
    this.editContext = source['contextWindow'] === undefined ? '' : String(source['contextWindow']);
    this.editMaxTokens = source['maxTokens'] === undefined ? '' : String(source['maxTokens']);
    const inputs: Object | undefined = source['input'];
    this.editImage = inputs !== undefined && Array.isArray(inputs) && (inputs as Object[]).indexOf('image') >= 0;
    this.editOriginalReasoning = efforts === null ? undefined : efforts;
    this.editReasoning = efforts !== false;
    this.editReasoningRows = this.reasoningRowsFromEfforts(efforts);
    this.editReasoningTouched = false;
    this.editError = '';
    this.expandedModelKey = key;
  }

  private toggleEditReasoning(on: boolean): void {
    this.editReasoning = on;
    this.editReasoningTouched = true;
    this.editError = '';
    if (on && this.editReasoningRows.length === 0) {
      this.editReasoningRows = this.defaultReasoningRows();
    }
  }

  private addEditReasoningRow(): void {
    const used: string[] = [];
    for (const row of this.editReasoningRows) {
      used.push(row.level);
    }
    for (const level of REASONING_LEVELS) {
      if (used.indexOf(level) < 0) {
        const rows: ReasoningRowDraft[] = this.editReasoningRows.slice();
        rows.push({ level: level, value: level });
        this.editReasoningRows = rows;
        this.editReasoningTouched = true;
        this.editError = '';
        return;
      }
    }
  }

  private removeEditReasoningRow(index: number): void {
    if (index < 0 || index >= this.editReasoningRows.length) {
      return;
    }
    const rows: ReasoningRowDraft[] = [];
    for (let i = 0; i < this.editReasoningRows.length; i++) {
      if (i !== index) {
        rows.push(this.editReasoningRows[i]);
      }
    }
    this.editReasoningRows = rows;
    this.editReasoningTouched = true;
    this.editError = '';
  }

  private setEditReasoningLevel(index: number, level: string): void {
    if (index < 0 || index >= this.editReasoningRows.length) {
      return;
    }
    const rows: ReasoningRowDraft[] = this.editReasoningRows.slice();
    for (const row of rows) {
      if (row !== rows[index] && row.level === level) {
        return;
      }
    }
    const row: ReasoningRowDraft = rows[index];
    const oldLevel: string = row.level;
    rows[index] = {
      level: level,
      value: level === 'off' ? '' : (row.value.length === 0 || row.value === oldLevel ? level : row.value)
    };
    this.editReasoningRows = rows;
    this.editReasoningTouched = true;
    this.editError = '';
  }

  private setEditReasoningValue(index: number, value: string): void {
    if (index < 0 || index >= this.editReasoningRows.length) {
      return;
    }
    const rows: ReasoningRowDraft[] = this.editReasoningRows.slice();
    rows[index] = { level: rows[index].level, value: value };
    this.editReasoningRows = rows;
    this.editReasoningTouched = true;
    this.editError = '';
  }

  private editReasoningMenu(index: number): MenuElement[] {
    const items: MenuElement[] = [];
    items.push({ value: '关闭（off）', action: () => { this.setEditReasoningLevel(index, 'off'); } });
    for (const level of REASONING_LEVELS) {
      items.push({ value: this.reasoningLevelLabel(level), action: () => { this.setEditReasoningLevel(index, level); } });
    }
    return items;
  }

  private submitEditModel(): void {
    if (this.saving || this.editProviderId.length === 0 || this.editModelId.length === 0) {
      return;
    }
    const providerId: string = this.editProviderId;
    const modelId: string = this.editModelId;
    const name: string = this.editName.trim();
    const contextText: string = this.editContext.trim();
    const maxText: string = this.editMaxTokens.trim();
    let contextValue: number | undefined = undefined;
    let maxValue: number | undefined = undefined;
    if (contextText.length > 0) {
      const parsed: number = Number(contextText);
      if (!Number.isSafeInteger(parsed) || parsed <= 0) {
        this.editError = '上下文窗口必须是正整数';
        return;
      }
      contextValue = parsed;
    }
    if (maxText.length > 0) {
      const parsed: number = Number(maxText);
      if (!Number.isSafeInteger(parsed) || parsed <= 0) {
        this.editError = '最大输出 Token 必须是正整数';
        return;
      }
      maxValue = parsed;
    }
    let efforts: Object | undefined = undefined;
    if (this.editReasoning) {
      if (this.editReasoningTouched) {
        efforts = this.buildReasoningEfforts(this.editReasoningRows);
        if (efforts === undefined) {
          this.editError = '至少保留一个推理档位';
          return;
        }
      } else {
        efforts = this.editOriginalReasoning;
      }
    }
    const image: boolean = this.editImage;
    this.editError = '';
    this.mutate((freshProviders: Record<string, Object>, revision: number) => {
      const provider: Object | undefined = freshProviders[providerId];
      if (provider === undefined) {
        return null;
      }
      const rawModels: Object | undefined = (provider as Record<string, Object>)['models'];
      const models: Object[] = rawModels !== undefined && Array.isArray(rawModels) ? rawModels as Object[] : [];
      let index: number = -1;
      for (let i = 0; i < models.length; i++) {
        if (String((models[i] as Record<string, Object>)['id']) === modelId) {
          index = i;
          break;
        }
      }
      if (index < 0) {
        return null;
      }
      const patch: Record<string, Object> = {};
      if (name.length > 0) {
        patch['name'] = name;
      }
      if (contextValue !== undefined) {
        patch['contextWindow'] = contextValue;
      }
      if (maxValue !== undefined) {
        patch['maxTokens'] = maxValue;
      }
      const inputs: string[] = ['text'];
      if (image) {
        inputs.push('image');
      }
      patch['input'] = inputs;
      if (!this.editReasoning) {
        patch['reasoningEfforts'] = false;
      } else if (efforts !== undefined) {
        patch['reasoningEfforts'] = efforts;
      }
      return editModelMutation(providerId, index, patch, revision);
    }, '模型已保存', () => {
      this.expandedModelKey = '';
    });
  }

  /** 打开「获取模型」并调用网关发现接口（llm-discover-models）。 */
  private openDiscovery(provider: ProviderRow): void {
    this.discoverProviderId = provider.id;
    this.discoverProviderName = provider.name;
    this.discoverRows = [];
    this.discoverSelected = [];
    this.discoverError = '';
    this.discoverNeedsManual = false;
    this.discoverLoading = true;
    this.discoverOpen = true;
    this.sheetKind = 'discover';
    const existing: string[] = [];
    for (const row of provider.models) {
      existing.push(row.id);
    }
    // 与小程序一致：只要提供商配置里有 baseURL 就带上；没有内置目录的提供商
    // （如 step）必须靠 baseURL 才能列出模型。
    const discoverBase: string = provider.baseURL;
    GatewayClient.get().discoverModels(PI_NS, provider.id, discoverBase, '', '').then((frame: GatewayFrame) => {
      this.discoverLoading = false;
      this.discoverRows = parseDiscoveredModels(frame, existing, this.levelLabels());
      if (this.discoverRows.length === 0) {
        this.discoverError = '没有获取到可用模型';
      }
    }).catch((err: Error) => {
      this.discoverLoading = false;
      const raw: string = err.message;
      const lower: string = raw.toLowerCase();
      // 宿主原始报错（pi-ai ships no catalog … set a baseURL … by hand）翻译成可操作提示
      if (lower.indexOf('no catalog') >= 0 || lower.indexOf('baseurl') >= 0 || lower.indexOf('by hand') >= 0) {
        this.discoverNeedsManual = true;
        this.discoverError = '该提供商没有内置模型目录：需要先在提供商配置里填写接口地址（baseURL），或直接手动添加模型。';
      } else {
        this.discoverError = raw.length > 0 ? raw : '获取模型失败，请重试';
      }
      Logger.warn('discover failed provider=' + provider.id + ' baseURL=' + discoverBase + ' err=' + raw);
    });
  }

  /** 默认档位行：关闭 + 低/中/高（对齐小程序 defaultReasoningRows） */
  private defaultReasoningRows(): ReasoningRowDraft[] {
    return [
      { level: 'off', value: '' },
      { level: 'low', value: 'low' },
      { level: 'medium', value: 'medium' },
      { level: 'high', value: 'high' }
    ];
  }

  private reasoningLevelLabel(level: string): string {
    if (level === 'off') return '关闭';
    const labels: Record<string, string> = this.levelLabels();
    return labels[level] !== undefined ? labels[level] : level;
  }

  private toggleFormReasoning(on: boolean): void {
    this.formReasoning = on;
    if (on && this.formReasoningRows.length === 0) {
      this.formReasoningRows = this.defaultReasoningRows();
    }
  }

  private addReasoningRow(): void {
    const used: string[] = [];
    for (const row of this.formReasoningRows) {
      used.push(row.level);
    }
    for (const level of REASONING_LEVELS) {
      if (used.indexOf(level) < 0) {
        const rows: ReasoningRowDraft[] = this.formReasoningRows.slice();
        rows.push({ level: level, value: level });
        this.formReasoningRows = rows;
        return;
      }
    }
  }

  private removeReasoningRow(index: number): void {
    if (index < 0 || index >= this.formReasoningRows.length) {
      return;
    }
    const rows: ReasoningRowDraft[] = [];
    for (let i = 0; i < this.formReasoningRows.length; i++) {
      if (i !== index) {
        rows.push(this.formReasoningRows[i]);
      }
    }
    this.formReasoningRows = rows;
  }

  private setReasoningLevel(index: number, level: string): void {
    if (index < 0 || index >= this.formReasoningRows.length) {
      return;
    }
    const rows: ReasoningRowDraft[] = this.formReasoningRows.slice();
    for (const row of rows) {
      if (row !== rows[index] && row.level === level) {
        return;
      }
    }
    const row: ReasoningRowDraft = rows[index];
    const oldLevel: string = row.level;
    rows[index] = { level: level, value: level === 'off' ? '' : (row.value.length === 0 || row.value === oldLevel ? level : row.value) };
    this.formReasoningRows = rows;
  }

  private setReasoningValue(index: number, value: string): void {
    if (index < 0 || index >= this.formReasoningRows.length) {
      return;
    }
    const rows: ReasoningRowDraft[] = this.formReasoningRows.slice();
    rows[index] = { level: rows[index].level, value: value };
    this.formReasoningRows = rows;
  }

  private reasoningMenu(index: number): MenuElement[] {
    const items: MenuElement[] = [];
    items.push({ value: '关闭（off）', action: () => { this.setReasoningLevel(index, 'off'); } });
    for (const level of REASONING_LEVELS) {
      items.push({ value: this.reasoningLevelLabel(level), action: () => { this.setReasoningLevel(index, level); } });
    }
    return items;
  }

  private toggleDiscoverRow(id: string): void {
    const next: string[] = [];
    let found: boolean = false;
    for (const one of this.discoverSelected) {
      if (one === id) {
        found = true;
      } else {
        next.push(one);
      }
    }
    if (!found) {
      next.push(id);
    }
    this.discoverSelected = next;
  }

  private selectAllDiscover(): void {
    if (this.discoverSelected.length === this.discoverRows.length) {
      this.discoverSelected = [];
      return;
    }
    const all: string[] = [];
    for (const row of this.discoverRows) {
      all.push(row.id);
    }
    this.discoverSelected = all;
  }

  /** 批量添加勾选的模型。 */
  private submitDiscovery(): void {
    const picked: string[] = this.discoverSelected.slice();
    if (picked.length === 0) {
      return;
    }
    const providerId: string = this.discoverProviderId;
    const names: Record<string, string> = {};
    for (const row of this.discoverRows) {
      names[row.id] = row.name;
    }
    this.mutate((freshProviders: Record<string, Object>, revision: number): Object[] | null => {
      const models: Object[] = [];
      for (const id of picked) {
        models.push(discoveredModelPayload(id, names[id] !== undefined ? names[id] : ''));
      }
      let count: number = 0;
      const provider: Object | undefined = freshProviders[providerId];
      if (provider !== undefined) {
        const list: Object | undefined = (provider as Record<string, Object>)['models'];
        if (list !== undefined && Array.isArray(list)) {
          count = (list as Object[]).length;
        }
      }
      return appendModelsMutation(providerId, count, models, revision);
    }, '已添加 ' + picked.length + ' 个模型', () => {
      this.closeSheets();
      this.discoverSelected = [];
    });
  }

  @Builder
  sheetHandle() {
    Row() {
      Column()
        .width(36)
        .height(4)
        .borderRadius(2)
        .backgroundColor(this.isDark ? 'rgba(255,255,255,0.30)' : 'rgba(16,19,24,0.18)')
    }
    .width('100%')
    .height(14)
    .justifyContent(FlexAlign.Center)
  }

  @Builder
  sheetHeader(title: string, subtitle: string, actionText: string, actionEnabled: boolean, onAction: () => void) {
    Stack({ alignContent: Alignment.Center }) {
      Column({ space: 2 }) {
        Text(title)
          .fontSize(17)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.textColor())
        Text(subtitle)
          .fontSize(11.5)
          .fontColor(this.subColor())
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .alignItems(HorizontalAlign.Center)
      .constraintSize({ maxWidth: '62%' })

      Row() {
        Text('取消')
          .fontSize(14)
          .fontColor(this.subColor())
          .width(64)
          .height(36)
          .textAlign(TextAlign.Center)
          .onClick(() => {
            if (!this.saving) {
              this.closeSheets();
            }
          })
        Blank()
        Text(actionText)
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor(actionEnabled ? (this.isDark ? '#9AB6FF' : '#2E6BE6') : this.subColor())
          .width(72)
          .height(36)
          .textAlign(TextAlign.Center)
          .onClick(() => {
            if (!this.saving && actionEnabled) {
              onAction();
            }
          })
      }
      .width('100%')
      .padding({ left: 8, right: 8 })
    }
    .width('100%')
    .height(48)
  }

  /** 获取模型：原生玻璃半模态内容（bindSheet 挂载） */
  @Builder
  discoverSheet() {
          Column({ space: 0 }) {
            this.sheetHandle()
            this.sheetHeader('获取模型', this.discoverProviderName,
              this.saving ? '添加中' : '添加 ' + this.discoverSelected.length + ' 个',
              this.discoverSelected.length > 0, () => {
                this.submitDiscovery();
              })

            Column({ space: 0 }) {
              if (this.discoverLoading) {
              Column({ space: 10 }) {
                LoadingProgress()
                  .width(22)
                  .height(22)
                  .color(this.isDark ? '#9AB6FF' : '#2E6BE6')
                Text('正在获取可用模型…')
                  .fontSize(13.5)
                  .fontColor(this.subColor())
              }
              .width('100%')
              .padding({ top: 36, bottom: 36 })
              .alignItems(HorizontalAlign.Center)
            } else if (this.discoverError.length > 0) {
              Column({ space: 12 }) {
                Row({ space: 8 }) {
                  Text('!')
                    .fontSize(12)
                    .fontWeight(FontWeight.Bold)
                    .fontColor('#FFFFFF')
                    .width(22)
                    .height(22)
                    .textAlign(TextAlign.Center)
                    .borderRadius(11)
                    .backgroundColor('#FF5A5F')
                  Text('获取失败')
                    .fontSize(14)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(this.textColor())
                }
                .width('100%')
                .alignItems(VerticalAlign.Center)

                Text(this.discoverError)
                  .fontSize(12.5)
                  .lineHeight(19)
                  .fontColor(this.subColor())
                  .width('100%')
                if (this.discoverNeedsManual) {
                  Text('手动添加模型')
                    .fontSize(14)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(this.isDark ? '#9AB6FF' : '#2E6BE6')
                    .width('100%')
                    .height(42)
                    .textAlign(TextAlign.Center)
                    .borderRadius(12)
                    .backgroundColor(this.isDark ? 'rgba(46,107,230,0.18)' : 'rgba(46,107,230,0.09)')
                    .border({ width: 1, color: this.isDark ? 'rgba(122,156,255,0.34)' : 'rgba(46,107,230,0.24)' })
                    .onClick(() => {
                      const providerId: string = this.discoverProviderId;
                      const providerName: string = this.discoverProviderName;
                      this.closeSheets();
                      this.openAddModel(providerId, providerName);
                    })
                }
              }
              .width('calc(100% - 36vp)')
              .alignItems(HorizontalAlign.Start)
              .margin({ left: 18, right: 18, top: 8, bottom: 20 })
              .padding(14)
              .borderRadius(14)
              .backgroundColor(this.fieldBg())
              .border({ width: 1, color: this.dividerColor() })
            } else {
              Row() {
                Column({ space: 2 }) {
                  Text('已选择 ' + this.discoverSelected.length + ' 个')
                    .fontSize(13)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(this.textColor())
                  Text('共 ' + this.discoverRows.length + ' 个可用模型')
                    .fontSize(10.5)
                    .fontColor(this.subColor())
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)
                Text(this.discoverSelected.length === this.discoverRows.length ? '取消全选' : '全选')
                  .fontSize(12)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(this.isDark ? '#9AB6FF' : '#2E6BE6')
                  .height(30)
                  .padding({ left: 12, right: 12 })
                  .textAlign(TextAlign.Center)
                  .borderRadius(999)
                  .backgroundColor(this.isDark ? 'rgba(46,107,230,0.16)' : 'rgba(46,107,230,0.08)')
                  .border({ width: 1, color: this.isDark ? 'rgba(122,156,255,0.28)' : 'rgba(46,107,230,0.18)' })
                  .onClick(() => {
                    this.selectAllDiscover();
                  })
              }
              .width('calc(100% - 36vp)')
              .margin({ left: 18, right: 18, bottom: 10 })
              .padding({ left: 12, right: 12, top: 10, bottom: 10 })
              .borderRadius(13)
              .backgroundColor(this.fieldBg())
              .border({ width: 1, color: this.dividerColor() })

              Scroll() {
                Column({ space: 8 }) {
                  ForEach(this.discoverRows, (row: DiscoveredModel) => {
                    Row({ space: 10 }) {
                      Text(this.discoverSelected.indexOf(row.id) >= 0 ? '✓' : '')
                        .fontSize(11)
                        .fontWeight(FontWeight.Bold)
                        .fontColor('#FFFFFF')
                        .width(20)
                        .height(20)
                        .textAlign(TextAlign.Center)
                        .backgroundColor(this.discoverSelected.indexOf(row.id) >= 0 ? '#2E6BE6' : Color.Transparent)
                        .border({ width: 1, color: this.discoverSelected.indexOf(row.id) >= 0 ? '#2E6BE6' : this.dividerColor() })
                        .borderRadius(6)
                      Column({ space: 3 }) {
                        Row({ space: 6 }) {
                          Text(row.name)
                            .fontSize(14)
                            .fontWeight(FontWeight.Medium)
                            .fontColor(this.textColor())
                            .layoutWeight(1)
                            .maxLines(1)
                            .textOverflow({ overflow: TextOverflow.Ellipsis })
                          if (row.existing) {
                            Text('已添加')
                              .fontSize(10)
                              .fontColor(this.subColor())
                              .backgroundColor(this.fieldBg())
                              .borderRadius(999)
                              .padding({ left: 6, right: 6, top: 1, bottom: 1 })
                          }
                        }
                        .width('100%')
                        Text(row.id)
                          .fontSize(10.5)
                          .fontColor(this.subColor())
                          .maxLines(1)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                          .width('100%')
                        if (row.meta.length > 0) {
                          Text(row.meta)
                            .fontSize(10.5)
                            .fontColor(this.subColor())
                            .maxLines(1)
                            .textOverflow({ overflow: TextOverflow.Ellipsis })
                            .width('100%')
                        }
                      }
                      .alignItems(HorizontalAlign.Start)
                      .layoutWeight(1)
                    }
                    .width('100%')
                    .alignItems(VerticalAlign.Center)
                    .padding(11)
                    .borderRadius(13)
                    .backgroundColor(this.discoverSelected.indexOf(row.id) >= 0
                      ? (this.isDark ? 'rgba(46,107,230,0.10)' : 'rgba(46,107,230,0.045)')
                      : this.fieldBg())
                    .border({ width: 1, color: this.discoverSelected.indexOf(row.id) >= 0
                      ? (this.isDark ? 'rgba(122,156,255,0.34)' : 'rgba(46,107,230,0.24)')
                      : this.dividerColor() })
                    .onClick(() => {
                      this.toggleDiscoverRow(row.id);
                    })
                  }, (row: DiscoveredModel) => row.id)
                }
                .width('100%')
              }
              .layoutWeight(1)
              .scrollBar(BarState.Off)
              .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
              .align(Alignment.Top)
              .width('100%')
              .padding({ left: 18, right: 18 })
              }
            }
            .layoutWeight(1)
            .width('100%')

            Row({ space: 10 }) {
              Text('取消')
                .fontSize(15)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.subColor())
                .textAlign(TextAlign.Center)
                .layoutWeight(1)
                .height(46)
                .backgroundColor(this.fieldBg())
                .border({ width: 1, color: this.dividerColor() })
                .borderRadius(13)
                .onClick(() => {
                  if (!this.saving) {
                    this.closeSheets();
                  }
                })
              Text(this.saving ? '正在添加…' : '添加 ' + this.discoverSelected.length + ' 个')
                .fontSize(15)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.discoverSelected.length > 0
                  ? (this.isDark ? '#9AB6FF' : '#2E6BE6')
                  : this.subColor())
                .textAlign(TextAlign.Center)
                .layoutWeight(1.35)
                .height(46)
                .backgroundColor(this.discoverSelected.length > 0
                  ? (this.isDark ? 'rgba(46,107,230,0.18)' : 'rgba(46,107,230,0.09)')
                  : this.fieldBg())
                .border({ width: 1, color: this.discoverSelected.length > 0
                  ? (this.isDark ? 'rgba(122,156,255,0.34)' : 'rgba(46,107,230,0.24)')
                  : this.dividerColor() })
                .borderRadius(13)
                .opacity(this.saving ? 0.55 : 1)
                .onClick(() => {
                  if (!this.saving) {
                    this.submitDiscovery();
                  }
                })
            }
            .width('100%')
            .padding({ left: 18, right: 18, top: 10, bottom: 14 })
          }
          .width('100%')
          .height('100%')
    .padding({ bottom: (this.safeBottomStorage > 0 ? this.safeBottomStorage : 20) + 8 })
  }

  /** 添加模型：原生玻璃半模态内容（bindSheet 挂载；键盘避让交给原生 sheet） */
  @Builder
  addSheetBuilder() {
          Column({ space: 0 }) {
            this.sheetHandle()
            this.sheetHeader('添加模型', this.addProviderName, this.saving ? '保存中' : '添加', true, () => {
              this.submitAddModel();
            })

            Scroll() {
              Column({ space: 0 }) {
                Column({ space: 10 }) {
                  Row() {
                    Text('基本信息')
                      .fontSize(12)
                      .fontWeight(FontWeight.Medium)
                      .fontColor(this.subColor())
                    Blank()
                    Text('手动填写或批量获取')
                      .fontSize(10.5)
                      .fontColor(this.subColor())
                  }
                  .width('100%')
                  .alignItems(VerticalAlign.Center)

                  Column({ space: 5 }) {
                    Text('模型 ID')
                      .fontSize(12)
                      .fontColor(this.subColor())
                      .width('100%')
                    TextInput({ text: this.formId, placeholder: '上游接口使用的模型 ID' })
                      .height(44)
                      .fontSize(14.5)
                      .padding({ left: 12, right: 12 })
                      .fontColor(this.textColor())
                      .placeholderColor(this.subColor())
                      .backgroundColor(this.fieldBg())
                      .border({ width: 1, color: this.dividerColor() })
                      .borderRadius(11)
                      .onChange((v: string) => {
                        this.formId = v;
                      })
                  }
                  .width('100%')
                  .alignItems(HorizontalAlign.Start)

                  Column({ space: 5 }) {
                    Text('显示名称')
                      .fontSize(12)
                      .fontColor(this.subColor())
                      .width('100%')
                    TextInput({ text: this.formName, placeholder: '可选，建议填写易读名称' })
                      .height(44)
                      .fontSize(14.5)
                      .padding({ left: 12, right: 12 })
                      .fontColor(this.textColor())
                      .placeholderColor(this.subColor())
                      .backgroundColor(this.fieldBg())
                      .border({ width: 1, color: this.dividerColor() })
                      .borderRadius(11)
                      .onChange((v: string) => {
                        this.formName = v;
                      })
                  }
                  .width('100%')
                  .alignItems(HorizontalAlign.Start)
                }
                .width('100%')
                .margin({ bottom: 16 })

                Column({ space: 12 }) {
                  Row() {
                    Text('参数与能力')
                      .fontSize(12)
                      .fontWeight(FontWeight.Medium)
                      .fontColor(this.subColor())
                    Blank()
                    Text('留空使用提供商默认值')
                      .fontSize(10.5)
                      .fontColor(this.subColor())
                  }
                  .width('100%')
                  .alignItems(VerticalAlign.Center)

                  Row({ space: 10 }) {
                    Column({ space: 5 }) {
                      Text('上下文窗口')
                        .fontSize(12)
                        .fontColor(this.subColor())
                        .width('100%')
                      TextInput({ text: this.formContext, placeholder: '1000000' })
                        .height(44)
                        .fontSize(14.5)
                        .padding({ left: 11, right: 11 })
                        .type(InputType.Number)
                        .fontColor(this.textColor())
                        .placeholderColor(this.subColor())
                        .backgroundColor(this.fieldBg())
                        .border({ width: 1, color: this.dividerColor() })
                        .borderRadius(11)
                        .onChange((v: string) => {
                          this.formContext = v;
                        })
                    }
                    .layoutWeight(1)
                    .alignItems(HorizontalAlign.Start)

                    Column({ space: 5 }) {
                      Text('最大输出 Token')
                        .fontSize(12)
                        .fontColor(this.subColor())
                        .width('100%')
                      TextInput({ text: this.formMaxTokens, placeholder: '8192' })
                        .height(44)
                        .fontSize(14.5)
                        .padding({ left: 11, right: 11 })
                        .type(InputType.Number)
                        .fontColor(this.textColor())
                        .placeholderColor(this.subColor())
                        .backgroundColor(this.fieldBg())
                        .border({ width: 1, color: this.dividerColor() })
                        .borderRadius(11)
                        .onChange((v: string) => {
                          this.formMaxTokens = v;
                        })
                    }
                    .layoutWeight(1)
                    .alignItems(HorizontalAlign.Start)
                  }
                  .width('100%')

                  Column({ space: 7 }) {
                    Text('输入类型')
                      .fontSize(12)
                      .fontColor(this.subColor())
                      .width('100%')
                    Row({ space: 9 }) {
                      Row({ space: 6 }) {
                        Text(this.formText ? '✓' : '')
                          .fontSize(10.5)
                          .fontColor('#FFFFFF')
                          .width(18)
                          .height(18)
                          .textAlign(TextAlign.Center)
                          .backgroundColor(this.formText ? '#2E6BE6' : Color.Transparent)
                          .border({ width: 1, color: this.formText ? '#2E6BE6' : this.dividerColor() })
                          .borderRadius(6)
                        Text('文本')
                          .fontSize(13)
                          .fontColor(this.textColor())
                      }
                      .padding({ left: 13, right: 13, top: 8, bottom: 8 })
                      .borderRadius(999)
                      .backgroundColor(this.formChipBg(this.formText))
                      .border({ width: 1, color: this.formChipEdge(this.formText) })
                      .onClick(() => {
                        this.formText = !this.formText;
                      })

                      Row({ space: 6 }) {
                        Text(this.formImage ? '✓' : '')
                          .fontSize(10.5)
                          .fontColor('#FFFFFF')
                          .width(18)
                          .height(18)
                          .textAlign(TextAlign.Center)
                          .backgroundColor(this.formImage ? '#2E6BE6' : Color.Transparent)
                          .border({ width: 1, color: this.formImage ? '#2E6BE6' : this.dividerColor() })
                          .borderRadius(6)
                        Text('图片')
                          .fontSize(13)
                          .fontColor(this.textColor())
                      }
                      .padding({ left: 13, right: 13, top: 8, bottom: 8 })
                      .borderRadius(999)
                      .backgroundColor(this.formChipBg(this.formImage))
                      .border({ width: 1, color: this.formChipEdge(this.formImage) })
                      .onClick(() => {
                        this.formImage = !this.formImage;
                      })
                    }
                    .width('100%')
                  }
                  .width('100%')

                  Row() {
                    Text('支持推理')
                      .fontSize(13.5)
                      .fontColor(this.textColor())
                    Blank()
                    Toggle({ type: ToggleType.Switch, isOn: this.formReasoning })
                      .selectedColor('#2E6BE6')
                      .onChange((on: boolean) => {
                        this.toggleFormReasoning(on);
                      })
                  }
                  .width('100%')
                  .padding({ left: 12, right: 12, top: 10, bottom: 10 })
                  .borderRadius(12)
                  .backgroundColor(this.fieldBg())
                  .border({ width: 1, color: this.dividerColor() })
                }
                .width('100%')
                .margin({ bottom: 14 })

                if (this.formReasoning) {
                  Column({ space: 9 }) {
                    Row() {
                      Text('推理等级')
                        .fontSize(12)
                        .fontWeight(FontWeight.Medium)
                        .fontColor(this.textColor())
                      Blank()
                      Text('可添加多个档位')
                        .fontSize(10.5)
                        .fontColor(this.subColor())
                    }
                    .width('100%')
                    .alignItems(VerticalAlign.Center)

                    Row() {
                      Text('档位')
                        .fontSize(11)
                        .fontColor(this.subColor())
                        .layoutWeight(1)
                      Text('API 参数值')
                        .fontSize(11)
                        .fontColor(this.subColor())
                        .layoutWeight(1)
                        .textAlign(TextAlign.Center)
                      Row().width(26)
                    }
                    .width('100%')

                    ForEach(this.formReasoningRows, (row: ReasoningRowDraft, index: number) => {
                      Row({ space: 7 }) {
                        Row({ space: 4 }) {
                          Text(this.reasoningLevelLabel(row.level))
                            .fontSize(12.5)
                            .fontColor(this.textColor())
                          Image($r('app.media.ic_dir_chevron_mist'))
                            .width(8)
                            .height(8)
                            .rotate({ angle: 90 })
                            .opacity(0.65)
                        }
                        .layoutWeight(1)
                        .height(36)
                        .justifyContent(FlexAlign.Center)
                        .backgroundColor(this.fieldBg())
                        .border({ width: 1, color: this.dividerColor() })
                        .borderRadius(10)
                        .bindMenu(this.reasoningMenu(index))

                        TextInput({ text: row.value, placeholder: row.level === 'off' ? '关闭思考' : row.level })
                          .layoutWeight(1)
                          .height(36)
                          .fontSize(12.5)
                          .enabled(row.level !== 'off')
                          .textAlign(TextAlign.Center)
                          .padding({ left: 7, right: 7 })
                          .fontColor(this.textColor())
                          .placeholderColor(this.subColor())
                          .backgroundColor(this.fieldBg())
                          .border({ width: 1, color: this.dividerColor() })
                          .borderRadius(10)
                          .onChange((v: string) => {
                            this.setReasoningValue(index, v);
                          })

                        Text('×')
                          .fontSize(15)
                          .fontColor(this.subColor())
                          .width(26)
                          .height(26)
                          .textAlign(TextAlign.Center)
                          .onClick(() => {
                            this.removeReasoningRow(index);
                          })
                      }
                      .width('100%')
                      .alignItems(VerticalAlign.Center)
                    }, (row: ReasoningRowDraft, index: number) => row.level + '-' + index.toString())

                    Text('＋ 添加档位')
                      .fontSize(12.5)
                      .fontColor(this.isDark ? '#9AB6FF' : '#2E6BE6')
                      .width('100%')
                      .height(36)
                      .textAlign(TextAlign.Center)
                      .border({ width: 1, color: this.dashEdge(), style: BorderStyle.Dashed })
                      .borderRadius(10)
                      .onClick(() => {
                        this.addReasoningRow();
                      })

                    Text('关闭表示不支持推理；开启后可配置档位与 API 参数值。')
                      .fontSize(11)
                      .lineHeight(16)
                      .fontColor(this.subColor())
                      .width('100%')
                  }
                  .width('100%')
                  .padding(12)
                  .borderRadius(13)
                  .backgroundColor(this.isDark ? 'rgba(255,255,255,0.035)' : 'rgba(16,19,24,0.025)')
                  .border({ width: 1, color: this.dividerColor() })
                  .margin({ bottom: 14 })
                }

                Text('留空表示使用提供商默认值；模型 ID 必须与上游一致。')
                  .fontSize(12)
                  .lineHeight(18)
                  .fontColor(this.subColor())
                  .width('100%')

                if (this.formError.length > 0) {
                  Text(this.formError)
                    .fontSize(13)
                    .lineHeight(19)
                    .fontColor('#FF5A5F')
                    .width('100%')
                    .margin({ top: 8 })
                }
              }
              .width('100%')
              .alignItems(HorizontalAlign.Start)
            }
            .layoutWeight(1)
            .scrollBar(BarState.Off)
            .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
            .align(Alignment.Top)
            .width('100%')
            .padding({ left: 18, right: 18, top: 2 })

            Row({ space: 10 }) {
              Text('取消')
                .fontSize(15)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.subColor())
                .textAlign(TextAlign.Center)
                .layoutWeight(1)
                .height(46)
                .backgroundColor(this.fieldBg())
                .border({ width: 1, color: this.dividerColor() })
                .borderRadius(13)
                .onClick(() => {
                  if (!this.saving) {
                    this.closeSheets();
                  }
                })
              Text(this.saving ? '正在保存…' : '添加模型')
                .fontSize(15)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.isDark ? '#9AB6FF' : '#2E6BE6')
                .textAlign(TextAlign.Center)
                .layoutWeight(1.35)
                .height(46)
                .backgroundColor(this.isDark ? 'rgba(46,107,230,0.18)' : 'rgba(46,107,230,0.09)')
                .border({ width: 1, color: this.isDark ? 'rgba(122,156,255,0.34)' : 'rgba(46,107,230,0.24)' })
                .borderRadius(13)
                .opacity(this.saving ? 0.55 : 1)
                .onClick(() => {
                  if (!this.saving) {
                    this.submitAddModel();
                  }
                })
            }
            .width('100%')
            .padding({ left: 18, right: 18, top: 10, bottom: 14 })
          }
          .width('100%')
          .height('100%')
    .padding({ bottom: (this.safeBottomStorage > 0 ? this.safeBottomStorage : 20) + 8 })
  }

  /** 提供商卡片标识：用首字作为稳定视觉锚点，不依赖外部 Logo。 */
  @Builder
  providerAvatar(provider: ProviderRow) {
    Row() {
      Text(provider.name.trim().length > 0 ? provider.name.trim().substring(0, 1).toUpperCase() : 'M')
        .fontSize(20)
        .fontWeight(FontWeight.Bold)
        .fontColor(this.isDark ? '#9AB6FF' : '#2E6BE6')
    }
    .width(46)
    .height(46)
    .justifyContent(FlexAlign.Center)
    .borderRadius(14)
    .backgroundColor(this.isDark ? 'rgba(46,107,230,0.22)' : 'rgba(46,107,230,0.10)')
    .border({ width: 1, color: this.isDark ? 'rgba(122,156,255,0.28)' : 'rgba(46,107,230,0.16)' })
  }

  /** 展开区的提供商元信息小块。 */
  @Builder
  providerMetaTile(label: string, value: string, weight: number) {
    Column({ space: 5 }) {
      Text(label)
        .fontSize(11)
        .fontColor(this.subColor())
        .width('100%')
      Text(value)
        .fontSize(12.5)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.textColor())
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')
    }
    .alignItems(HorizontalAlign.Start)
    .layoutWeight(weight)
    .padding({ left: 12, right: 12, top: 10, bottom: 10 })
    .borderRadius(12)
    .backgroundColor(this.fieldBg())
    .border({ width: 1, color: this.dividerColor() })
  }

  /** 模型行内编辑区：只编辑受管字段，模型 ID 保持只读。 */
  @Builder
  modelEditor(model: ModelRow) {
    Column({ space: 12 }) {
      Row() {
        Text('编辑模型')
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.textColor())
        Blank()
        Text(model.id)
          .fontSize(11)
          .fontColor(this.subColor())
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .constraintSize({ maxWidth: '52%' })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      Column({ space: 5 }) {
        Text('显示名称')
          .fontSize(11.5)
          .fontColor(this.subColor())
          .width('100%')
        TextInput({ text: this.editName, placeholder: model.name })
          .height(40)
          .fontSize(14)
          .padding({ left: 11, right: 11 })
          .fontColor(this.textColor())
          .placeholderColor(this.subColor())
          .backgroundColor(this.fieldBg())
          .border({ width: 1, color: this.dividerColor() })
          .borderRadius(10)
          .onChange((value: string) => {
            this.editName = value;
            this.editError = '';
          })
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)

      Row({ space: 10 }) {
        Column({ space: 5 }) {
          Text('上下文窗口')
            .fontSize(11.5)
            .fontColor(this.subColor())
            .width('100%')
          TextInput({ text: this.editContext, placeholder: '1000000' })
            .height(40)
            .fontSize(14)
            .type(InputType.Number)
            .padding({ left: 11, right: 11 })
            .fontColor(this.textColor())
            .placeholderColor(this.subColor())
            .backgroundColor(this.fieldBg())
            .border({ width: 1, color: this.dividerColor() })
            .borderRadius(10)
            .onChange((value: string) => {
              this.editContext = value;
              this.editError = '';
            })
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        Column({ space: 5 }) {
          Text('最大输出 Token')
            .fontSize(11.5)
            .fontColor(this.subColor())
            .width('100%')
          TextInput({ text: this.editMaxTokens, placeholder: '8192' })
            .height(40)
            .fontSize(14)
            .type(InputType.Number)
            .padding({ left: 11, right: 11 })
            .fontColor(this.textColor())
            .placeholderColor(this.subColor())
            .backgroundColor(this.fieldBg())
            .border({ width: 1, color: this.dividerColor() })
            .borderRadius(10)
            .onChange((value: string) => {
              this.editMaxTokens = value;
              this.editError = '';
            })
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')

      Row({ space: 18 }) {
        Row({ space: 6 }) {
          Text('✓')
            .fontSize(10.5)
            .fontColor('#FFFFFF')
            .width(18)
            .height(18)
            .textAlign(TextAlign.Center)
            .backgroundColor('#2E6BE6')
            .borderRadius(5)
          Text('文本')
            .fontSize(13)
            .fontColor(this.textColor())
        }
        .alignItems(VerticalAlign.Center)

        Row({ space: 6 }) {
          Text(this.editImage ? '✓' : '')
            .fontSize(10.5)
            .fontColor('#FFFFFF')
            .width(18)
            .height(18)
            .textAlign(TextAlign.Center)
            .backgroundColor(this.editImage ? '#2E6BE6' : Color.Transparent)
            .border({ width: 1, color: this.editImage ? '#2E6BE6' : this.dividerColor() })
            .borderRadius(5)
          Text('图片')
            .fontSize(13)
            .fontColor(this.textColor())
        }
        .alignItems(VerticalAlign.Center)
        .onClick(() => {
          this.editImage = !this.editImage;
          this.editError = '';
        })
      }
      .width('100%')

      Row() {
        Text('支持推理')
          .fontSize(13.5)
          .fontColor(this.textColor())
        Blank()
        Toggle({ type: ToggleType.Switch, isOn: this.editReasoning })
          .selectedColor('#2E6BE6')
          .onChange((on: boolean) => {
            this.toggleEditReasoning(on);
          })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      if (this.editReasoning) {
        Column({ space: 8 }) {
          if (this.editReasoningRows.length === 0) {
            Text('当前沿用提供商目录的推理能力；添加档位后会改为显式配置。')
              .fontSize(11.5)
              .lineHeight(17)
              .fontColor(this.subColor())
              .width('100%')
          } else {
            Row() {
              Text('档位')
                .fontSize(11)
                .fontColor(this.subColor())
                .layoutWeight(1)
              Text('API 参数值')
                .fontSize(11)
                .fontColor(this.subColor())
                .layoutWeight(1)
                .textAlign(TextAlign.Center)
              Row().width(26)
            }
            .width('100%')

            ForEach(this.editReasoningRows, (row: ReasoningRowDraft, index: number) => {
              Row({ space: 7 }) {
                Row({ space: 4 }) {
                  Text(this.reasoningLevelLabel(row.level))
                    .fontSize(12.5)
                    .fontColor(this.textColor())
                  Image($r('app.media.ic_dir_chevron_mist'))
                    .width(8)
                    .height(8)
                    .rotate({ angle: 90 })
                    .opacity(0.65)
                }
                .layoutWeight(1)
                .height(36)
                .justifyContent(FlexAlign.Center)
                .backgroundColor(this.fieldBg())
                .border({ width: 1, color: this.dividerColor() })
                .borderRadius(9)
                .bindMenu(this.editReasoningMenu(index))

                TextInput({ text: row.value, placeholder: row.level === 'off' ? '关闭思考' : row.level })
                  .layoutWeight(1)
                  .height(36)
                  .fontSize(12.5)
                  .enabled(row.level !== 'off')
                  .textAlign(TextAlign.Center)
                  .padding({ left: 7, right: 7 })
                  .fontColor(this.textColor())
                  .placeholderColor(this.subColor())
                  .backgroundColor(this.fieldBg())
                  .border({ width: 1, color: this.dividerColor() })
                  .borderRadius(9)
                  .onChange((value: string) => {
                    this.setEditReasoningValue(index, value);
                  })

                Text('×')
                  .fontSize(15)
                  .fontColor(this.subColor())
                  .width(26)
                  .height(26)
                  .textAlign(TextAlign.Center)
                  .onClick(() => {
                    this.removeEditReasoningRow(index);
                  })
              }
              .width('100%')
              .alignItems(VerticalAlign.Center)
            }, (row: ReasoningRowDraft, index: number) => row.level + '-' + index.toString())
          }

          Text('＋ 添加档位')
            .fontSize(12.5)
            .fontColor(this.isDark ? '#9AB6FF' : '#2E6BE6')
            .width('100%')
            .height(36)
            .textAlign(TextAlign.Center)
            .border({ width: 1, color: this.dashEdge(), style: BorderStyle.Dashed })
            .borderRadius(9)
            .onClick(() => {
              this.addEditReasoningRow();
            })
        }
        .width('100%')
      }

      if (this.editError.length > 0) {
        Text(this.editError)
          .fontSize(12)
          .lineHeight(18)
          .fontColor('#FF5A5F')
          .width('100%')
      }

      Row({ space: 9 }) {
        Text('取消')
          .fontSize(13.5)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.subColor())
          .layoutWeight(1)
          .height(38)
          .textAlign(TextAlign.Center)
          .borderRadius(10)
          .border({ width: 1, color: this.dividerColor() })
          .onClick(() => {
            if (!this.saving) {
              this.expandedModelKey = '';
            }
          })
        Text(this.saving ? '正在保存…' : '保存')
          .fontSize(13.5)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.isDark ? '#9AB6FF' : '#2E6BE6')
          .layoutWeight(1)
          .height(38)
          .textAlign(TextAlign.Center)
          .borderRadius(10)
          .backgroundColor(this.isDark ? 'rgba(46,107,230,0.16)' : 'rgba(46,107,230,0.08)')
          .border({ width: 1, color: this.isDark ? 'rgba(122,156,255,0.28)' : 'rgba(46,107,230,0.18)' })
          .opacity(this.saving ? 0.55 : 1)
          .onClick(() => {
            this.submitEditModel();
          })
      }
      .width('100%')
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 12, bottom: 12 })
    .backgroundColor(this.isDark ? 'rgba(255,255,255,0.025)' : 'rgba(16,19,24,0.022)')
    .border({ width: { top: 1 }, color: this.dividerColor() })
  }

  /** 展开区的模型行卡：点击整行展开编辑，默认模型用主题蓝细边突出。 */
  @Builder
  modelRowCard(provider: ProviderRow, model: ModelRow) {
    Column({ space: 0 }) {
      Row({ space: 10 }) {
        Row() {
          Image($r('app.media.cmd_model'))
            .width(17)
            .height(17)
            .objectFit(ImageFit.Contain)
            .opacity(0.88)
        }
        .width(32)
        .height(32)
        .justifyContent(FlexAlign.Center)
        .borderRadius(10)
        .backgroundColor(model.isDefault
          ? (this.isDark ? 'rgba(46,107,230,0.22)' : 'rgba(46,107,230,0.10)')
          : this.fieldBg())
        .border({ width: 1, color: model.isDefault
          ? (this.isDark ? 'rgba(122,156,255,0.30)' : 'rgba(46,107,230,0.18)')
          : this.dividerColor() })

        Column({ space: 3 }) {
          Row({ space: 6 }) {
            Text(model.name)
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.textColor())
              .layoutWeight(1)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            if (model.isDefault) {
              Text('默认')
                .fontSize(10.5)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.isDark ? '#9AB6FF' : '#2E6BE6')
                .backgroundColor(this.isDark ? 'rgba(46,107,230,0.20)' : 'rgba(46,107,230,0.09)')
                .borderRadius(999)
                .padding({ left: 7, right: 7, top: 2, bottom: 2 })
            }
          }
          .width('100%')

          Text(model.id)
            .fontSize(11.5)
            .fontColor(this.subColor())
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')

          if (model.meta.length > 0) {
            Text(model.meta)
              .fontSize(11.5)
              .fontColor(this.subColor())
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .width('100%')
              .margin({ top: 1 })
          }
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Row() {
          Image($r('app.media.trash_red'))
            .width(15)
            .height(15)
            .objectFit(ImageFit.Contain)
        }
        .width(30)
        .height(30)
        .justifyContent(FlexAlign.Center)
        .borderRadius(10)
        .backgroundColor(this.isDark ? 'rgba(255,90,95,0.08)' : 'rgba(255,90,95,0.05)')
        .hitTestBehavior(HitTestMode.Block)
        .onClick(() => {
          this.openDeleteModel(provider.id, provider.name, model);
        })

        Text('›')
          .fontSize(18)
          .fontColor(this.subColor())
          .rotate({ angle: this.expandedModelKey === this.modelEditKey(provider.id, model.id) ? 90 : 0 })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
      .padding(12)
      .onClick(() => {
        this.toggleModelEdit(provider, model);
      })

      if (this.expandedModelKey === this.modelEditKey(provider.id, model.id)) {
        this.modelEditor(model)
      }
    }
    .width('100%')
    .borderRadius(14)
    .backgroundColor(model.isDefault
      ? (this.isDark ? 'rgba(46,107,230,0.08)' : 'rgba(46,107,230,0.035)')
      : (this.isDark ? 'rgba(255,255,255,0.045)' : '#F7F8FA'))
    .border({ width: 1, color: this.expandedModelKey === this.modelEditKey(provider.id, model.id)
      ? (this.isDark ? 'rgba(122,156,255,0.42)' : 'rgba(46,107,230,0.30)')
      : (model.isDefault
        ? (this.isDark ? 'rgba(122,156,255,0.34)' : 'rgba(46,107,230,0.24)')
        : this.dividerColor()) })
    .clip(true)
  }

  /** 提供商卡片：头部保留单一展开入口，展开后使用独立的轻量内容区。 */
  @Builder
  providerCard(provider: ProviderRow) {
    Column({ space: 0 }) {
      Row({ space: 12 }) {
        this.providerAvatar(provider)

        Column({ space: 4 }) {
          Row({ space: 6 }) {
            Text(provider.name)
              .fontSize(18)
              .fontWeight(FontWeight.Bold)
              .fontColor(this.textColor())
              .layoutWeight(1)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            if (provider.custom) {
              Text('自定义')
                .fontSize(10.5)
                .fontColor(this.subColor())
                .border({ width: 1, color: this.dividerColor() })
                .borderRadius(999)
                .padding({ left: 7, right: 7, top: 2, bottom: 2 })
            }
          }
          .width('100%')

          Row({ space: 6 }) {
            Circle({ width: 6, height: 6 })
              .fill(this.providerStatusColor(provider.status))
            Text(provider.apiLabel.length > 0 ? provider.apiLabel : '已配置提供商')
              .fontSize(12)
              .fontColor(this.subColor())
              .layoutWeight(1)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Text('·')
              .fontSize(12)
              .fontColor(this.subColor())
            Text(provider.count.toString() + ' 个模型')
              .fontSize(12)
              .fontColor(this.subColor())
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Row() {
          Image($r('app.media.trash_red'))
            .width(16)
            .height(16)
            .objectFit(ImageFit.Contain)
        }
        .width(32)
        .height(32)
        .justifyContent(FlexAlign.Center)
        .borderRadius(10)
        .backgroundColor(this.isDark ? 'rgba(255,90,95,0.08)' : 'rgba(255,90,95,0.05)')
        .hitTestBehavior(HitTestMode.Block)
        .onClick(() => {
          this.openDeleteProvider(provider);
        })

        Text('›')
          .fontSize(22)
          .fontColor(this.subColor())
          .rotate({ angle: this.expandedId === provider.id ? 90 : 0 })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
      .padding({ left: 16, right: 12, top: 14, bottom: 14 })
      .onClick(() => {
        this.toggleProvider(provider.id);
      })

      if (this.expandedId === provider.id) {
        Column({ space: 14 }) {
          Row({ space: 10 }) {
            this.providerMetaTile('API 协议', provider.apiLabel.length > 0 ? provider.apiLabel : '默认协议', 1)
            this.providerMetaTile('接口地址', provider.baseURL.length > 0 ? provider.baseURL : '默认端点', 1.25)
          }
          .width('100%')

          Column({ space: 10 }) {
            Row() {
              Text('模型列表')
                .fontSize(15.5)
                .fontWeight(FontWeight.Bold)
                .fontColor(this.textColor())
              Text(provider.count.toString())
                .fontSize(11.5)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.subColor())
                .backgroundColor(this.fieldBg())
                .borderRadius(999)
                .padding({ left: 7, right: 7, top: 2, bottom: 2 })
                .margin({ left: 7 })
              Blank()
              Text('获取模型')
                .fontSize(12.5)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.isDark ? '#9AB6FF' : '#2E6BE6')
                .height(32)
                .padding({ left: 12, right: 12 })
                .textAlign(TextAlign.Center)
                .borderRadius(999)
                .backgroundColor(this.isDark ? 'rgba(46,107,230,0.16)' : 'rgba(46,107,230,0.08)')
                .border({ width: 1, color: this.isDark ? 'rgba(122,156,255,0.28)' : 'rgba(46,107,230,0.18)' })
                .onClick(() => {
                  this.openDiscovery(provider);
                })
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)

            if (provider.models.length === 0) {
              Text('这个提供商还没有模型，可获取或手动添加。')
                .fontSize(12.5)
                .fontColor(this.subColor())
                .width('100%')
                .padding({ top: 8, bottom: 8 })
            }

            ForEach(provider.models, (model: ModelRow) => {
              this.modelRowCard(provider, model)
            }, (model: ModelRow) => model.id)

            Row({ space: 7 }) {
              Text('＋')
                .fontSize(17)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.isDark ? '#9AB6FF' : '#2E6BE6')
              Text('添加模型')
                .fontSize(14)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.isDark ? '#9AB6FF' : '#2E6BE6')
            }
            .width('100%')
            .height(46)
            .justifyContent(FlexAlign.Center)
            .backgroundColor(this.isDark ? 'rgba(46,107,230,0.08)' : 'rgba(46,107,230,0.035)')
            .border({ width: 1, color: this.isDark ? 'rgba(122,156,255,0.26)' : 'rgba(46,107,230,0.20)', style: BorderStyle.Dashed })
            .borderRadius(14)
            .onClick(() => {
              this.openAddModel(provider.id, provider.name);
            })
          }
          .width('100%')
        }
        .width('100%')
        .padding({ left: 14, right: 14, top: 14, bottom: 14 })
        .backgroundColor(this.isDark ? 'rgba(255,255,255,0.025)' : 'rgba(16,19,24,0.022)')
        .border({ width: { top: 1 }, color: this.dividerColor() })
      }
    }
    .width('100%')
    .backgroundColor(this.cardBg())
    .border({ width: 1, color: this.isDark ? 'rgba(255,255,255,0.12)' : 'rgba(16,19,24,0.07)' })
    .borderRadius(20)
    .margin({ bottom: 12 })
    .clip(true)
  }

  private scroller: Scroller = new Scroller();

  build() {
    HdsNavDestination() {
      Stack({ alignContent: Alignment.BottomStart }) {
        Column() {
          Scroll(this.scroller) {
            Column({ space: 0 }) {
              if (this.hint.length > 0) {
                Text(this.hint)
                  .fontSize(12.5)
                  .fontColor('#FF9500')
                  .width('100%')
                  .padding({ left: 16, right: 16, top: 8, bottom: 8 })
              }

              if (this.loading) {
                Text('正在读取模型…')
                  .fontSize(13)
                  .fontColor(this.subColor())
                  .width('100%')
                  .textAlign(TextAlign.Center)
                  .padding({ top: 40, bottom: 40 })
              } else if (this.error.length > 0) {
                Text(this.error)
                  .fontSize(13)
                  .fontColor('#FF3B30')
                  .width('100%')
                  .textAlign(TextAlign.Center)
                  .padding({ top: 40, bottom: 12 })
                Text('重试')
                  .fontSize(14)
                  .fontColor('#2E6BE6')
                  .width('100%')
                  .textAlign(TextAlign.Center)
                  .padding({ bottom: 40 })
                  .onClick(() => {
                    this.refresh();
                  })
              } else if (this.providers.length === 0) {
                Text('还没有可配置的模型提供商')
                  .fontSize(14)
                  .fontColor(this.textColor())
                  .width('100%')
                  .textAlign(TextAlign.Center)
                  .padding({ top: 40, bottom: 8 })
                Text('请先在 DSH 客户端 → 设置 → 模型中添加模型提供商，保存后会自动同步到这里。')
                  .fontSize(12.5)
                  .lineHeight(19)
                  .fontColor(this.subColor())
                  .width('100%')
                  .textAlign(TextAlign.Center)
                  .padding({ left: 24, right: 24, bottom: 40 })
              } else {
                Row() {
                  Text('模型提供商')
                    .fontSize(12.5)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(this.subColor())
                    .letterSpacing(0.5)
                  Blank()
                  Text(this.providers.length.toString() + ' 个')
                    .fontSize(12)
                    .fontColor(this.subColor())
                    .margin({ right: 10 })
                  Row() {
                    Text('↻')
                      .fontSize(15)
                      .fontColor(this.subColor())
                  }
                  .width(30)
                  .height(30)
                  .justifyContent(FlexAlign.Center)
                  .border({ width: 1, color: this.dividerColor() })
                  .borderRadius(15)
                  .onClick(() => {
                    this.refresh();
                  })
                }
                .width('100%')
                .padding({ left: 18, right: 18, top: 6, bottom: 8 })

                Column({ space: 0 }) {
                  ForEach(this.providers, (provider: ProviderRow) => {
                    this.providerCard(provider)
                  }, (provider: ProviderRow) => provider.id)
                }
                .width('100%')
                .padding({ left: 16, right: 16 })

                Row() {
                  Row() {
                    Text('＋')
                      .fontSize(18)
                      .fontWeight(FontWeight.Medium)
                      .fontColor('#2E6BE6')
                    Text('添加模型提供商')
                      .fontSize(15.5)
                      .fontWeight(FontWeight.Medium)
                      .fontColor('#2E6BE6')
                      .margin({ left: 6 })
                  }
                  .width('100%')
                  .height(50)
                  .justifyContent(FlexAlign.Center)
                  .backgroundColor(Color.Transparent)
                  .border({ width: 1, color: this.dashEdge(), style: BorderStyle.Dashed })
                  .borderRadius(14)
                  .onClick(() => {
                    this.pageStack.pushPathByName('add-provider', null);
                  })
                }
                .width('100%')
                .padding({ left: 16, right: 16, top: 4 })

                Text('提供商配置与 API Key 会写入 DSH，数据和 DSH 客户端双向同步。')
                  .fontSize(11.5)
                  .lineHeight(18)
                  .fontColor(this.subColor())
                  .width('100%')
                  .padding({ left: 20, right: 20, top: 6 })
                Text('管理已配置提供商的模型；修改会同步到 DSH 客户端。')
                  .fontSize(11.5)
                  .lineHeight(18)
                  .fontColor(this.subColor())
                  .width('100%')
                  .padding({ left: 20, right: 20, top: 4, bottom: 30 })
              }
            }
            .width('100%')
            // 顶部让出导航浮层高度（内容可滚到玻璃导航下方）
            .padding({ top: 56 + (this.safeTopStorage > 0 ? this.safeTopStorage : 38.9) + 4 })
          }
          .layoutWeight(1)
          .align(Alignment.Top)
          .scrollBar(BarState.Off)
          .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
          // 平板/宽屏：设置内容居中一栏（对齐 iOS iPad 设置页）
          .constraintSize({ maxWidth: SETTINGS_MAX_WIDTH })
        }
        .width('100%')
        .height('100%')
        .backgroundColor(this.pageBg())

        // 获取模型：原生玻璃半模态（bindSheet + 系统 ImmersiveMaterial，与设置页诊断弹窗同款）
        Column()
          .width(1)
          .height(1)
          .opacity(0.01)
          .bindSheet($$this.discoverOpen, this.discoverSheet(), {
            height: 620,
            dragBar: false,
            showClose: false,
            preferType: SheetType.BOTTOM,
            backgroundColor: this.immersiveSupported() ? Color.Transparent : (this.isDark ? '#2C2E34' : '#FFFFFF'),
            systemMaterial: this.sheetMaterial()
          })

        // 添加模型：原生玻璃半模态（bindSheet + 系统 ImmersiveMaterial，与设置页诊断弹窗同款）
        Column()
          .width(1)
          .height(1)
          .opacity(0.01)
          .bindSheet($$this.addOpen, this.addSheetBuilder(), {
            height: '85%',
            dragBar: false,
            showClose: false,
            preferType: SheetType.BOTTOM,
            backgroundColor: this.immersiveSupported() ? Color.Transparent : (this.isDark ? '#2C2E34' : '#FFFFFF'),
            systemMaterial: this.sheetMaterial()
          })

        // 删除确认（原生玻璃居中弹窗）
        if (this.deleteOpen) {
          Stack({ alignContent: Alignment.Center }) {
            Column()
              .width('100%')
              .height('100%')
              .backgroundColor('rgba(0,0,0,0.42)')
              .onClick(() => {
                if (!this.saving) {
                  this.closeDelete();
                }
              })
            Column({ space: 0 }) {
              Column({ space: 8 }) {
                Text(this.deleteTitle())
                  .fontSize(16.5)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(this.textColor())
                  .width('100%')
                Text(this.deleteMessage())
                  .fontSize(13)
                  .lineHeight(19)
                  .fontColor(this.subColor())
                  .width('100%')
              }
              .width('100%')
              .alignItems(HorizontalAlign.Start)
              .padding({ left: 18, right: 18, top: 18, bottom: 16 })

              Row() {
                Text('取消')
                  .fontSize(15)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(this.subColor())
                  .layoutWeight(1)
                  .height(42)
                  .textAlign(TextAlign.Center)
                  .borderRadius(10)
                  .border({ width: 1, color: this.dividerColor() })
                  .margin({ right: 8 })
                  .onClick(() => {
                    this.closeDelete();
                  })
                Text('删除')
                  .fontSize(15)
                  .fontWeight(FontWeight.Medium)
                  .fontColor('#FFFFFF')
                  .layoutWeight(1)
                  .height(42)
                  .textAlign(TextAlign.Center)
                  .borderRadius(10)
                  .backgroundColor('#FF3B30')
                  .onClick(() => {
                    this.confirmDelete();
                  })
              }
              .width('100%')
              .padding({ left: 18, right: 18, top: 4, bottom: 16 })
            }
            .width('86%')
            .borderRadius(16)
            .backgroundColor(this.isDark ? 'rgba(44,46,52,0.70)' : 'rgba(255,255,255,0.72)')
            .backgroundBlurStyle(BlurStyle.COMPONENT_THICK, {
              colorMode: this.isDark ? ThemeColorMode.DARK : ThemeColorMode.LIGHT
            })
            .border({ width: 0.5, color: this.isDark ? 'rgba(255,255,255,0.22)' : 'rgba(255,255,255,0.65)' })
            .shadow(appGlassShadow(this.isDark))
          }
          .width('100%')
          .height('100%')
        }

      }
      .width('100%')
      .height('100%')
    }
    .titleBar({
      avoidLayoutSafeArea: true,
      content: { title: { mainTitle: '模型' } },
      style: {
        scrollEffectOpts: {
          enableScrollEffect: true,
          scrollEffectType: ScrollEffectType.GRADIENT_BLUR
        },
        systemMaterialEffect: {
          materialType: hdsMaterial.MaterialType.IMMERSIVE,
          materialLevel: hdsMaterial.MaterialLevel.ADAPTIVE
        },
        originalStyle: { contentStyle: { titleStyle: { mainTitleColor: $r('sys.color.font_primary') }, menuStyle: { iconColor: $r('sys.color.icon_primary'), backgroundColor: $r('sys.color.comp_background_tertiary') } } },
        scrollEffectStyle: { contentStyle: { titleStyle: { mainTitleColor: $r('sys.color.font_primary') }, menuStyle: { iconColor: $r('sys.color.icon_primary'), backgroundColor: $r('sys.color.comp_background_tertiary') } } }
      }
    })
    .bindToScrollable([this.scroller])
    .backgroundColor(this.pageBg())
  }
}

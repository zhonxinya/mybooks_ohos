import { PageScaffold, PrimaryButton, SecondaryButton, SectionTitle, FilterChips, FilterChipItem,
  AiMcpSection, AiSearchEngineSection, AiToolsSection } from '../components';
import { AiService, AiConfig, AiProviderPreset, AiMessage, CONTEXT_LENGTH_OPTIONS } from '../services/AiService';
import { SpeakService } from '../services/SpeakService';
import { AppRouter } from '../utils/AppRouter';
import { REALTIME_TIMBRES, TTS_TIMBRES, timbreLabel, AiVoiceTimbre } from '../services/AiVoiceKit';
import { ErrorFormat } from '../utils/ErrorFormat';
import { logAsyncFailure } from '../utils/AsyncGuard';

/** 思考强度档位：值即 reasoning_effort 透传内容，default 不发字段。 */
const REASONING_EFFORT_OPTIONS: string[] = ['default', 'low', 'medium', 'high'];
const REASONING_EFFORT_LABELS: string[] = ['跟随模型默认', '低', '中', '高'];

/** @Builder 只有传单个对象字面量才是引用传递；标量参数不随 @State 更新，切服务商时输入框会停在旧值。 */
interface AiFieldParams {
  label: string;
  value: string;
  placeholder: string;
  onChange: (v: string) => void;
}

/**
 * AI 模型设置：本地配置，不依赖服务端。
 *
 * 「服务商 / 语音 / MCP / 工具 / 说明」五档 TAB 分开，每档只装本类设置；
 * 各功能单独绑定的服务商/模型在「功能模型」页（pages/AiFeatureModelsPage）。
 */
@Entry
@Component
struct AiSettingsPage {
  @State providerId: string = 'deepseek';
  /** FilterChips 的 selected 是 @Link，必须绑可写状态，不能传函数返回值。 */
  @State providerIndex: number = 0;
  @State providers: AiProviderPreset[] = [];
  /** 「拉取模型」返回的模型 id；空表示还没拉过。 */
  @State modelOptions: string[] = [];
  @State fetchingModels: boolean = false;
  @State baseUrl: string = '';
  @State model: string = '';
  @State apiKey: string = '';
  @State temperature: number = 0.7;
  @State hasKey: boolean = false;
  /** vision 手动覆盖：''=按模型名自动检测。 */
  @State visionOverride: string = '';
  @State contextLength: number = 8;
  @State testing: boolean = false;
  @State testResult: string = '';
  @State testOk: boolean = false;
  @State probingVoice: boolean = false;
  @State autoSpeakOn: boolean = false;
  @State speakEngine: string = 'system';
  @State callMode: string = 'realtime';
  /** 音色：realtime 通话 / 播报 TTS 各一槽（池见 AiVoiceKit）。 */
  @State rtTimbre: string = 'longanqian';
  @State ttsTimbre: string = 'longanhuan_v3.6';
  /** 思考强度：'default'/'low'/'medium'/'high'（见请求体 reasoning_effort）。 */
  @State reasoningEffort: string = 'default';
  /** TAB 档位：0 服务商 / 1 语音 / 2 MCP / 3 工具 / 4 说明。变量名避讳 CustomComponent.tabIndex 属性方法。 */
  @State activeTab: number = 0;
  /** 当前服务商的本地常用模型清单（对话页快切菜单数据源）。 */
  @State providerModels: string[] = [];
  /** 手动添加模型的输入框。 */
  @State newModelName: string = '';
  /** 拉取结果里已勾选、待并入清单的模型 id。 */
  @State pickedModels: string[] = [];

  aboutToAppear(): void {
    this.autoSpeakOn = AiService.loadAutoSpeak();
    this.speakEngine = AiService.loadSpeakEngine();
    this.callMode = AiService.loadCallMode();
    this.rtTimbre = AiService.loadRealtimeTimbre();
    this.ttsTimbre = AiService.loadTtsTimbre();
    this.reasoningEffort = AiService.loadReasoningEffort();
    this.providers = AiService.listEnabledProviders();
    const config: AiConfig = AiService.loadConfig();
    this.providerId = config.providerId;
    this.providerIndex = this.indexOfProvider(config.providerId);
    this.baseUrl = config.baseUrl;
    this.model = config.model;
    this.hasKey = config.hasKey;
    this.temperature = config.temperature;
    this.visionOverride = config.visionOverride;
    this.contextLength = config.contextLength;
    this.providerModels = AiService.loadProviderModels(this.providerId);
    if (!this.hasKey) {
      // 未配置过时给出预设默认值，减少填空
      const preset: AiProviderPreset = AiService.presetOf(this.providerId);
      if (this.baseUrl.length === 0) {
        this.baseUrl = preset.baseUrl;
      }
      if (this.model.length === 0) {
        this.model = preset.model;
      }
    }
  }

  private chips(): FilterChipItem[] {
    const items: FilterChipItem[] = [];
    for (let i = 0; i < this.providers.length; i++) {
      items.push({ label: this.providers[i].name, value: i });
    }
    return items;
  }

  private selectProvider(id: string): void {
    if (this.providerId === id) {
      return;
    }
    this.providerId = id;
    this.providerIndex = this.indexOfProvider(id);
    // 切换服务商时地址/模型回填该服务商自己的槽位（没存过回落预设）；
    // Key 各家不通用，但按服务商分开存过就不用重填
    this.baseUrl = AiService.baseUrlFor(id);
    this.model = AiService.modelFor(id);
    this.apiKey = '';
    this.hasKey = AiService.hasKeyFor(id);
    this.testResult = '';
    this.modelOptions = [];
    this.providerModels = AiService.loadProviderModels(id);
    this.pickedModels = [];
    this.newModelName = '';
  }

  // ———— 本地常用模型清单（对话页快切菜单数据源，按服务商持久化） ————

  /** 手动把一个模型 id 加进清单（去重）。 */
  private addModelToList(): void {
    const name: string = this.newModelName.trim();
    if (name.length === 0) {
      this.toast('请填写模型名称');
      return;
    }
    if (this.providerModels.indexOf(name) >= 0) {
      this.toast('清单里已有该模型');
      return;
    }
    this.providerModels = this.providerModels.concat([name]);
    AiService.saveProviderModels(this.providerId, this.providerModels);
    this.newModelName = '';
  }

  private removeModel(name: string): void {
    this.providerModels = this.providerModels.filter((m: string): boolean => m !== name);
    AiService.saveProviderModels(this.providerId, this.providerModels);
  }

  private isPicked(name: string): boolean {
    return this.pickedModels.indexOf(name) >= 0;
  }

  private togglePick(name: string): void {
    this.pickedModels = this.isPicked(name)
      ? this.pickedModels.filter((m: string): boolean => m !== name)
      : this.pickedModels.concat([name]);
  }

  /** 把拉取列表里勾选的模型并入本地清单（去重后落盘）。 */
  private applyPicked(): void {
    if (this.pickedModels.length === 0) {
      this.toast('还没有勾选模型');
      return;
    }
    const merged: string[] = this.providerModels.slice();
    for (const m of this.pickedModels) {
      if (merged.indexOf(m) < 0) {
        merged.push(m);
      }
    }
    this.providerModels = merged;
    AiService.saveProviderModels(this.providerId, this.providerModels);
    this.pickedModels = [];
    this.toast(`已加入清单，共 ${merged.length} 个`);
  }

  /** 用当前填写的地址与 Key 拉模型列表；Key 留空则回退到该服务商已保存的。 */
  private async fetchModelList(): Promise<void> {
    if (this.fetchingModels) {
      return;
    }
    this.fetchingModels = true;
    this.testResult = '';
    try {
      const ids: string[] = await AiService.fetchModels(this.providerId, this.baseUrl, this.apiKey);
      if (ids.length === 0) {
        this.toast('该服务未返回模型列表');
      } else {
        this.modelOptions = ids;
        this.pickedModels = [];
        this.toast(`获取到 ${ids.length} 个模型，可从下拉选择`);
      }
    } catch (error) {
      this.testOk = false;
      this.testResult = ErrorFormat.message(error);
    } finally {
      this.fetchingModels = false;
    }
  }

  /** 模型下拉数据源：拉取结果优先，未拉取时至少给出当前服务商预设。 */
  private modelSelectItems(): SelectOption[] {
    const ids: string[] = [];
    for (let i = 0; i < this.modelOptions.length; i++) {
      ids.push(this.modelOptions[i]);
    }
    const presetModel: string = AiService.presetOf(this.providerId).model;
    if (ids.length === 0 && presetModel.length > 0 && ids.indexOf(presetModel) < 0) {
      ids.push(presetModel);
    }
    if (this.model.length > 0 && ids.indexOf(this.model) < 0) {
      ids.push(this.model);
    }
    const items: SelectOption[] = [];
    for (let i = 0; i < ids.length; i++) {
      const opt: SelectOption = { value: ids[i] };
      items.push(opt);
    }
    return items;
  }

  private modelSelectIndex(): number {
    const idx: number = this.modelOptions.indexOf(this.model);
    return idx >= 0 ? idx : this.modelOptions.length;
  }

  private contextSelectItems(): SelectOption[] {
    const items: SelectOption[] = [];
    for (let i = 0; i < CONTEXT_LENGTH_OPTIONS.length; i++) {
      const opt: SelectOption = { value: AiService.contextLabel(CONTEXT_LENGTH_OPTIONS[i]) };
      items.push(opt);
    }
    return items;
  }

  private effortItems(): SelectOption[] {
    const items: SelectOption[] = [];
    for (let i = 0; i < REASONING_EFFORT_OPTIONS.length; i++) {
      const opt: SelectOption = { value: REASONING_EFFORT_LABELS[i] };
      items.push(opt);
    }
    return items;
  }

  private indexOfEffort(): number {
    for (let i = 0; i < REASONING_EFFORT_OPTIONS.length; i++) {
      if (REASONING_EFFORT_OPTIONS[i] === this.reasoningEffort) {
        return i;
      }
    }
    return 0;
  }

  private effortLabel(effort: string): string {
    const idx: number = REASONING_EFFORT_OPTIONS.indexOf(effort);
    return idx >= 0 ? REASONING_EFFORT_LABELS[idx] : REASONING_EFFORT_LABELS[0];
  }

  private contextSelectIndex(): number {
    for (let i = 0; i < CONTEXT_LENGTH_OPTIONS.length; i++) {
      if (CONTEXT_LENGTH_OPTIONS[i] === this.contextLength) {
        return i;
      }
    }
    return 1;
  }

  /** 生效的 vision（手动覆盖优先，否则按模型名自动检测）。 */
  private visionOn(): boolean {
    if (this.visionOverride === 'on') {
      return true;
    }
    if (this.visionOverride === 'off') {
      return false;
    }
    return AiService.detectVision(this.model);
  }

  private save(): boolean {
    if (this.baseUrl.trim().length === 0) {
      this.toast('请填写接口地址');
      return false;
    }
    if (this.model.trim().length === 0) {
      this.toast('请填写模型名称');
      return false;
    }
    if (this.apiKey.trim().length === 0 && !this.hasKey) {
      this.toast('请填写 API Key');
      return false;
    }
    try {
      AiService.saveConfig(this.providerId, this.baseUrl, this.model, this.apiKey, this.temperature,
        this.visionOverride, this.contextLength);
      this.hasKey = true;
      this.apiKey = '';
      this.testResult = '';
      AppStorage.setOrCreate('aiConfigVersion', Date.now());
      this.toast('已保存');
      return true;
    } catch (error) {
      this.toast(ErrorFormat.message(error));
      return false;
    }
  }

  /** 真实发一条最短的对话验证连通性：只看配置格式无法暴露地址/Key 错误。 */
  private async test(): Promise<void> {
    if (this.testing) {
      return;
    }
    if (!this.save()) {
      return;
    }
    this.testing = true;
    this.testResult = '';
    try {
      const messages: AiMessage[] = [{ role: 'user', content: '回复「ok」两个字符，不要还有其他内容。' }];
      const reply: string = await AiService.complete(messages, 16);
      this.testOk = reply.length > 0;
      this.testResult = this.testOk ? `连接正常，模型回复：${reply.substring(0, 40)}` : '连接成功但返回为空';
    } catch (error) {
      this.testOk = false;
      this.testResult = ErrorFormat.message(error);
    } finally {
      this.testing = false;
    }
  }

  /** 语音链路探测：按当前播报引擎合成一句并播放（系统引擎在模拟器会报无引擎，可切云端档复测）。 */
  private async probeVoice(): Promise<void> {
    if (this.probingVoice) {
      return;
    }
    this.probingVoice = true;
    this.testResult = '';
    const engineName: string = AiService.loadSpeakEngine() === 'cloud' ? 'Token Plan 云端' : '系统语音';
    try {
      const completed: boolean = await SpeakService.speak('语音链路探测：合成与播放测试。');
      this.testOk = true;
      this.testResult = completed ? `${engineName}链路正常（播放完成）` : `${engineName}链路结束（被打断或提前停止）`;
    } catch (error) {
      this.testOk = false;
      this.testResult = `${engineName}链路失败：${ErrorFormat.message(error)}`;
    } finally {
      this.probingVoice = false;
    }
  }

  private indexOfProvider(id: string): number {
    for (let i = 0; i < this.providers.length; i++) {
      if (this.providers[i].id === id) {
        return i;
      }
    }
    return 0;
  }

  /** 音色 Select 条目：label 展示、按序对应池下标。 */
  private timbreItems(pool: AiVoiceTimbre[]): SelectOption[] {
    const items: SelectOption[] = [];
    for (let i = 0; i < pool.length; i++) {
      items.push({ value: pool[i].label });
    }
    return items;
  }

  private indexOfTimbre(pool: AiVoiceTimbre[], id: string): number {
    for (let i = 0; i < pool.length; i++) {
      if (pool[i].id === id) {
        return i;
      }
    }
    return 0;
  }

  private toast(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: message });
    } catch (_error) {
      // 提示失败不影响主流程
    }
  }

  build() {
    Column() {
      PageScaffold({
        title: 'AI 模型设置',
        showBack: true,
        content: () => {
          this.pageContent();
        },
      });
    }
    .width('100%')
    .height('100%');
  }

  @Builder
  pageContent() {
    Tabs({ index: this.activeTab }) {
      TabContent() {
        this.tabProvider();
      }
      .tabBar('服务商')

      TabContent() {
        this.tabVoice();
      }
      .tabBar('语音')

      TabContent() {
        this.tabMcp();
      }
      .tabBar('MCP')

      TabContent() {
        this.tabTools();
      }
      .tabBar('工具')

      TabContent() {
        this.tabAbout();
      }
      .tabBar('说明')
    }
    // 五档用 Fixed 时每档仅 ~1/5 宽，长标题会被截断成「服务...」；Scrollable 按内容宽排布
    .barMode(BarMode.Scrollable)
    .width('100%')
    .height('100%')
    .onChange((index: number) => this.activeTab = index);
  }

  /** TAB 1 服务商：chips 快切 + 地址 + Key + 模型区 + 保存测试（增删在服务商管理页）。 */
  @Builder
  tabProvider() {
    Scroll() {
      Column({ space: 16 }) {
        Row() {
          Text('服务商管理')
            .fontSize(13)
            .fontColor($r('app.color.text_secondary'));
          Blank();
          Text('›')
            .fontSize(16)
            .fontColor($r('app.color.text_tertiary'));
        }
        .width('100%')
        .onClick(() => AppRouter.pushUrl(this.getUIContext(), { url: 'pages/AiProvidersPage' }));

        SectionTitle({ title: '服务商' });
        Scroll() {
          FilterChips({
            items: this.chips(),
            selected: $providerIndex,
            scrollable: true,
            onChange: (index: number) => this.selectProvider(this.providers[index].id),
          });
        }
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Off)
        .width('100%');

        Column({ space: 12 }) {
          this.field({ label: '接口地址', value: this.baseUrl, placeholder: 'https://api.deepseek.com/v1',
            onChange: (v: string) => this.baseUrl = v });
          Column({ space: 6 }) {
            Text(this.hasKey ? 'API Key（已保存，留空则保持不变）' : 'API Key')
              .fontSize(13)
              .fontColor($r('app.color.text_secondary'))
              .width('100%');
            TextInput({ placeholder: this.hasKey ? '••••••••' : 'sk-...', text: this.apiKey })
              .type(InputType.Password)
              .height(44)
              .onChange((v: string) => this.apiKey = v);
          }
          .width('100%');
        }
        .width('100%')
        .padding($r('app.float.page_padding'))
        .borderRadius($r('app.float.card_radius'))
        .backgroundColor($r('app.color.card_background'));

        this.tabModelParts();

        this.testResultLine();
        this.saveRow();
      }
      .width('100%')
      .padding($r('app.float.page_padding'))
      .alignItems(HorizontalAlign.Start);
    }
    .width('100%')
    .height('100%')
    .align(Alignment.Top);
  }

  /** 模型区内容（#1599 与服务商档合并为一页）：当前模型 + 常用清单管理 + 随机性/上下文/vision。 */
  @Builder
  tabModelParts() {
        SectionTitle({ title: '当前模型' });
        Column({ space: 12 }) {
          Column({ space: 6 }) {
            Row() {
              Text('模型')
                .fontSize(13)
                .fontColor($r('app.color.text_secondary'));
              Blank();
              Text(this.fetchingModels ? '拉取中…' : '拉取模型列表')
                .fontSize(13)
                .fontColor($r('app.color.brand_primary'))
                .onClick(() => {
                  void this.fetchModelList().catch((e: Object) => logAsyncFailure('AiSettingsPage.fetchModelList', e));
                });
            }
            .width('100%');
            TextInput({ placeholder: 'deepseek-chat', text: this.model })
              .height(44)
              .onChange((v: string) => this.model = v);
            Select(this.modelSelectItems())
              .selected(this.modelSelectIndex())
              .value(this.model.length > 0 ? this.model : '选择模型')
              .width('100%')
              .onSelect((index: number, value: string) => this.model = value);
          }
          .width('100%');
        }
        .width('100%')
        .padding($r('app.float.page_padding'))
        .borderRadius($r('app.float.card_radius'))
        .backgroundColor($r('app.color.card_background'));

        SectionTitle({ title: '常用模型清单' });
        Text('对话页顶栏快切用这份清单')
          .fontSize(12)
          .fontColor($r('app.color.text_secondary'))
          .width('100%');
        Column({ space: 12 }) {
          if (this.providerModels.length === 0) {
            Text('清单为空（对话页将临时拉取服务商全量列表）')
              .fontSize(12)
              .fontColor($r('app.color.text_tertiary'))
              .width('100%');
          } else {
            ForEach(this.providerModels, (item: string) => {
              Row({ space: 8 }) {
                Text(item)
                  .fontSize(13)
                  .fontColor($r('app.color.text_primary'))
                  .layoutWeight(1)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis });
                Text(this.model === item ? '使用中' : '')
                  .fontSize(11)
                  .fontColor($r('app.color.brand_primary'));
                Text('删除')
                  .fontSize(12)
                  .fontColor($r('app.color.error'))
                  .onClick(() => {
                    this.removeModel(item);
                  });
              }
              .width('100%');
            }, (item: string) => item)
          }
          Row({ space: 12 }) {
            TextInput({ placeholder: '手动添加模型 id，如 gpt-4o', text: this.newModelName })
              .height(44)
              .layoutWeight(1)
              .onChange((v: string) => this.newModelName = v);
            SecondaryButton({
              label: '添加',
              onTap: () => {
                this.addModelToList();
              },
            });
          }
          .width('100%');

          if (this.modelOptions.length > 0) {
            Text(`拉取到 ${this.modelOptions.length} 个模型，点选后可加入清单：`)
              .fontSize(12)
              .fontColor($r('app.color.text_secondary'))
              .width('100%');
            ForEach(this.modelOptions, (item: string) => {
              Row({ space: 8 }) {
                Text(this.isPicked(item) ? '☑' : '☐')
                  .fontSize(14)
                  .fontColor($r('app.color.brand_primary'));
                Text(item)
                  .fontSize(13)
                  .fontColor($r('app.color.text_secondary'))
                  .layoutWeight(1)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis });
              }
              .width('100%')
              .onClick(() => {
                this.togglePick(item);
              });
            }, (item: string) => item)
            PrimaryButton({
              label: '把勾选项加入清单',
              onTap: () => {
                this.applyPicked();
              },
            }).width('100%');
          }
        }
        .width('100%')
        .padding($r('app.float.page_padding'))
        .borderRadius($r('app.float.card_radius'))
        .backgroundColor($r('app.color.card_background'));

        SectionTitle({ title: '生成参数' });
        Column({ space: 12 }) {
          Column({ space: 6 }) {
            Row() {
              Text('随机性')
                .fontSize(13)
                .fontColor($r('app.color.text_secondary'));
              Blank();
              Text(this.temperature.toFixed(1))
                .fontSize(13)
                .fontColor($r('app.color.text_secondary'));
            }
            .width('100%');
            Slider({ value: this.temperature, min: 0, max: 1.5, step: 0.1 })
              .onChange((value: number) => this.temperature = value);
            Text('低=稳定（摘要），高=发散（推荐）')
              .fontSize(11)
              .fontColor($r('app.color.text_tertiary'))
              .width('100%');
          }
          .width('100%');

          Column({ space: 6 }) {
            Text('上下文长度')
              .fontSize(13)
              .fontColor($r('app.color.text_secondary'))
              .width('100%');
            Select(this.contextSelectItems())
              .selected(this.contextSelectIndex())
              .value(AiService.contextLabel(this.contextLength))
              .width('100%')
              .onSelect((index: number, value: string) => {
                this.contextLength = CONTEXT_LENGTH_OPTIONS[index];
              });
            Text(`对话时携带最近约 ${AiService.contextRounds(this.contextLength)} 轮历史；档位越高越费 token`)
              .fontSize(11)
              .fontColor($r('app.color.text_tertiary'))
              .width('100%');
          }
          .width('100%');

          Column({ space: 6 }) {
            Text('思考强度')
              .fontSize(13)
              .fontColor($r('app.color.text_secondary'))
              .width('100%');
            Select(this.effortItems())
              .selected(this.indexOfEffort())
              .value(this.effortLabel(this.reasoningEffort))
              .width('100%')
              .onSelect((index: number, value: string) => {
                this.reasoningEffort = REASONING_EFFORT_OPTIONS[index];
                AiService.saveReasoningEffort(this.reasoningEffort);
              });
            Text('仅思考型模型生效；默认不干预')
              .fontSize(11)
              .fontColor($r('app.color.text_tertiary'))
              .width('100%');
          }
          .width('100%');

          Column({ space: 6 }) {
            Row() {
              Text('图片能力（发送图片给模型）')
                .fontSize(13)
                .fontColor($r('app.color.text_secondary'));
              Blank();
              Toggle({ type: ToggleType.Switch, isOn: this.visionOn() })
                .onChange((on: boolean) => this.visionOverride = on ? 'on' : 'off');
            }
            .width('100%');
            Row({ space: 8 }) {
              Text(this.visionOverride.length === 0
                ? `按模型名自动检测：${this.visionOn() ? '支持' : '不支持'}`
                : `已手动${this.visionOverride === 'on' ? '开启' : '关闭'}`)
                .fontSize(11)
                .fontColor($r('app.color.text_tertiary'));
              if (this.visionOverride.length > 0) {
                Text('恢复自动')
                  .fontSize(11)
                  .fontColor($r('app.color.brand_primary'))
                  .onClick(() => this.visionOverride = '');
              }
            }
            .width('100%');
          }
          .width('100%');
        }
        .width('100%')
        .padding($r('app.float.page_padding'))
        .borderRadius($r('app.float.card_radius'))
        .backgroundColor($r('app.color.card_background'));
  }

  /** TAB 2 语音：播报引擎/探测/自动播报/通话模式/功能模型入口/音色。 */
  @Builder
  tabVoice() {
    Scroll() {
      Column({ space: 16 }) {
        Row() {
          Text('播报引擎')
            .fontSize(13)
            .fontColor($r('app.color.text_secondary'));
          Blank();
          Select([{ value: '系统语音' }, { value: 'Token Plan 云端语音' }])
            .selected(this.speakEngine === 'cloud' ? 1 : 0)
            .value(this.speakEngine === 'cloud' ? 'Token Plan 云端语音' : '系统语音')
            .font({ size: 13 })
            .onSelect((index: number, value: string) => {
              this.speakEngine = index === 1 ? 'cloud' : 'system';
              AiService.saveSpeakEngine(this.speakEngine);
            });
        }
        .width('100%');

        Text('系统语音离线可播；模拟器无系统引擎，报错时切云端（需 Token Plan）。')
          .fontSize(12)
          .fontColor($r('app.color.text_secondary'))
          .width('100%');

        Row({ space: 12 }) {
          Text('语音能力探测（按当前播报引擎合成+播放）')
            .fontSize(13)
            .fontColor($r('app.color.brand_primary'))
            .onClick(() => {
              void this.probeVoice().catch((e: Object) => logAsyncFailure('AiSettingsPage.probeVoice', e));
            });
          Blank();
          if (this.probingVoice) {
            Text('探测中…')
              .fontSize(12)
              .fontColor($r('app.color.text_secondary'));
          }
        }
        .width('100%');

        this.testResultLine();

        Row() {
          Text('回复自动播报（对话页）')
            .fontSize(13)
            .fontColor($r('app.color.text_secondary'));
          Blank();
          Toggle({ type: ToggleType.Switch, isOn: this.autoSpeakOn })
            .onChange((on: boolean) => {
              this.autoSpeakOn = on;
              AiService.saveAutoSpeak(on);
            });
        }
        .width('100%');

        Row() {
          Text('通话模式')
            .fontSize(13)
            .fontColor($r('app.color.text_secondary'));
          Blank();
          Select([{ value: '实时全双工（可打断）' }, { value: '轮转（一问一答）' }])
            .selected(this.callMode === 'turn' ? 1 : 0)
            .value(this.callMode === 'turn' ? '轮转（一问一答）' : '实时全双工（可打断）')
            .font({ size: 13 })
            .onSelect((index: number, value: string) => {
              this.callMode = index === 1 ? 'turn' : 'realtime';
              AiService.saveCallMode(this.callMode);
            });
        }
        .width('100%');

        Text('实时模式需 Token Plan；轮转模式用「功能模型」绑定的模型逐轮对话。')
          .fontSize(12)
          .fontColor($r('app.color.text_secondary'))
          .width('100%');

        Row() {
          Text('功能模型')
            .fontSize(13)
            .fontColor($r('app.color.text_secondary'));
          Blank();
          Text('›')
            .fontSize(16)
            .fontColor($r('app.color.text_tertiary'));
        }
        .width('100%')
        .onClick(() => AppRouter.pushUrl(this.getUIContext(), { url: 'pages/AiFeatureModelsPage' }));

        Column({ space: 6 }) {
          Text('音色')
            .fontSize(13)
            .fontColor($r('app.color.text_secondary'))
            .width('100%');
          Text('通话中 AI 可自主换音色（会短暂重连）')
            .fontSize(12)
            .fontColor($r('app.color.text_secondary'))
            .width('100%');
          Row() {
            Text('实时通话音色')
              .fontSize(13)
              .fontColor($r('app.color.text_secondary'));
            Blank();
            Select(this.timbreItems(REALTIME_TIMBRES))
              .selected(this.indexOfTimbre(REALTIME_TIMBRES, this.rtTimbre))
              .value(timbreLabel(REALTIME_TIMBRES, this.rtTimbre))
              .font({ size: 13 })
              .onSelect((index: number, value: string) => {
                this.rtTimbre = REALTIME_TIMBRES[index].id;
                AiService.saveRealtimeTimbre(this.rtTimbre);
              });
          }
          .width('100%');
          Row() {
            Text('播报音色')
              .fontSize(13)
              .fontColor($r('app.color.text_secondary'));
            Blank();
            Select(this.timbreItems(TTS_TIMBRES))
              .selected(this.indexOfTimbre(TTS_TIMBRES, this.ttsTimbre))
              .value(timbreLabel(TTS_TIMBRES, this.ttsTimbre))
              .font({ size: 13 })
              .onSelect((index: number, value: string) => {
                this.ttsTimbre = TTS_TIMBRES[index].id;
                AiService.saveTtsTimbre(this.ttsTimbre);
              });
          }
          .width('100%');
        }
        .width('100%');
      }
      .width('100%')
      .padding($r('app.float.page_padding'))
      .alignItems(HorizontalAlign.Start);
    }
    .width('100%')
    .height('100%')
    .align(Alignment.Top);
  }

  /** TAB 3 MCP：百炼服务开关+探测（AiMcpSection）+ 搜索引擎配置（AiSearchEngineSection）。 */
  @Builder
  tabMcp() {
    Scroll() {
      Column({ space: 16 }) {
        AiMcpSection();
        Divider().color($r('app.color.divider')).strokeWidth(0.5);
        AiSearchEngineSection();
      }
      .width('100%')
      .padding($r('app.float.page_padding'))
      .alignItems(HorizontalAlign.Start);
    }
    .width('100%')
    .height('100%')
    .align(Alignment.Top);
  }

  /** TAB 4 工具：按用途分组的工具清单（AiToolsSection 自持状态）。 */
  @Builder
  tabTools() {
    Scroll() {
      Column() {
        AiToolsSection();
      }
      .width('100%')
      .padding($r('app.float.page_padding'))
      .alignItems(HorizontalAlign.Start);
    }
    .width('100%')
    .height('100%')
    .align(Alignment.Top);
  }

  /** TAB 5 说明：灵魂入口、使用说明、打开助手。 */
  @Builder
  tabAbout() {
    Scroll() {
      Column({ space: 16 }) {
        Row() {
          Text('灵魂与记忆')
            .fontSize(13)
            .fontColor($r('app.color.text_secondary'));
          Text('人格设定 · 跨对话记忆')
            .fontSize(11)
            .fontColor($r('app.color.text_tertiary'))
            .margin({ left: 8 });
          Blank();
          Text('›')
            .fontSize(16)
            .fontColor($r('app.color.text_tertiary'));
        }
        .width('100%')
        .padding($r('app.float.page_padding'))
        .borderRadius($r('app.float.card_radius'))
        .backgroundColor($r('app.color.card_background'))
        .onClick(() => AppRouter.pushUrl(this.getUIContext(), { url: 'pages/AiPersonaPage' }));

        Column({ space: 8 }) {
          Text('说明')
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.text_primary'))
            .width('100%');
          Text('• 配置只存在本机，API Key 保存在系统关键资产存储（Asset Store），不会上传到本项目服务端。')
            .fontSize(12)
            .fontColor($r('app.color.text_secondary'))
            .width('100%');
          Text('• 兼容任何 OpenAI 协议服务（OpenAI/DeepSeek/通义/Ollama/OpenCode 等）。')
            .fontSize(12)
            .fontColor($r('app.color.text_secondary'))
            .width('100%');
          Text('• 接口地址填到 /v1 层即可，程序会自动补 /chat/completions。')
            .fontSize(12)
            .fontColor($r('app.color.text_secondary'))
            .width('100%');
        }
        .width('100%')
        .padding($r('app.float.page_padding'))
        .borderRadius($r('app.float.card_radius'))
        .backgroundColor($r('app.color.card_background'));

        SecondaryButton({
          label: '打开 AI 助手',
          onTap: () => AppRouter.pushUrl(this.getUIContext(), { url: 'pages/AiAssistantPage' }),
        });
      }
      .width('100%')
      .padding($r('app.float.page_padding'))
      .alignItems(HorizontalAlign.Start);
    }
    .width('100%')
    .height('100%')
    .align(Alignment.Top);
  }

  /** 保存/测试结果行（本档内服务商与模型区共用同一状态）。 */
  @Builder
  testResultLine() {
    if (this.testResult.length > 0) {
      Text(this.testResult)
        .fontSize(12)
        .fontColor(this.testOk ? $r('app.color.success') : $r('app.color.error'))
        .width('100%');
    }
  }

  @Builder
  saveRow() {
    Row({ space: 12 }) {
      PrimaryButton({
        label: this.testing ? '测试中…' : '保存并测试',
        buttonEnabled: !this.testing,
        onTap: () => {
          void this.test().catch((e: Object) => logAsyncFailure('AiSettingsPage.test', e));
        },
      }).layoutWeight(1);
      SecondaryButton({
        label: '仅保存',
        buttonEnabled: !this.testing,
        onTap: () => {
          this.save();
        },
      }).layoutWeight(1);
    }
    .width('100%');
  }

  @Builder
  field(params: AiFieldParams) {
    Column({ space: 6 }) {
      Text(params.label)
        .fontSize(13)
        .fontColor($r('app.color.text_secondary'))
        .width('100%');
      TextInput({ placeholder: params.placeholder, text: params.value })
        .height(44)
        .onChange((v: string) => params.onChange(v));
    }
    .width('100%');
  }
}

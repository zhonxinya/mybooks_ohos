// 用例组 8：MCP 客户端/执行/集成 + 灵魂管理页（拆分自 check_ai_assistant.mjs，用例体原样）
import assert from 'node:assert/strict';
import { join } from 'node:path';
import { test, state, settingsDefaults, enc, rtB64, deferred, tick, flush } from './base.mjs';
import { dir, read, ETS, ROOT } from './paths.mjs';

export function register(ctx) {
  const { load, deps, RealAiService, RealAiTools, parseToolBookLines, toolsState, mdParseBlocks, mdParseInline, AI_SKILLS, AiAssistantPage, AiBookPanelPage, AiRecommendPage, AiSettingsPage, AiPersonaPage, AiPersona, DEFAULT_SOUL, AiChatStore, personaState, MetaSearchService, NovelMetaService, resetSettings, settingsPage, chat, reappear, RealFnConnect, fnKitState } = ctx;
  test('MCP 客户端：内置六家握手合并（含开源免 Key 两家）、SSE 解析、单家降级与会话缓存', async () => {
    const { McpService } = await load('RealMcp');
    McpService.reset();
    // #1613 新语义：百炼家也需各自填 Key（不复用服务商 Key）；#1661 开源家 dwiki/ctx7 免 Key
    for (const t of ['es', 'ws', 'wf', 'sg']) { McpService.setApiKey(t, 'sk-sp-test'); }
    deps.state.requests.length = 0;
    deps.state.rcpResponses.length = 0;
    const ok = (sid) => ({ statusCode: 200, headers: { 'mcp-session-id': sid },
      body: enc(JSON.stringify({ jsonrpc: '2.0', id: 1, result: { protocolVersion: '2025-03-26' } })) });
    const notify = { statusCode: 202, headers: {}, body: enc('') };
    const esList = { statusCode: 200, headers: {}, body: enc(
      'event: message\ndata: ' + JSON.stringify({ jsonrpc: '2.0', id: 2, result: { tools: [
        { name: 'bailian_web_search', description: '联网搜索', inputSchema: { properties: { query: { type: 'string' } }, required: ['query'] } },
      ] } }) + '\n\n') };
    const wsList = { statusCode: 200, headers: {}, body: enc(JSON.stringify({ jsonrpc: '2.0', id: 2, result: { tools: [
      { name: 'web_search', description: '网页搜索', inputSchema: { type: 'object', properties: { query: { type: 'string' } } } },
    ] } })) };
    const wfList = { statusCode: 200, headers: {}, body: enc(JSON.stringify({ jsonrpc: '2.0', id: 2, result: { tools: [
      { name: 'web_extractor', description: '网页抽取', inputSchema: { type: 'object', properties: { url: { type: 'string' } } } },
    ] } })) };
    const dwikiList = { statusCode: 200, headers: {}, body: enc(JSON.stringify({ jsonrpc: '2.0', id: 2, result: { tools: [
      { name: 'ask_wiki_question', description: '仓库问答', inputSchema: { type: 'object', properties: { repoName: { type: 'string' } } } },
    ] } })) };
    const ctx7List = { statusCode: 200, headers: {}, body: enc(JSON.stringify({ jsonrpc: '2.0', id: 2, result: { tools: [
      { name: 'resolve-library-id', description: '库检索', inputSchema: { type: 'object', properties: { libraryName: { type: 'string' } } } },
    ] } })) };
    const badKey = { statusCode: 401, headers: {}, body: enc('{"code":"InvalidApiKey","message":"Invalid API-key provided."}') };
    // 并行发起顺序=登记序（es,ws,wf,sg,dwiki,ctx7）：init×6 → notify×5（sg 已死）→ list×5；sg 401 降级
    deps.state.rcpResponses.push(ok('sid-es'), ok('sid-ws'), ok('sid-wf'), badKey, ok('sid-dw'), ok('sid-c7'),
      notify, notify, notify, notify, notify, esList, wsList, wfList, dwikiList, ctx7List);
    const tools = await McpService.ensureToolset('sk-sp-test');
    assert.equal(tools.length, 5, '单家失败静默跳过，其余保留（含两家开源）');
    assert.equal(tools[0].function.name, 'mcp_es_bailian_web_search');
    assert.equal(tools[1].function.name, 'mcp_ws_web_search');
    assert.equal(tools[2].function.name, 'mcp_wf_web_extractor');
    assert.equal(tools[3].function.name, 'mcp_dwiki_ask_wiki_question', '开源家工具同样前缀挂载');
    assert.equal(tools[4].function.name, 'mcp_ctx7_resolve-library-id');
    assert.equal(tools[0].function.parameters.type, 'object', 'inputSchema 缺 type 时强制补齐');
    const req0 = deps.state.requests[0];
    assert.ok(req0.url.includes('/mcps/EnhancedSearch/mcp'));
    assert.equal(req0.headers['Authorization'], 'Bearer sk-sp-test');
    assert.ok(req0.headers['Accept'].includes('text/event-stream'));
    // 开源免 Key 家：init 请求（登记序第 5/6）不带 Authorization
    const reqDw = deps.state.requests[4];
    assert.ok(reqDw.url.includes('mcp.deepwiki.com'));
    assert.equal(reqDw.headers['Authorization'], undefined, '免 Key 家不发 Authorization');
    // list 请求带 initialize 响应的会话头
    const listEs = deps.state.requests.find((r) => r.content.includes('tools/list') && r.url.includes('EnhancedSearch'));
    assert.equal(listEs.headers['mcp-session-id'], 'sid-es');
    const before = deps.state.requests.length;
    const again = await McpService.ensureToolset('sk-sp-test');
    assert.equal(again.length, 5);
    assert.equal(deps.state.requests.length, before, '缓存命中零请求');
    // Key 变化 + reset 都要重新握手
    deps.state.rcpResponses.push(ok('a'), ok('b'), ok('c'), badKey, ok('d'), ok('e'),
      notify, notify, notify, notify, notify, esList, wsList, wfList, dwikiList, ctx7List);
    await McpService.ensureToolset('sk-sp-other');
    assert.ok(deps.state.requests.length > before, '换 Key 强制重握手');
    McpService.reset();
    // #1613 新语义：门控只看「是否至少一家启用且可用」；#1661 开源家免 Key 即可用
    assert.equal(McpService.enabledFor(), true, '已配 Key 的启用家 → 启用');
    for (const t of ['es', 'ws', 'wf', 'sg']) { McpService.setApiKey(t, ''); }
    assert.equal(McpService.enabledFor(), true, '百炼全无 Key 仍启用：开源家免 Key');
    McpService.setServerEnabled('dwiki', false);
    McpService.setServerEnabled('ctx7', false);
    assert.equal(McpService.enabledFor(), false, '开源家也禁用 → 全不可用');
    McpService.setServerEnabled('dwiki', true);
    McpService.setServerEnabled('ctx7', true);
    for (const t of ['es', 'ws', 'wf', 'sg']) { McpService.setApiKey(t, 'sk-sp-x'); }
    assert.equal(McpService.isMcpTool('mcp_es_x'), true);
    assert.equal(McpService.isMcpTool('mcp_ws_x'), true, '第四家前缀同样路由');
    assert.equal(McpService.isMcpTool('search_books'), false);
    assert.equal(McpService.labelOf('mcp_wf_x'), '百炼网页解析');
    assert.equal(McpService.labelOf('mcp_ws_x'), '百炼联网搜索');
    deps.state.requests.length = 0;
    deps.state.rcpResponses.length = 0;
  });

  test('MCP 执行：tools/call 内容拼接、isError、非法参数与坏会话重试', async () => {
    const { McpService } = await load('RealMcp');
    McpService.reset();
    for (const t of ['es', 'ws', 'wf', 'sg']) { McpService.setApiKey(t, 'k'); }
    deps.state.requests.length = 0;
    deps.state.rcpResponses.length = 0;
    const init = { statusCode: 200, headers: { 'mcp-session-id': 'sid1' },
      body: enc('{"jsonrpc":"2.0","id":1,"result":{}}') };
    const notify = { statusCode: 202, headers: {}, body: enc('') };
    const list = { statusCode: 200, headers: {}, body: enc(JSON.stringify({ jsonrpc: '2.0', id: 2, result: { tools: [
      { name: 'search', description: 's', inputSchema: { type: 'object', properties: {} } },
    ] } })) };
    const bad = { statusCode: 401, headers: {}, body: enc('{"code":"InvalidApiKey","message":"nope"}') };
    // 六家并行：init-es, init-ws(败), init-wf(败), init-sg(败), init-dwiki, init-ctx7,
    // notify×3（es/dwiki/ctx7）, list×3
    deps.state.rcpResponses.push(init, bad, bad, bad, init, init, notify, notify, notify, list, list, list);
    await McpService.ensureToolset('k');
    assert.equal(deps.state.requests.length, 12, 'es+开源全握手、ws/wf/sg init 即败');
    // 正常调用：多段 text 拼接
    deps.state.rcpResponses.push({ statusCode: 200, headers: {}, body: enc(JSON.stringify({
      jsonrpc: '2.0', id: 3, result: { content: [{ type: 'text', text: '第一段' }, { type: 'image' }, { type: 'text', text: '第二段' }] } })) });
    const text = await McpService.callTool('mcp_es_search', '{"q":"三体"}');
    assert.equal(text, '第一段\n第二段');
    const call = deps.state.requests[deps.state.requests.length - 1];
    assert.ok(call.content.includes('"name":"search"'), '剥前缀还原服务端原名');
    assert.ok(call.content.includes('{"q":"三体"}'), 'arguments JSON 原样透传');
    assert.equal(call.headers['mcp-session-id'], 'sid1', '会话头续用');
    // isError 前缀
    deps.state.rcpResponses.push({ statusCode: 200, headers: {}, body: enc(JSON.stringify({
      jsonrpc: '2.0', id: 3, result: { isError: true, content: [{ type: 'text', text: '配额用尽' }] } })) });
    assert.ok((await McpService.callTool('mcp_es_search', '{}')).startsWith('MCP 工具返回错误：'));
    // 非法参数 JSON：不发请求
    assert.ok((await McpService.callTool('mcp_es_search', '{bad')).includes('合法 JSON'));
    // 未知工具/空 Key 容错
    assert.ok((await McpService.callTool('mcp_zz_x', '{}')).includes('未知'));
    // 直接清槽位（不调 setApiKey，避免 reset 缓存打乱后续响应队列顺序）
    deps.state.store.delete('s:ai_mcp_key_es');
    assert.ok((await McpService.callTool('mcp_es_search', '{}')).includes('未配置'));
    deps.state.store.set('s:ai_mcp_key_es', 'k');
    // 开源免 Key 家：callTool 不因缺 Key 拒绝（#1661）
    deps.state.rcpResponses.push({ statusCode: 200, headers: {}, body: enc(JSON.stringify({
      jsonrpc: '2.0', id: 3, result: { content: [{ type: 'text', text: '匿名可用' }] } })) });
    assert.equal(await McpService.callTool('mcp_dwiki_search', '{}'), '匿名可用');
    const dwCall = deps.state.requests[deps.state.requests.length - 1];
    assert.equal(dwCall.headers['Authorization'], undefined, '免 Key 家调用不发 Authorization');
    // 会话失效：error → 重新握手 → 重试成功（es 无 sg：init/notify/list + call）
    deps.state.rcpResponses.push(
      { statusCode: 200, headers: {}, body: enc('{"jsonrpc":"2.0","id":3,"error":{"code":-32001,"message":"session expired"}}') },
      { statusCode: 200, headers: { 'mcp-session-id': 'sid2' }, body: enc('{"jsonrpc":"2.0","id":1,"result":{}}') },
      notify, list,
      { statusCode: 200, headers: {}, body: enc(JSON.stringify({ jsonrpc: '2.0', id: 3, result: { content: [{ type: 'text', text: '重试成功' }] } })) });
    assert.equal(await McpService.callTool('mcp_es_search', '{}'), '重试成功');
    const retry = deps.state.requests[deps.state.requests.length - 1];
    assert.equal(retry.headers['mcp-session-id'], 'sid2', '重握手后用新会话');
    McpService.reset();
    deps.state.requests.length = 0;
    deps.state.rcpResponses.length = 0;
  });

  test('MCP 集成：chatStream 第四参并入 tools，回路 mcp_ 路由执行并回填', async () => {
    const RealAiService = (await load('RealAiService')).AiService;
    const { McpService } = await load('RealMcp');
    deps.state.store.clear();
    deps.state.chatCalls.length = 0;
    deps.state.requests.length = 0;
    deps.state.rcpResponses.length = 0;
    deps.state.chatStreamRounds = null;
    RealAiService.saveConfig('deepseek', 'https://api.deepseek.com/v1', 'deepseek-chat', 'sk-d', 0.5);
    // #1613：内置家需自填 Key（不再复用服务商 Key）
    McpService.setApiKey('es', 'sk-mcp-es');
    const fake = { type: 'function', function: { name: 'mcp_es_probe', description: 'd',
      parameters: { type: 'object', properties: {} } } };
    const handlers = { onDelta: () => {}, onDone: () => {}, onError: () => {},
      onTool: () => {}, onToolResult: () => {} };
    // 1) 不传 mcp：只挂内置工具（计数取实际值做基线，工具增删不破坏本用例）
    RealAiService.chatStream([{ role: 'user', content: 'x' }], handlers, 2048);
    const baseN = deps.state.chatCalls[0].body.tools.length;
    assert.ok(baseN >= 27, '内置工具集基线');
    // 2) 传 mcp：基线+1 且末位为 mcp 工具
    deps.state.chatCalls.length = 0;
    RealAiService.chatStream([{ role: 'user', content: 'x' }], handlers, 2048, [fake]);
    const tools2 = deps.state.chatCalls[0].body.tools;
    assert.equal(tools2.length, baseN + 1);
    assert.equal(tools2[baseN].function.name, 'mcp_es_probe');
    // 3) 回路路由：模型调 mcp_es_probe → 走 McpService（rcp mock 握手+执行），结果回填 tool 消息
    deps.state.chatCalls.length = 0;
    deps.state.chatStreamRounds = [
      [{ choices: [{ delta: { tool_calls: [{ index: 0, id: 'c9',
        function: { name: 'mcp_es_probe', arguments: '{"q":"x"}' } }] } }] }],
      [{ choices: [{ delta: { content: '整合完毕' } }] }],
    ];
    const init = { statusCode: 200, headers: { 'mcp-session-id': 'sidm' }, body: enc('{"jsonrpc":"2.0","id":1,"result":{}}') };
    const notify = { statusCode: 202, headers: {}, body: enc('') };
    const list = { statusCode: 200, headers: {}, body: enc(JSON.stringify({ jsonrpc: '2.0', id: 2, result: { tools: [
      { name: 'probe', description: 'd', inputSchema: { type: 'object', properties: {} } },
    ] } })) };
    // callTool 单家串行：init→notify→list→tools/call
    deps.state.rcpResponses.push(init, notify, list,
      { statusCode: 200, headers: {}, body: enc(JSON.stringify({ jsonrpc: '2.0', id: 3,
        result: { content: [{ type: 'text', text: 'MCP 返回内容' }] } })) });
    const done = [];
    RealAiService.chatStream([{ role: 'user', content: '查一下' }],
      { onDelta: () => {}, onDone: (t) => done.push(t), onError: (e) => done.push('ERR ' + e),
        onTool: () => {}, onToolResult: () => {} }, 2048, [fake]);
    await flush();
    assert.deepEqual(done, ['整合完毕']);
    const msgs = deps.state.chatCalls[1].body.messages;
    const toolMsg = msgs.find((m) => m.role === 'tool');
    assert.ok(toolMsg !== undefined, '须回填 tool 结果消息');
    assert.equal(toolMsg.content, 'MCP 返回内容');
    assert.equal(toolMsg.tool_call_id, 'c9');
    const called = deps.state.requests.filter((r) => r.content && r.content.includes('tools/call'));
    assert.equal(called.length, 1, '恰发一次 tools/call');
    deps.state.chatStreamRounds = null;
    deps.state.chatCalls.length = 0;
    deps.state.requests.length = 0;
    deps.state.rcpResponses.length = 0;
  });

  test('灵魂管理页：灵魂保存/恢复默认，手动补记与删除记忆', () => {
    personaState.files.clear();
    const page = new AiPersonaPage();
    page.aboutToAppear();
    assert.equal(page.soul, DEFAULT_SOUL);
    page.soul = '自定义人格';
    page.onSaveSoul();
    assert.equal(personaState.files.get('/stub-files/ai_soul/SOUL.md'), '自定义人格');
    assert.equal(state.lastToast, '灵魂已保存，下次对话生效');
    page.newMemory = '喜欢科幻';
    page.onAddMemory();
    assert.deepEqual(page.memories, ['喜欢科幻']);
    page.onRemoveMemory(0);
    assert.deepEqual(page.memories, []);
    page.onResetSoul();
    assert.equal(page.soul, DEFAULT_SOUL);
  });

  test('MCP 每家开关：默认开、禁用家不握手与调用防御、切换即时失效缓存', async () => {
    const { McpService } = await load('RealMcp');
    McpService.reset();
    for (const t of ['es', 'ws', 'wf', 'sg']) { McpService.setApiKey(t, 'sk-sp-x'); }
    // 本用例聚焦百炼四家开关拓扑：开源两家先禁用（其免 Key 默认可用会搅乱队列）
    McpService.setServerEnabled('dwiki', false);
    McpService.setServerEnabled('ctx7', false);
    McpService.reset();
    deps.state.requests.length = 0;
    deps.state.rcpResponses.length = 0;
    assert.equal(McpService.isServerEnabled('es'), true, '未设置=启用（默认行为不变）');
    assert.equal(McpService.serverList().length, 6, '内置六家登记');
    const ok = (sid) => ({ statusCode: 200, headers: { 'mcp-session-id': sid },
      body: enc(JSON.stringify({ jsonrpc: '2.0', id: 1, result: { protocolVersion: '2025-03-26' } })) });
    const notify = { statusCode: 202, headers: {}, body: enc('') };
    const list = (name) => ({ statusCode: 200, headers: {}, body: enc(JSON.stringify(
      { jsonrpc: '2.0', id: 2, result: { tools: [{ name, description: 'd',
        inputSchema: { type: 'object', properties: {} } }] } })) });
    // 关 es：工具集不含、握手零请求（并行队列序=登记序跳过 es：ws,wf,sg）
    McpService.setServerEnabled('es', false);
    deps.state.rcpResponses.push(ok('w'), ok('f'), ok('g'), notify, notify, notify,
      list('web_search'), list('web_extractor'), list('speech_generate_text'));
    const tools = await McpService.ensureToolset('sk-sp-x');
    assert.equal(tools.length, 3);
    assert.ok(!tools.some((t) => t.function.name.startsWith('mcp_es_')), '禁用家不挂载');
    assert.equal(deps.state.requests.filter((r) => r.url.includes('EnhancedSearch')).length, 0,
      '禁用家零请求');
    // 模型幻觉调用禁用家：文案拒绝，不发请求
    const before = deps.state.requests.length;
    const denied = await McpService.callTool('mcp_es_bailian_web_search', '{"query":"x"}');
    assert.ok(denied.includes('禁用'), denied);
    assert.equal(deps.state.requests.length, before, '禁用家调用不触网');
    // 重新启用：setServerEnabled 已 reset 缓存，本轮握手含 es
    McpService.setServerEnabled('es', true);
    deps.state.rcpResponses.push(ok('e'), ok('w2'), ok('f2'), ok('g2'),
      notify, notify, notify, notify,
      list('bailian_web_search'), list('web_search'), list('web_extractor'), list('speech_generate_text'));
    const back = await McpService.ensureToolset('sk-sp-x');
    assert.equal(back.length, 4);
    assert.equal(back[0].function.name, 'mcp_es_bailian_web_search');
    // 摘要文案：禁用家标「已禁用」
    McpService.setServerEnabled('sg', false);
    assert.ok(McpService.summaryBrief().includes('百炼语音转写：已禁用'));
    McpService.setServerEnabled('sg', true);
    McpService.reset();
    deps.state.store.clear();
    deps.state.requests.length = 0;
    deps.state.rcpResponses.length = 0;
  });

  test('MCP 可新增服务（#1613）：自定义家落库、自带 Key 独立鉴权、tag 去重、删除清 Key', async () => {
    const { McpService } = await load('RealMcp');
    McpService.reset();
    deps.state.store.clear();
    // 门控断言聚焦自定义家：开源两家先禁用，否则免 Key 常态会让 enabledFor 恒真
    McpService.setServerEnabled('dwiki', false);
    McpService.setServerEnabled('ctx7', false);
    // 内置六家仍在，自定义家初始为空
    assert.equal(McpService.serverList().length, 6);
    // 新增：名称归一化 tag、落库、自带 Key
    const s1 = McpService.addServer('我的搜索 服务', 'https://mcp.example.com/mcp', 'sk-mcp-1');
    assert.equal(s1.tag, 'srv', '中文名归一为空 → srv');
    assert.equal(McpService.serverList().length, 7);
    assert.equal(McpService.apiKeyFor(s1), 'sk-mcp-1', '自定义家用自己 Key');
    assert.equal(McpService.hasApiKey(s1), true, '有 Key 即算已配');
    // 同名再建：tag 去重加序号
    const s2 = McpService.addServer('我的搜索 服务', 'https://mcp2.example.com/mcp', '');
    assert.equal(s2.tag, 'srv2', '重名加序号');
    // 持久化往返：新实例读回自定义家
    assert.equal(McpService.serverList().length, 8);
    // 内置家不走自定义 Key 槽
    const builtin = McpService.serverList().find((s) => s.tag === 'es');
    assert.equal(McpService.apiKeyFor(builtin), '', '内置家不回落服务商 Key，需单独填写');
    // 编辑：改 URL/Key，不动 tag
    assert.equal(McpService.updateServer('srv', '我的搜索 服务', 'https://mcp-new.example.com/mcp', 'sk-mcp-2'), true);
    const edited = McpService.serverList().find((s) => s.tag === 'srv');
    assert.equal(edited.url, 'https://mcp-new.example.com/mcp');
    assert.equal(McpService.apiKeyFor(edited), 'sk-mcp-2', 'Key 已更新');
    // 内置家不可改/不可删
    assert.equal(McpService.updateServer('es', 'x', 'y', ''), false);
    assert.equal(McpService.removeServer('es'), false);
    // 删除自定义家：连带清 Key 与启用开关
    assert.equal(McpService.removeServer('srv'), true);
    assert.equal(McpService.serverList().some((s) => s.tag === 'srv'), false);
    assert.equal(deps.state.store.has('s:ai_mcp_key_srv'), false, 'Key 一并清除');
    // 名称/URL 空 → 抛错
    assert.throws(() => McpService.addServer('', 'https://x/mcp', ''), /不能为空/);
    assert.throws(() => McpService.addServer('名', '', ''), /不能为空/);
    // 自定义家自带 Key 时，非 Token Plan 服务商也能启用 MCP（srv2 无 Key，先给它补一个）
    McpService.setApiKey('srv2', 'sk-mcp-3');
    assert.equal(McpService.enabledFor(), true, '自定义家有 Key 即启用');
    McpService.removeServer('srv2');
    assert.equal(McpService.enabledFor(), false, '删完后回到不启用');
    McpService.reset();
    deps.state.store.clear();
  });

  test('AI 代配置 MCP（#1613）：add_mcp_server 工具定义、写工具确认、执行落库不回显 Key', async () => {
    const AiTools = ctx.RealAiTools;
    const { McpService } = await load('RealMcp');
    deps.state.store.clear();
    McpService.reset();
    // 工具已进全集，且在中间位置（网关丢末项护栏）
    const defs = AiTools.definitions();
    const idx = defs.findIndex((d) => d.function.name === 'add_mcp_server');
    assert.ok(idx >= 0, '工具已注册');
    assert.ok(idx < defs.length - 1, '不在末位（网关丢末项）');
    // 写工具：readonly 不出现、需确认
    assert.equal(AiTools.needsConfirm('add_mcp_server'), true, '写工具须过确认闸门');
    assert.equal(AiTools.definitions('readonly').some((d) => d.function.name === 'add_mcp_server'), false);
    // 执行：落库 + 文案不回显 Key
    const out = await AiTools.execute('add_mcp_server',
      JSON.stringify({ label: 'AI 配的服务', url: 'https://ai.example.com/mcp', api_key: 'sk-secret-xyz' }), 'c1');
    assert.ok(out.includes('已新增 MCP 服务'), out);
    assert.equal(out.includes('sk-secret-xyz'), false, '文案不回显 Key（会落盘）');
    const added = McpService.serverList().find((s) => s.url === 'https://ai.example.com/mcp');
    assert.ok(added !== undefined, '已落库');
    assert.equal(McpService.apiKeyFor(added), 'sk-secret-xyz', 'Key 已存 secure 槽');
    // 缺 URL：失败文案而非抛异常
    const bad = await AiTools.execute('add_mcp_server', JSON.stringify({ label: '只有名字' }), 'c2');
    assert.ok(bad.includes('失败'), bad);
    deps.state.store.clear();
    McpService.reset();
  });

  // 显式「重新登录」回归：loginByFnId 在 sessionOk=true 时幂等短路，既不校验
  // 也不保存新密码——改密后自动重登会一直拿旧凭据失败。修复=configure + loginDirect。
  test('FN 显式登录必须真实认证（改密后下次自动登录取新凭据）', async () => {
    fnKitState.reset();
    await RealFnConnect.login('box', 'user', 'newpass');
    assert.equal(fnKitState.configureCalls, 1, '先按 FN ID 配置面板');
    assert.equal(fnKitState.loginDirectCalls, 1, '必须走真实认证并落新凭据');
    assert.equal(fnKitState.loginByFnIdCalls, 0, '不得走幂等短路');
  });

  // 原生 http/core 直连不经 kit dispatch，#2233 空闲换票不会触发；宿主进页/
  // 回前台补一次主动续票，票龄未到阈值或近期有成功流量则不烧认证。
  test('FN 空闲主动续票：票老且无近期流量才换票', async () => {
    fnKitState.reset();
    fnKitState.snapshotLogged = true;
    fnKitState.snapshotHasEntry = true;
    fnKitState.entryAgeMs = 10 * 60 * 1000;
    assert.equal(await RealFnConnect.ensureAccessFresh('https://box.fnos.net'), true, '老票触发续票');
    assert.equal(fnKitState.harvestCalls, 1);
    fnKitState.entryAgeMs = 60 * 1000;
    assert.equal(await RealFnConnect.ensureAccessFresh('https://box.fnos.net'), false, '新票不重复换');
    assert.equal(await RealFnConnect.ensureAccessFresh('https://lan.local'), false, '非 FN 域不续票');
    assert.equal(fnKitState.harvestCalls, 1);
  });

}

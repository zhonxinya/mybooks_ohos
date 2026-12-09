// 用例组 10：漫画在线阅读契约 + FN 撞门（403）自愈闭环
// 背景一：漫画首载与进度丢失两起故障此前零自动化覆盖——清单字段缺省、进度 kind/
// pageIndex 校验、POST 请求体任何一处漂移都会被上游 502/stale 拒绝，而设备上只表现为
// 「进度没保存」。全部跑真实 ComicApi.ets（上游通道换桩，无网络）。
// 背景二：登录 403 历史故障（空闲换票假成功→重发死票）此前只覆盖到续登链本身，
// 「撞门→续登→补发一次」的闭环没有用例；这里用 http 桩注入真门页 403 钉死补发次数。
import assert from 'node:assert/strict';
import { test, state } from './base.mjs';

export function register(ctx) {
  const { ComicApi, load, RealFnConnect, fnKitState } = ctx;

  /** 清空上游调用记录与预置响应，返回本次调用清单。 */
  const resetCalls = () => {
    state.comic.calls = [];
    state.comic.responses = [];
    return state.comic.calls;
  };

  test('漫画清单归一化：parsePages 逐字段取值、缺省回退、非数组不抛', () => {
    const pages = ComicApi.parsePages([
      { id: 'p0', index: 0, url: '/api/book/7/comic/pages/0?revision=r1&token=t1',
        width: 800, height: 1200, mime_type: 'image/jpeg' },
      // 缺 width/height/mime_type：回退 0/0/''
      { id: 'p1', index: 1, url: '/api/book/7/comic/pages/1?revision=r1&token=t2' },
      // 缺 index：回退数组下标；数字字段按字符串容错
      { id: 7, url: 'u2', width: '640', height: '960' },
    ]);
    assert.equal(pages.length, 3);
    assert.deepEqual(pages[0],
      { id: 'p0', index: 0, url: '/api/book/7/comic/pages/0?revision=r1&token=t1',
        width: 800, height: 1200, mime_type: 'image/jpeg' });
    assert.equal(pages[1].width, 0, '缺 width 不得 NaN');
    assert.equal(pages[1].height, 0);
    assert.equal(pages[1].mime_type, '', '缺 mime_type 给空串');
    assert.equal(pages[2].index, 2, '缺 index 用数组下标');
    assert.equal(pages[2].id, '7', 'id 归一为字符串');
    assert.equal(pages[2].width, 640, '数字字段容错解析');
    // 形状异常一律空数组，不抛（页面 load 的 catch 之外不得有第二套兜底）
    assert.deepEqual(ComicApi.parsePages(undefined), []);
    assert.deepEqual(ComicApi.parsePages(null), []);
    assert.deepEqual(ComicApi.parsePages('not-an-array'), []);
    assert.deepEqual(ComicApi.parsePages({ 0: {} }), []);
  });

  test('漫画进度解析：kind/pageIndex 非法一律 null，completed 只认 true', () => {
    const ok = ComicApi.parseProgress({ kind: 'comic', version: 1, pageId: 'p3',
      pageIndex: 3, percent: 50, completed: false });
    assert.deepEqual(ok, { kind: 'comic', version: 1, pageId: 'p3', pageIndex: 3,
      percent: 50, completed: false });
    // 上游把非漫画进度存进同一字段时不得当成漫画进度
    assert.equal(ComicApi.parseProgress({ kind: 'book', pageIndex: 3 }), null, 'kind 不符');
    assert.equal(ComicApi.parseProgress({ pageIndex: 3 }), null, '缺 kind');
    assert.equal(ComicApi.parseProgress({ kind: 'comic', pageIndex: -1 }), null, '负页码');
    assert.equal(ComicApi.parseProgress({ kind: 'comic' }), null, '缺页码');
    assert.equal(ComicApi.parseProgress(undefined), null);
    assert.equal(ComicApi.parseProgress(null), null);
    // 字段缺省：version 回退契约版本、percent 0、completed 非 true 即 false
    const sparse = ComicApi.parseProgress({ kind: 'comic', pageIndex: 0, completed: 'true' });
    assert.equal(sparse.version, 1, 'version 缺省取 COMIC_PROGRESS_VERSION');
    assert.equal(sparse.percent, 0);
    assert.equal(sparse.completed, false, '字符串 "true" 不算完成');
  });

  test('漫画进度百分比：与上游 round((i+1)*100/len, 2) 对齐', () => {
    assert.equal(ComicApi.percentFor(0, 0), 0, '无页数不得除零');
    assert.equal(ComicApi.percentFor(0, 3), 33.33);
    assert.equal(ComicApi.percentFor(1, 3), 66.67);
    assert.equal(ComicApi.percentFor(2, 3), 100, '末页必须整 100');
    assert.equal(ComicApi.percentFor(0, 8), 12.5);
    assert.equal(ComicApi.percentFor(0, 6), 16.67, '两位小数四舍五入');
  });

  test('漫画进度上报：POST 路径与请求体严格按上游归一化（stale 拒绝面）', async () => {
    const calls = resetCalls();
    state.comic.responses = ['{"err":"ok","progress":{"kind":"comic","pageIndex":4},' +
      '"update_time":"2026-12-08T09:00:00+00:00"}'];
    const page = { id: 'p4', index: 4, url: 'u', width: 10, height: 10, mime_type: 'image/jpeg' };
    const rsp = await ComicApi.saveProgress(7, page, 4, 5);
    assert.equal(calls.length, 1);
    assert.equal(calls[0].method, 'POST');
    assert.equal(calls[0].path, '/api/book/7/comic/progress', '端点必须带 bookId');
    assert.deepEqual(JSON.parse(calls[0].body),
      { progress: { kind: 'comic', version: 1, pageId: 'p4', pageIndex: 4,
        percent: 100, completed: true } }, '请求体字段与上游 normalized_progress 一致');
    assert.equal(rsp.update_time, '2026-12-08T09:00:00+00:00', '响应原样解析');
    // 非末页：completed 必须 false，percent 按页数算
    resetCalls();
    state.comic.responses = ['{"err":"ok"}'];
    await ComicApi.saveProgress(7, { id: 'p1', index: 1 }, 1, 4);
    assert.deepEqual(JSON.parse(state.comic.calls[0].body).progress,
      { kind: 'comic', version: 1, pageId: 'p1', pageIndex: 1, percent: 50, completed: false });
    // 0 页清单不得报 completed（totalPages>0 才可能完成）
    resetCalls();
    state.comic.responses = ['{"err":"ok"}'];
    await ComicApi.saveProgress(7, { id: 'p0', index: 0 }, 0, 0);
    assert.equal(JSON.parse(state.comic.calls[0].body).progress.completed, false);
  });

  test('漫画清单/进度读取：GET 端点与 err/msg 呈现', async () => {
    const calls = resetCalls();
    state.comic.responses = ['{"err":"ok","contract_version":1,"book_id":7,"title":"某漫画",' +
      '"format":"cbz","revision":"r1","pages_count":2,"pages":[]}'];
    const manifest = await ComicApi.getManifest(7);
    // W704：已登录 → 发漫画请求，凭据同步必须先于请求（不能 fire-and-forget）
    assert.equal(calls[0].method, 'SYNC-FN-COOKIE', '清单请求前必须先同步门凭据');
    assert.equal(calls[0].state, 'ok', '同步拿到票才继续');
    assert.equal(calls[1].method, 'GET');
    assert.equal(calls[1].path, '/api/book/7/comic/pages');
    assert.equal(manifest.title, '某漫画');
    assert.equal(ComicApi.isOk(manifest), true, 'err=ok 视为成功');

    // 负样本：凭据读失败（missing）时同步仍被调用，且清单请求不会重复发（不轰炸源站）
    const missingCalls = resetCalls();
    state.comic.credState = 'missing';
    state.comic.responses = ['{"err":"comic.forbidden"}'];
    const denied = await ComicApi.getManifest(7);
    assert.equal(missingCalls[0].method, 'SYNC-FN-COOKIE');
    assert.equal(missingCalls[0].state, 'missing');
    assert.equal(missingCalls.filter((c) => c.method === 'GET').length, 1, '401/403 不自动重试编造');
    assert.equal(ComicApi.isOk(denied), false, '凭据异常时不得当成功');
    state.comic.credState = 'ok';

    const progressCalls = resetCalls();
    state.comic.responses = ['{"err":"ok","progress":{},"update_time":null}'];
    const progress = await ComicApi.getProgress(7);
    assert.equal(progressCalls[0].path, '/api/book/7/comic/progress');
    assert.equal(ComicApi.parseProgress(progress.progress), null, '无进度 {} 不得当进度');

    // 错误呈现：优先 msg（服务端人话），缺 msg 回退 err 码
    assert.equal(ComicApi.isOk({ err: 'comic.not_found' }), false);
    assert.equal(ComicApi.errorMessage({ err: 'comic.progress_stale', msg: '进度已过期' }),
      '进度已过期');
    assert.equal(ComicApi.errorMessage({ err: 'comic.not_found' }), 'comic.not_found');
    assert.equal(ComicApi.errorMessage({ err: 'ok' }), '', '成功时无错误文案');
    assert.equal(ComicApi.errorMessage({}), '', 'err 缺省按成功');
  });

  test('漫画单页图地址：revision 参与编码，token 只由清单 url 携带', () => {
    assert.equal(ComicApi.pageImagePath(7, 2, 'r1'),
      '/api/book/7/comic/pages/2?revision=r1');
    assert.equal(ComicApi.pageImagePath(7, 0, 'a b/c'),
      '/api/book/7/comic/pages/0?revision=a%20b%2Fc', 'revision 需 URL 编码');
    // 取图契约：页面真实取图走清单里的 url（含 token），本方法仅端点说明
    const [page] = ComicApi.parsePages([
      { id: 'p0', index: 0, url: '/api/book/7/comic/pages/0?revision=r1&token=sig' }]);
    assert.ok(page.url.includes('token='), '清单 url 自带单页 token（无 Cookie 兜底鉴权）');
    assert.ok(page.url.includes('revision=r1'), '清单 url 自带 revision');
  });

  test('FN 403 撞门自愈：续登换票后补发一次，会话真死不硬试', async () => {
    const { httpState } = await load('fnKitDeps');
    const door = '\uFEFFFN Connect 访问提示';
    const url = 'https://demo.fnos.net/api/shelf';
    const arm = (responses) => {
      fnKitState.reset();
      httpState.created = 0;
      httpState.responses = responses;
    };
    // 1 首拍撞门（403 门页）→ 自动续登换票 → 补发一次即成功
    arm([{ responseCode: 403, result: door }, { responseCode: 200, result: '{"err":"ok"}' }]);
    const rsp = await RealFnConnect.request(url);
    assert.equal(rsp.status, 200, '补发后必须拿到真实响应');
    assert.equal(fnKitState.harvestCalls, 1, '撞门必须强制换票（假成功不换票回归）');
    assert.equal(fnKitState.loginSavedCalls, 1, '续登链只跑一条');
    assert.equal(httpState.created, 2, '只补发一次');
    // 2 补发仍撞门：上抛，不无限重试
    arm([{ responseCode: 403, result: door }, { responseCode: 403, result: door }]);
    await assert.rejects(() => RealFnConnect.request(url), /未登录|凭据/);
    assert.equal(httpState.created, 2, '仍失败也只补一次');
    // 3 会话真死（续登抛错）：原样上抛首个错误，不硬试
    arm([{ responseCode: 403, result: door }]);
    fnKitState.loginFail = true;
    await assert.rejects(() => RealFnConnect.request(url), /未登录/);
    assert.equal(httpState.created, 1, '会话真死不得补发');
    assert.equal(fnKitState.harvestCalls, 0, '续登失败不进换票');
  });
}

import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import entry from 'libentry.so';
import { NativeCore } from 'mybooks_core';
import { FnConnect } from './FnConnect';
import { fnConnect, FnNativeAccess } from 'fnconnect';

const TAG: string = 'TalebookCoreService';
const DOMAIN: number = 0x0000;

/**
 * 门凭据（FN Connect entry-token）状态。所有走 native 的业务请求都靠它过门，
 * 状态必须可被调用方读到，否则「已登录但请求裸奔」只能表现为业务 403。
 */
export type FnCookieState = 'ok' | 'missing' | 'not-fn' | 'unknown';

/** 决策结果：apply=写入新票；keep=保持现状（不拿空值覆盖）；clear=确认非 FN 域。 */
export interface FnCookieAction {
  action: 'apply' | 'keep' | 'clear';
  state: FnCookieState;
}

/**
 * 门凭据决策（纯函数，门禁 `check_comic_credentials.mjs` 直接执行原文）。
 *
 * 为什么不清空：`applyFnCookie('')` 会把两套 native 栈的门票一起抹掉，
 * 之后每个请求都不带门钥匙 → 必吃 403 门页。读不到地址/票没收割到都属
 * 「不知道」，此时保留旧票最多是一次 403，清空则确定性裸奔。
 */
export function fnCookieDecision(url: string, hasEntryToken: boolean, isFn: boolean): FnCookieAction {
  if (url.length === 0) {
    return { action: 'keep', state: 'unknown' };
  }
  if (!isFn) {
    // 直连（局域网）不吃门：门票只会污染非 FN 域请求，确认后清掉
    return { action: 'clear', state: 'not-fn' };
  }
  if (!hasEntryToken) {
    return { action: 'keep', state: 'missing' };
  }
  return { action: 'apply', state: 'ok' };
}

/** Singleton wrapper around NativeCore. */
export class TalebookCoreService {
  private static instance: TalebookCoreService | null = null;
  private initialized: boolean = false;
  /** native 尚未就绪时暂存的 base URL，init 成功后补发（避免其 HttpClient 的 baseUrl 一直为空） */
  private pendingBaseUrls: Map<string, string> = new Map();
  /** native 尚未就绪时暂存的 TLS 校验开关，init 成功后补发 */
  private pendingSslVerify: boolean | null = null;
  /** 最近一次门凭据同步状态：请求链据此显式失败，而不是把裸请求发出去。 */
  private static lastState: FnCookieState = 'unknown';

  static getInstance(): TalebookCoreService {
    if (TalebookCoreService.instance === null) {
      TalebookCoreService.instance = new TalebookCoreService();
    }
    return TalebookCoreService.instance;
  }

  static init(context: common.Context): void {
    TalebookCoreService.getInstance().init(context).catch(() => {
    });
  }

  /** 切换账号身份根（数据库/凭据/下载/历史/书签 + Cookie）。 */
  static setIdentityDir(dir: string): void {
    TalebookCoreService.getInstance().setIdentityDir(dir);
  }

  static ensureInitialized(context: common.Context): Promise<boolean> {
    return TalebookCoreService.getInstance().init(context);
  }

  /**
   * FN Connect 中继 cookie 同步（计划#254 阶段2）：talebook 走 native libcurl，
   * URL 形态改写已内建于 core resolveUrl（FN 域自动 ?api= 中继形态），这里只补
   * 门钥匙——把 kit（JS 登录态）的会话 cookie 注入 native。
   * 未登录/未收割时清空 cookie：请求会吃门 403，文案指引去「SoNovel 配置」登录
   * 飞牛账号（同一 FN ID 凭据全局共享，talebook 不单独登录）。
   */
  static async syncFnCookie(): Promise<FnCookieState> {
    const url: string = (await NativeCore.secureGet('talebook_url')) ?? '';
    const decision: FnCookieAction = fnCookieDecision(url, true, FnConnect.isFnUrl(url));
    if (decision.action === 'keep') {
      // 地址读不到：不知道当前是否门后，保留旧票（清空=确定性裸奔）
      hilog.warn(DOMAIN, TAG, 'fn cookie sync skipped: url unknown');
      return TalebookCoreService.rememberFnCookieState('unknown');
    }
    if (decision.action === 'clear') {
      TalebookCoreService.applyFnCookie('');
      return TalebookCoreService.rememberFnCookieState('not-fn');
    }
    if (!NativeCore.isInitialized()) {
      return TalebookCoreService.rememberFnCookieState('unknown'); // native 未就绪：启动链/保存链的下一个时机再同步
    }
    try {
      const acc: FnNativeAccess = await FnConnect.nativeAccess(url);
      const accDecision: FnCookieAction = fnCookieDecision(url, acc.hasEntryToken, true);
      if (accDecision.action === 'keep') {
        // 已登录但门钥匙没收割到：保留旧票 + 显式状态，杜绝「静默空请求」
        hilog.warn(DOMAIN, TAG, 'fn cookie sync skipped: no entry-token');
        return TalebookCoreService.rememberFnCookieState(accDecision.state);
      }
      TalebookCoreService.applyFnCookie(acc.cookie);
      return TalebookCoreService.rememberFnCookieState('ok');
    } catch (e) {
      // 凭据迁移失败 → kit 未 init，nativeAccess 被 ready 闸门挡住；登录链写进
      // 内存的 cookie 仍可从只读口取（无闸门）。用户显式重登后据此恢复 native 票。
      if (FnConnect.needsCredentialRelogin()) {
        const fallback: string = fnConnect.cookieHeader();
        if (fallback.length > 0) {
          TalebookCoreService.applyFnCookie(fallback);
          return TalebookCoreService.rememberFnCookieState('ok');
        }
      }
      // 无票可写时不碰 native（空票必吃 403），可见提示由请求链给出。
      hilog.warn(DOMAIN, TAG, 'fn cookie sync failed, keep native cookie');
      return TalebookCoreService.rememberFnCookieState('missing');
    }
  }

  /** 最近一次门凭据同步结果（读不到时给 unknown，不让调用方把未知当成功）。 */
  static fnCookieState(): FnCookieState {
    return TalebookCoreService.lastState;
  }

  private static rememberFnCookieState(state: FnCookieState): FnCookieState {
    TalebookCoreService.lastState = state;
    return state;
  }

  /** 两套 libcurl 栈（mybooks_core + entry）同写一份门 cookie */
  private static applyFnCookie(pairs: string): void {
    NativeCore.setFnCookie(pairs);
    entry.setFnCookie(pairs);
  }

  static talebookGet(path: string): Promise<string> {
    // 状态徽标实证（#2244 上板暴露覆盖缺口）：小说 tab 主读链全走本门面，
    // core native 不外露 HTTP status——成功 resolve 即服务端响应可达，记一笔。
    return TalebookCoreService.getInstance().talebookGet(path)
      .then((raw: string): string => {
        FnConnect.noteCoreBiz();
        return raw;
      });
  }

  static talebookPost(path: string, body: string): Promise<string> {
    return TalebookCoreService.getInstance().talebookPost(path, body);
  }

  static talebookPostForm(path: string, body: string): Promise<string> {
    return TalebookCoreService.getInstance().talebookPostForm(path, body);
  }

  static talebookDelete(path: string): Promise<string> {
    return TalebookCoreService.getInstance().talebookDelete(path);
  }

  static talebookDeleteWithBody(path: string, body: string): Promise<string> {
    return TalebookCoreService.getInstance().talebookDeleteWithBody(path, body);
  }

  static talebookPatch(path: string, body: string): Promise<string> {
    return TalebookCoreService.getInstance().talebookPatch(path, body);
  }

  static talebookPut(path: string, body: string): Promise<string> {
    return TalebookCoreService.getInstance().talebookPut(path, body);
  }

  static talebookUploadBook(filePath: string, fileName: string, bookId: string = ''): Promise<string> {
    return NativeCore.talebookUploadBook(filePath, fileName, bookId);
  }

  static talebookUploadFile(path: string, filePath: string, fieldName: string,
    fileName: string, fieldsJson: string = ''): Promise<string> {
    return NativeCore.talebookUploadFile(path, filePath, fieldName, fileName, fieldsJson);
  }
  static talebookUploadBookBatch(filesJson: string): Promise<string> {
    return NativeCore.talebookUploadBookBatch(filesJson);
  }
  static talebookUploadFiles(path: string, filesJson: string,
    fieldsJson: string = ''): Promise<string> {
    return NativeCore.talebookUploadFiles(path, filesJson, fieldsJson);
  }

  static sonovelGet(path: string): Promise<string> {
    return TalebookCoreService.getInstance().sonovelGet(path);
  }

  static adminTrashBooks(): Promise<string> {
    return NativeCore.adminTrashBooks();
  }

  static adminTrashSize(): Promise<string> {
    return NativeCore.adminTrashSize();
  }

  static adminTrashRestore(bookIdsJson: string): Promise<string> {
    return NativeCore.adminTrashRestore(bookIdsJson);
  }

  static adminTrashPurge(bookIdsJson: string): Promise<string> {
    return NativeCore.adminTrashPurge(bookIdsJson);
  }

  static adminTrashClear(): Promise<string> {
    return NativeCore.adminTrashClear();
  }

  static adminBookReviews(status: string, page: number, pageSize: number): Promise<string> {
    return NativeCore.adminBookReviews(status, page, pageSize);
  }

  static adminBookReviewAction(reviewId: number, action: string): Promise<string> {
    return NativeCore.adminBookReviewAction(reviewId, action);
  }

  static adminImportList(page: number, num: number, filter: string): Promise<string> {
    return NativeCore.adminImportList(page, num, filter);
  }

  static adminImportRun(filelistJson: string, force: boolean): Promise<string> {
    return NativeCore.adminImportRun(filelistJson, force);
  }

  static adminImportCancel(): Promise<string> {
    return NativeCore.adminImportCancel();
  }

  static adminImportDelete(hashlistJson: string): Promise<string> {
    return NativeCore.adminImportDelete(hashlistJson);
  }

  static adminSyslog(): Promise<string> {
    return NativeCore.adminSyslog();
  }

  static adminResources(): Promise<string> {
    return NativeCore.adminResources();
  }

  static adminToolList(): Promise<string> {
    return NativeCore.adminToolList();
  }

  static adminToolAction(toolId: string, action: string): Promise<string> {
    return NativeCore.adminToolAction(toolId, action);
  }

  static adminMemoList(page: number, pageSize: number): Promise<string> {
    return NativeCore.adminMemoList(page, pageSize);
  }

  static adminMemoAction(memoId: number, action: string, reply: string): Promise<string> {
    return NativeCore.adminMemoAction(memoId, action, reply);
  }

  static adminMemoDelete(memoId: number): Promise<string> {
    return NativeCore.adminMemoDelete(memoId);
  }

  /** 将服务端地址写入 mybooks_core 自身存储，供其 HttpClient 使用 */
  static syncBaseUrl(name: string, url: string): void {
    if (url.length === 0) {
      return;
    }
    const instance = TalebookCoreService.getInstance();
    if (!NativeCore.isInitialized()) {
      // native 尚未就绪：先暂存，待 init 成功后补发
      instance.pendingBaseUrls.set(name, url);
      return;
    }
    NativeCore.setBaseUrl(`${name}|${url}`);
    // FN Connect 中继（计划#254 阶段2）：base 变更后门 cookie 需重新匹配
    //（URL 形态改写在 native 内按域自判，这里只管钥匙）
    if (name === 'talebook') {
      TalebookCoreService.syncFnCookie().catch((): void => {});
    }
  }

  /** 同步「跳过 SSL 验证」开关：allowInsecure=false 时默认校验证书 */
  static setSslVerify(allowInsecure: boolean): void {
    const instance = TalebookCoreService.getInstance();
    if (!NativeCore.isInitialized()) {
      instance.pendingSslVerify = allowInsecure;
      return;
    }
    NativeCore.setSslVerify(!allowInsecure);
  }

  /**
   * 连接层性能日志开关（pref `http_perf_log`）。
   * 默认关闭；排查网络问题时打开后可在 hilog 看到 newconn/dns/conn/tls/ttfb/total。
   */
  static setHttpMetrics(enabled: boolean): void {
    if (!NativeCore.isInitialized()) {
      return;
    }
    NativeCore.setHttpMetrics(enabled);
  }

  static getDownloadRecords(): Promise<Array<Record<string, Object>>> {
    return TalebookCoreService.getInstance().getDownloadRecords();
  }

  static addDownloadRecord(record: Record<string, Object>): Promise<void> {
    return TalebookCoreService.getInstance().addDownloadRecord(record);
  }

  static deleteDownloadRecord(bookId: string): Promise<void> {
    return TalebookCoreService.getInstance().deleteDownloadRecord(bookId);
  }

  static getReadingHistory(): Promise<Array<Record<string, Object>>> {
    return TalebookCoreService.getInstance().getReadingHistory();
  }

  static recordReadingHistory(item: Record<string, Object>): Promise<void> {
    return TalebookCoreService.getInstance().recordReadingHistory(item);
  }

  static getReaderConfig(): Promise<Record<string, Object>> {
    return TalebookCoreService.getInstance().getReaderConfig();
  }

  static saveReaderConfig(config: Record<string, Object>): Promise<void> {
    return TalebookCoreService.getInstance().saveReaderConfig(config);
  }

  static downloadBookLocal(options: Record<string, Object>): Promise<Record<string, Object>> {
    return TalebookCoreService.getInstance().downloadBookLocal(options);
  }

  static secureSet(key: string, value: string): Promise<void> {
    return TalebookCoreService.getInstance().secureSet(key, value);
  }

  static secureGet(key: string): Promise<string | null> {
    return TalebookCoreService.getInstance().secureGet(key);
  }

  static kvSet(key: string, value: string): Promise<void> {
    return TalebookCoreService.getInstance().kvSet(key, value);
  }

  static kvGet(key: string): Promise<string | null> {
    return TalebookCoreService.getInstance().kvGet(key);
  }

  async init(context: common.Context): Promise<boolean> {
    if (this.initialized) {
      return true;
    }
    const ok: boolean = NativeCore.initCore(context.filesDir as string);
    this.initialized = ok;
    if (ok && this.pendingBaseUrls.size > 0) {
      // 补发 init 之前暂存的服务端地址，否则其 HttpClient 的 baseUrl 会一直为空
      this.pendingBaseUrls.forEach((url: string, name: string) => {
        NativeCore.setBaseUrl(`${name}|${url}`);
      });
      this.pendingBaseUrls.clear();
    }
    if (ok && this.pendingSslVerify !== null) {
      // 补发 init 之前暂存的 TLS 校验开关，否则其 HttpClient 会一直使用默认值
      NativeCore.setSslVerify(!this.pendingSslVerify);
      this.pendingSslVerify = null;
    }
    return ok;
  }

  /** 切换账号身份根（数据库/凭据/下载/历史/书签 + Cookie）。 */
  setIdentityDir(dir: string): void {
    NativeCore.setIdentityDir(dir);
  }

  talebookGet(path: string): Promise<string> {
    return NativeCore.talebookGet(path);
  }
  talebookPost(path: string, body: string): Promise<string> {
    return NativeCore.talebookPost(path, body);
  }

  talebookPostForm(path: string, body: string): Promise<string> {
    return NativeCore.talebookPostForm(path, body);
  }

  talebookDelete(path: string): Promise<string> {
    return NativeCore.talebookDelete(path);
  }

  talebookDeleteWithBody(path: string, body: string): Promise<string> {
    return NativeCore.talebookDeleteWithBody(path, body);
  }

  talebookPatch(path: string, body: string): Promise<string> {
    return NativeCore.talebookPatch(path, body);
  }

  talebookPut(path: string, body: string): Promise<string> {
    return NativeCore.talebookPut(path, body);
  }

  sonovelGet(path: string): Promise<string> {
    return NativeCore.sonovelGet(path);
  }

  getDownloadRecords(): Promise<Array<Record<string, Object>>> {
    return NativeCore.getDownloadRecords() as Promise<Array<Record<string, Object>>>;
  }

  addDownloadRecord(record: Record<string, Object>): Promise<void> {
    return NativeCore.addDownloadRecord(record);
  }

  deleteDownloadRecord(bookId: string): Promise<void> {
    return NativeCore.deleteDownloadRecord(bookId);
  }

  getReadingHistory(): Promise<Array<Record<string, Object>>> {
    return NativeCore.getReadingHistory() as Promise<Array<Record<string, Object>>>;
  }

  recordReadingHistory(item: Record<string, Object>): Promise<void> {
    return NativeCore.recordReadingHistory(item);
  }

  getReaderConfig(): Promise<Record<string, Object>> {
    return NativeCore.getReaderConfig() as Promise<Record<string, Object>>;
  }

  saveReaderConfig(config: Record<string, Object>): Promise<void> {
    return NativeCore.saveReaderConfig(config);
  }

  downloadBookLocal(options: Record<string, Object>): Promise<Record<string, Object>> {
    return NativeCore.downloadBookLocal(options) as Promise<Record<string, Object>>;
  }

  secureSet(key: string, value: string): Promise<void> {
    return NativeCore.secureSet(key, value);
  }

  secureGet(key: string): Promise<string | null> {
    return NativeCore.secureGet(key);
  }

  kvSet(key: string, value: string): Promise<void> {
    return NativeCore.kvSet(key, value);
  }

  kvGet(key: string): Promise<string | null> {
    return NativeCore.kvGet(key);
  }
}

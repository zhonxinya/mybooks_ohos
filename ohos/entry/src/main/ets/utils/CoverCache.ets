import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { taskpool } from '@kit.ArkTS';
import { logAsyncFailure } from './AsyncGuard';

interface CoverCacheEntry {
  name: string;
  mtime: number;
}

/** 淘汰任务：在 taskpool 里跑同步 FS，避免卡 UI。 */
@Concurrent
function evictCoverFiles(dir: string, maxFiles: number, evictBatch: number, inflight: string[]): void {
  try {
    const inflightSet = new Set<string>(inflight);
    if (!fs.accessSync(dir)) {
      return;
    }
    const names = fs.listFileSync(dir);
    if (names.length <= maxFiles) {
      return;
    }
    const entries: CoverCacheEntry[] = [];
    for (let i = 0; i < names.length; i++) {
      const name = names[i];
      if (!name.endsWith('.img')) {
        continue;
      }
      try {
        const st = fs.statSync(`${dir}/${name}`);
        const entry: CoverCacheEntry = { name: name, mtime: Number(st.mtime) };
        entries.push(entry);
      } catch (_error) {
      }
    }
    entries.sort((a: CoverCacheEntry, b: CoverCacheEntry) => a.mtime - b.mtime);
    const removeCount = Math.min(evictBatch, entries.length - maxFiles + evictBatch);
    for (let i = 0; i < removeCount && i < entries.length; i++) {
      // #1862 C09：在途下载目标不得被淘汰删除，避免写盘/清理相撞导致白图
      if (inflightSet.has(`${dir}/${entries[i].name}`)) {
        continue;
      }
      try {
        fs.unlinkSync(`${dir}/${entries[i].name}`);
      } catch (_error) {
      }
    }
  } catch (_error) {
  }
}

/** 封面磁盘缓存：路径哈希 + 简单 LRU 淘汰 */
export class CoverCache {
  private static readonly MAX_FILES: number = 300;
  private static readonly EVICT_BATCH: number = 40;
  /** 淘汰最短间隔：避免滚动加载封面时频繁扫盘。 */
  private static readonly EVICT_INTERVAL_MS: number = 120000;
  private static lastEvictAt: number = 0;
  private static evictRunning: boolean = false;
  /** 目录就绪标记：目录只会被本进程的淘汰任务删文件、不会删目录，确认一次即可复用。 */
  private static dirReady: boolean = false;
  /** 已确认落盘的封面路径：滚动回看时免去逐张 accessSync；淘汰前整体作废。 */
  private static presentPaths: Set<string> = new Set();
  /** 在途下载路径：淘汰任务排除这些文件，避免与写盘相撞。 */
  private static inflightPaths: Set<string> = new Set();

  static cacheDir(context: common.UIAbilityContext): string {
    return `${context.filesDir}/.cache/covers`;
  }

  /**
   * 缓存键用的地址：剔除每次签发都会变化的鉴权参数（comic 页 `token` 由服务端按秒签名，
   * 同一张图每次打开漫画都会拿到不同 token）。若照原文哈希，缓存永远命中不了、每次都要重下。
   * 其余参数（如 `revision`）保留：内容变了键才变。
   */
  static cacheKeyUrl(url: string): string {
    const q = url.indexOf('?');
    if (q < 0) {
      return url;
    }
    const frag = url.indexOf('#', q);
    const end = frag < 0 ? url.length : frag;
    const query = url.substring(q + 1, end);
    const kept: string[] = [];
    const parts = query.split('&');
    for (let i = 0; i < parts.length; i++) {
      const part = parts[i];
      if (part.length === 0) {
        continue;
      }
      const eq = part.indexOf('=');
      const name = eq < 0 ? part : part.substring(0, eq);
      if (name === 'token') {
        continue;
      }
      kept.push(part);
    }
    const base = url.substring(0, q);
    const tail = frag < 0 ? '' : url.substring(frag);
    return kept.length > 0 ? `${base}?${kept.join('&')}${tail}` : `${base}${tail}`;
  }

  static pathFor(context: common.UIAbilityContext, url: string): string {
    const stable = CoverCache.cacheKeyUrl(url);
    let hash = 2166136261;
    for (let i = 0; i < stable.length; i++) {
      hash ^= stable.charCodeAt(i);
      hash = Math.imul(hash, 16777619);
    }
    const key = (hash >>> 0).toString(16);
    return `${CoverCache.cacheDir(context)}/${key}.img`;
  }

  static ensureDir(context: common.UIAbilityContext): void {
    if (CoverCache.dirReady) {
      return;
    }
    const dir = CoverCache.cacheDir(context);
    try {
      if (!fs.accessSync(dir)) {
        fs.mkdirSync(dir, true);
      }
      CoverCache.dirReady = true;
    } catch (_error) {
      try {
        fs.mkdirSync(dir, true);
        CoverCache.dirReady = true;
      } catch (_ignored) {
      }
    }
  }

  /**
   * 是否已确认落盘：先查内存命中集合，未命中才做一次 accessSync（结果回填集合）。
   * 淘汰任务删文件前会整体清空集合，因此不会把已删文件误判为存在。
   */
  static isPresent(path: string): boolean {
    if (CoverCache.presentPaths.has(path)) {
      return true;
    }
    try {
      if (fs.accessSync(path)) {
        CoverCache.presentPaths.add(path);
        return true;
      }
    } catch (_error) {
    }
    return false;
  }

  /** 下载成功落盘后登记，后续滚动回看直接走内存命中。 */
  static markPresent(path: string): void {
    CoverCache.presentPaths.add(path);
  }

  /** 下载开始前登记在途路径。 */
  static beginInflight(path: string): void {
    CoverCache.inflightPaths.add(path);
  }

  /** 下载结束（成功/失败/取消）后释放在途路径。 */
  static endInflight(path: string): void {
    CoverCache.inflightPaths.delete(path);
  }

  static maybeEvict(context: common.UIAbilityContext): void {
    const now = Date.now();
    if (CoverCache.evictRunning || now - CoverCache.lastEvictAt < CoverCache.EVICT_INTERVAL_MS) {
      return;
    }
    CoverCache.lastEvictAt = now;
    CoverCache.evictRunning = true;
    // 淘汰即将删文件：先作废内存命中集合，避免把已删文件误判为已缓存
    CoverCache.presentPaths.clear();
    const dir = CoverCache.cacheDir(context);
    const maxFiles = CoverCache.MAX_FILES;
    const batch = CoverCache.EVICT_BATCH;
    const inflight = Array.from(CoverCache.inflightPaths);
    void taskpool.execute(evictCoverFiles, dir, maxFiles, batch, inflight).catch((e: Object) => logAsyncFailure('CoverCache.maybeEvict', e)).finally(() => {
      CoverCache.evictRunning = false;
    });
  }
}

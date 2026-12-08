import { hilog } from '@kit.PerformanceAnalysisKit';
import { ComicManifestResponse } from './ComicApi';
import { TalebookServiceStore } from './TalebookServiceStore';

const TAG: string = 'ComicManifestCache';
const DOMAIN: number = 0x0000;

/** 缓存存放的 preferences 键（单键存整表，一次读写；容量小，不值得分键）。 */
export const COMIC_CACHE_STORE_KEY: string = 'comic_manifest_cache_v1';
/** 默认 TTL：30 分钟。页 URL 里的 token 有效期 1 天，TTL 远小于它，避免用过期 token 取图。 */
export const COMIC_CACHE_TTL_DEFAULT_MS: number = 30 * 60 * 1000;
/** 表内最多保留的清单份数（超出按 savedAt 淘汰最旧）。 */
export const COMIC_CACHE_MAX_ENTRIES: number = 12;
/** 打开缓存开关的偏好键（默认开）。 */
export const COMIC_CACHE_PREF_KEY: string = 'comic_manifest_cache_enabled';
/** TTL 可配：该偏好键存分钟数，非法/非正数回落默认。 */
export const COMIC_CACHE_TTL_PREF_KEY: string = 'comic_manifest_ttl_minutes';

/** 一条清单缓存：键由 bookId + chapter 派生，manifest 原样存服务端响应。 */
export interface ComicCacheEntry {
  bookId: number;
  chapter: string;
  savedAt: number;
  manifest: ComicManifestResponse;
}

/** 落盘形态。 */
interface ComicCacheFile {
  entries: ComicCacheEntry[];
}

/** 缓存键：漫画 id + 章节（没有章节概念时传空串，等价于「整本」）。 */
export function comicCacheKey(bookId: number, chapter: string): string {
  return `${bookId}|${chapter}`;
}

/** 是否仍在 TTL 内：savedAt 在未来或 TTL 非正一律视为失效（宁回源不冒险）。 */
export function comicCacheFresh(savedAt: number, now: number, ttlMs: number): boolean {
  if (ttlMs <= 0 || savedAt <= 0) {
    return false;
  }
  return now >= savedAt && now - savedAt < ttlMs;
}

/**
 * 表裁剪：返回要淘汰的条目下标（按 savedAt 从旧到新），使剩下的不超过 maxEntries。
 * 保留 maxEntries 条最新；maxEntries<=0 时全淘汰。
 */
export function comicCacheEvictIndexes(entries: ComicCacheEntry[], maxEntries: number): number[] {
  if (entries.length <= maxEntries) {
    return [];
  }
  const order: number[] = [];
  for (let i = 0; i < entries.length; i++) {
    order.push(i);
  }
  order.sort((a: number, b: number): number => entries[a].savedAt - entries[b].savedAt);
  return maxEntries <= 0 ? order : order.slice(0, entries.length - maxEntries);
}

/**
 * 解析落盘 JSON：坏档返回 null（调用方据此当缓存未命中并覆盖写，自愈）。
 * 逐条校验必备字段，任一条形状不对就整表丢弃——宁回源，不把半坏数据当命中。
 */
export function comicCacheParse(raw: string): ComicCacheEntry[] | null {
  if (raw.length === 0) {
    return null;
  }
  let file: ComicCacheFile | null = null;
  try {
    file = JSON.parse(raw) as ComicCacheFile;
  } catch (error) {
    return null;
  }
  if (file === null || file.entries === undefined || !Array.isArray(file.entries)) {
    return null;
  }
  const out: ComicCacheEntry[] = [];
  for (let i = 0; i < file.entries.length; i++) {
    const entry: ComicCacheEntry = file.entries[i];
    if (entry === undefined || entry === null) {
      return null;
    }
    if (typeof entry.bookId !== 'number' || typeof entry.savedAt !== 'number'
      || typeof entry.chapter !== 'string' || entry.manifest === undefined) {
      return null;
    }
    out.push(entry);
  }
  return out;
}

/** 序列化为落盘形态。 */
export function comicCacheSerialize(entries: ComicCacheEntry[]): string {
  const file: ComicCacheFile = { entries: entries };
  return JSON.stringify(file);
}

/** TTL 分钟偏好 → 毫秒；非数字/非正数回落默认。 */
export function comicCacheTtlFromMinutes(raw: string): number {
  const minutes: number = Number(raw);
  if (raw.length === 0 || Number.isNaN(minutes) || minutes <= 0) {
    return COMIC_CACHE_TTL_DEFAULT_MS;
  }
  return Math.round(minutes * 60 * 1000);
}

/** 开关偏好：默认开，显式写 'false' 才关。 */
export function comicCacheEnabled(raw: string): boolean {
  return raw !== 'false';
}

/**
 * 漫画清单本地缓存（W588）。
 *
 * 为什么缓清单而不只是图片：首屏要等两次串行往返（manifest → 首页图），
 * 而清单在同一本漫画上基本不变（变化由服务端 `revision` 表达）。缓存命中即省一次
 * 完整往返 + JSON 解析，首页图请求可以立刻发出。
 *
 * 失效与自愈：
 * - TTL（可配，默认 30 分钟）：过期回源；页 token 有效期 1 天，TTL 远小于它。
 * - 坏档（JSON 解析失败/字段形状不对）当未命中，并**覆盖写**掉坏数据。
 * - 清单本身报错（`err` 非 ok）不缓存，避免把错误响应固化。
 */
export class ComicManifestCache {
  /** 读缓存；未命中/过期/坏档返回 null（坏档顺带清掉）。 */
  static load(bookId: number, chapter: string): ComicManifestResponse | null {
    const raw: string = TalebookServiceStore.prefGet(COMIC_CACHE_STORE_KEY, '');
    if (raw.length === 0) {
      return null;
    }
    const entries: ComicCacheEntry[] | null = comicCacheParse(raw);
    if (entries === null) {
      hilog.warn(DOMAIN, TAG, 'cache corrupt, dropped');
      TalebookServiceStore.prefSet(COMIC_CACHE_STORE_KEY, '');
      return null;
    }
    const ttl: number = ComicManifestCache.ttlMs();
    const now: number = Date.now();
    const key: string = comicCacheKey(bookId, chapter);
    for (let i = 0; i < entries.length; i++) {
      const entry: ComicCacheEntry = entries[i];
      if (comicCacheKey(entry.bookId, entry.chapter) !== key) {
        continue;
      }
      if (!comicCacheFresh(entry.savedAt, now, ttl)) {
        hilog.info(DOMAIN, TAG, 'cache stale book=%{public}d', bookId);
        return null;
      }
      hilog.info(DOMAIN, TAG, 'cache hit book=%{public}d ageMs=%{public}d',
        bookId, now - entry.savedAt);
      return entry.manifest;
    }
    return null;
  }

  /** 写缓存（同键覆盖，超容量按 savedAt 淘汰最旧）。失败静默——缓存不该阻塞阅读。 */
  static save(bookId: number, chapter: string, manifest: ComicManifestResponse): void {
    if (!ComicManifestCache.enabled()) {
      return;
    }
    try {
      const raw: string = TalebookServiceStore.prefGet(COMIC_CACHE_STORE_KEY, '');
      const existing: ComicCacheEntry[] | null = comicCacheParse(raw);
      const entries: ComicCacheEntry[] = existing === null ? [] : existing;
      const key: string = comicCacheKey(bookId, chapter);
      const next: ComicCacheEntry[] = [];
      for (let i = 0; i < entries.length; i++) {
        if (comicCacheKey(entries[i].bookId, entries[i].chapter) !== key) {
          next.push(entries[i]);
        }
      }
      const entry: ComicCacheEntry = {
        bookId: bookId,
        chapter: chapter,
        savedAt: Date.now(),
        manifest: manifest,
      };
      next.push(entry);
      const drop: number[] = comicCacheEvictIndexes(next, COMIC_CACHE_MAX_ENTRIES);
      const kept: ComicCacheEntry[] = [];
      for (let i = 0; i < next.length; i++) {
        if (drop.indexOf(i) < 0) {
          kept.push(next[i]);
        }
      }
      TalebookServiceStore.prefSet(COMIC_CACHE_STORE_KEY, comicCacheSerialize(kept));
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'cache save failed: %{public}s', `${error}`);
    }
  }

  /** 主动失效（用户刷新、清单报错等）：chapter 传空串则清掉该书的全部章节。 */
  static invalidate(bookId: number, chapter?: string): void {
    try {
      const raw: string = TalebookServiceStore.prefGet(COMIC_CACHE_STORE_KEY, '');
      const entries: ComicCacheEntry[] | null = comicCacheParse(raw);
      if (entries === null) {
        TalebookServiceStore.prefSet(COMIC_CACHE_STORE_KEY, '');
        return;
      }
      const wholeBook: boolean = chapter === undefined || chapter === null;
      const kept: ComicCacheEntry[] = [];
      let removed: number = 0;
      for (let i = 0; i < entries.length; i++) {
        const entry: ComicCacheEntry = entries[i];
        const match: boolean = entry.bookId === bookId
          && (wholeBook || entry.chapter === chapter);
        if (match) {
          removed++;
        } else {
          kept.push(entry);
        }
      }
      if (removed > 0) {
        TalebookServiceStore.prefSet(COMIC_CACHE_STORE_KEY, comicCacheSerialize(kept));
      }
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'cache invalidate failed: %{public}s', `${error}`);
    }
  }

  /** 缓存开关（默认开）。 */
  static enabled(): boolean {
    return comicCacheEnabled(TalebookServiceStore.prefGet(COMIC_CACHE_PREF_KEY, 'true'));
  }

  /** 当前 TTL 毫秒（偏好可配，非法回落默认）。 */
  static ttlMs(): number {
    return comicCacheTtlFromMinutes(TalebookServiceStore.prefGet(COMIC_CACHE_TTL_PREF_KEY, ''));
  }
}

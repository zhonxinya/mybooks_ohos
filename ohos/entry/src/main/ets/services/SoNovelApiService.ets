import { http } from '@kit.NetworkKit';
import { SoNovelSearchResult } from '../common/Models';
import { TalebookCoreService } from './TalebookCoreService';
import { FnConnect } from './FnConnect';
import { SoNovelService } from './SoNovelService';

interface ParsedSearchPayload {
  code?: number;
  message?: string;
  data?: SoNovelSearchResult[];
}

function buildSearchPath(query: string): string {
  return `/search/aggregated?kw=${encodeURIComponent(query)}`;
}

/** SoNovel search via native sonovelGet. */
export class SoNovelApiService {
  private core: TalebookCoreService = TalebookCoreService.getInstance();

  async search(query: string): Promise<SoNovelSearchResult[]> {
    const base = SoNovelService.currentBaseUrl();
    let raw: string;
    if (FnConnect.isFnUrl(base)) {
      // FN 中继域名：native libcurl 通道不认飞牛门，改道 kit（计划#254）
      const resp = await FnConnect.request(`${base}${buildSearchPath(query)}`,
        http.RequestMethod.GET, undefined, 120000);
      raw = resp.body;
    } else {
      raw = await this.core.sonovelGet(buildSearchPath(query));
    }
    const data = JSON.parse(raw) as ParsedSearchPayload | SoNovelSearchResult[];
    if (Array.isArray(data)) {
      return data;
    }
    const payload = data as ParsedSearchPayload;
    if (payload.data !== undefined && Array.isArray(payload.data)) {
      if (payload.code !== undefined && payload.code !== 200) {
        throw new Error(String(payload.message ?? '搜索失败'));
      }
      return payload.data;
    }
    return [];
  }

  async fetchBook(_source: SoNovelSearchResult): Promise<void> {
    throw new Error('SoNovel fetchBook SSE not fully wired yet');
  }
}

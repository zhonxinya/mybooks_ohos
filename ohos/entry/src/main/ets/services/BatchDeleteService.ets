/**
 * 书架批量删除服务（W865）。
 *
 * 两区语义严格隔离，绝不混用：
 * - 本地书架：removeDownloadRecord 删本地记录+文件（沿用单删语义），getDownloads 读回证明真删。
 * - 服务端书架：setShelf(id,false) 只移出书架、不删服务器书库文件（复用 CLI 通道语义），
 *   getShelf 读回证明真删。
 *
 * 原子写回：本地整体失败回滚原数组；服务端任一失败则补偿回滚已成功项（再 setShelf(true)）。
 * 失败分网络/权限/接口三类，绝不把失败报成成功。
 */
import { TalebookService, DownloadRecord } from './TalebookService';
import { ShelfApi, isShelfApiOk, BookListResponse } from './ShelfApi';
import { apiErrorMessage } from './TalebookApiTypes';
import { ErrorFormat } from '../utils/ErrorFormat';

/** 本地默认确认模板：{count} 占位由 confirmText 注入准确条数；UI 与门禁共用这一份。 */
const DEFAULT_CONFIRM_TEMPLATE: string = '确定删除选中的 {count} 本书？此操作不可恢复。';

export interface BatchDeleteFailure {
  id: string;
  title: string;
  reason: string;
}

export interface BatchDeleteResult {
  requested: number;
  successCount: number;
  failCount: number;
  succeeded: string[];
  failed: BatchDeleteFailure[];
  /** 读回后仍存在的 id（真正没删掉的，而非只看内存 UI 消失）。 */
  stillPresent: string[];
  verified: boolean;
}

export class BatchDeleteService {
  /** 默认确认模板（UI 注入 prop 的默认值，避免组件里再写一份字面量）。 */
  static readonly CONFIRM_TEMPLATE: string = DEFAULT_CONFIRM_TEMPLATE;

  /** 唯一确认文案入口：模板由两区注入，条数在此替换，组件不再自己拼文案。 */
  static confirmText(count: number, template: string = DEFAULT_CONFIRM_TEMPLATE): string {
    return template.replace('{count}', `${count}`);
  }

  /** 结果文案：成功条数 + 失败条数与可读原因（分类展示，不一律报成功）。 */
  static resultText(result: BatchDeleteResult): string {
    let text = `成功 ${result.successCount} 本`;
    if (result.failCount > 0) {
      text += `，失败 ${result.failCount} 本：`;
      const parts: string[] = [];
      for (const f of result.failed) {
        parts.push(`${f.title}（${f.reason}）`);
      }
      text += parts.join('；');
    }
    if (!result.verified) {
      text += '；读回校验未完成，请刷新确认';
    } else if (result.stillPresent.length > 0) {
      text += `；读回仍有 ${result.stillPresent.length} 本未删净`;
    }
    return text;
  }

  /** 失败原因分类：权限 / 网络 / 接口，避免一律「删除失败」。 */
  static classify(error: Object): string {
    const msg = ErrorFormat.message(error);
    if (/401|403|permission|forbidden|权限|未授权|unauthorized/i.test(msg)) {
      return `权限不足：${msg}`;
    }
    if (/timeout|network|econn|连接|超时|socket|fetch/i.test(msg)) {
      return `网络异常：${msg}`;
    }
    return `接口异常：${msg}`;
  }

  /** 本地区：同步删本地记录+文件；整体失败回滚原数组；getDownloads 读回证明。 */
  static deleteLocal(ids: string[], titles: Record<string, string>): BatchDeleteResult {
    const original: DownloadRecord[] = TalebookService.getDownloads();
    const succeeded: string[] = [];
    const failed: BatchDeleteFailure[] = [];
    let rolledBack = false;
    try {
      for (const id of ids) {
        TalebookService.removeDownloadRecord(id, true);
        succeeded.push(id);
      }
    } catch (error) {
      // 原子回滚：任何一项抛错，恢复全部本地记录，不留半删状态
      TalebookService.saveDownloads(original);
      rolledBack = true;
      succeeded.length = 0;
      for (const id of ids) {
        failed.push({ id: id, title: titles[id] ?? id, reason: BatchDeleteService.classify(error as Object) });
      }
    }
    let stillPresent: string[] = [];
    if (!rolledBack) {
      const after: DownloadRecord[] = TalebookService.getDownloads();
      const remaining: Set<string> = new Set(after.map((r: DownloadRecord): string => r.bookId));
      stillPresent = ids.filter((id: string): boolean => remaining.has(id));
      for (const id of stillPresent) {
        failed.push({ id: id, title: titles[id] ?? id, reason: '读回仍在书架，删除未生效' });
      }
    }
    return BatchDeleteService.result(ids.length, succeeded, failed, stillPresent, !rolledBack);
  }

  /**
   * 服务端区：逐项 setShelf(false)（只移出书架、不删库文件）；任一失败补偿回滚已成功项；
   * getShelf 读回证明真删。请求失败按网络/权限/接口分类。
   */
  static async deleteShelf(ids: string[], titles: Record<string, string>): Promise<BatchDeleteResult> {
    const applied: string[] = [];
    const failed: BatchDeleteFailure[] = [];
    for (const id of ids) {
      try {
        const rsp = await ShelfApi.setShelf(Number(id), false);
        if (!isShelfApiOk(rsp)) {
          failed.push({ id: id, title: titles[id] ?? id, reason: apiErrorMessage(rsp) });
          continue;
        }
        applied.push(id);
      } catch (error) {
        failed.push({ id: id, title: titles[id] ?? id, reason: BatchDeleteService.classify(error as Object) });
      }
    }
    // 原子写回：有失败项则把已成功的重新加回书架，绝不留半删状态
    if (failed.length > 0 && applied.length > 0) {
      for (const id of applied) {
        try {
          await ShelfApi.setShelf(Number(id), true);
        } catch (_error) {
          // 回滚尽力而为；结果文案会提示读回校验
        }
      }
    }
    let stillPresent: string[] = [];
    let verified = false;
    try {
      const rsp: BookListResponse = await ShelfApi.getShelf();
      if (isShelfApiOk(rsp)) {
        verified = true;
        const onShelf: Set<string> = new Set(
          (rsp.books ?? []).map((b: Record<string, Object>): string => `${b['id'] ?? ''}`));
        stillPresent = ids.filter((id: string): boolean => onShelf.has(id));
        for (const id of stillPresent) {
          if (!failed.some((f: BatchDeleteFailure): boolean => f.id === id)) {
            failed.push({ id: id, title: titles[id] ?? id, reason: '读回仍在书架，移出未生效' });
          }
        }
      }
    } catch (error) {
      failed.push({ id: '', title: '读回校验', reason: BatchDeleteService.classify(error as Object) });
    }
    return BatchDeleteService.result(
      ids.length, failed.length === 0 ? ids : applied.filter((id: string): boolean => stillPresent.indexOf(id) < 0),
      failed, stillPresent, verified);
  }

  private static result(requested: number, succeeded: string[], failed: BatchDeleteFailure[],
    stillPresent: string[], verified: boolean): BatchDeleteResult {
    return {
      requested: requested,
      successCount: succeeded.length,
      failCount: failed.length,
      succeeded: succeeded,
      failed: failed,
      stillPresent: stillPresent,
      verified: verified,
    };
  }
}

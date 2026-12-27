/** void 异步入口统一兜底（#W1740 / C06）：记录真实错误，不吞错、不伪装成功。 */
import { hilog } from '@kit.PerformanceAnalysisKit';
import { ErrorFormat } from './ErrorFormat';

export function logAsyncFailure(tag: string, error: Object): void {
  hilog.warn(0x0000, 'MyBooksAsync', '%{public}s failed: %{public}s', tag, ErrorFormat.message(error));
}

/** 返回值型 async：先记录再以 ArkTS 允许的 Error 类型重抛，保留调用方拒绝语义。 */
export function rethrowAsyncFailure(tag: string, error: Object): never {
  logAsyncFailure(tag, error);
  throw error instanceof Error ? error : new Error(ErrorFormat.message(error));
}

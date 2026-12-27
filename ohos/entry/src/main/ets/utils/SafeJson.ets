/** JSON.parse 统一收口（#W1724 / C01）：失败不抛未捕获 SyntaxError，且显式带 err 返回。 */
import { ErrorFormat } from './ErrorFormat';
export interface SafeParseResult {
  ok: boolean;
  data: Object | null;
  error: string;
}

/** API 解析失败时的显式错误响应体。 */
export interface InvalidJsonResult {
  err: string;
  msg: string;
}

export function safeParseJson(raw: string): SafeParseResult {
  try {
    const data: Object = JSON.parse(raw) as Object;
    return { ok: true, data: data, error: '' };
  } catch (e) {
    const message: string = ErrorFormat.message(e as Object);
    return { ok: false, data: null, error: message };
  }
}

/** API 响应解析：成功原样返回，失败返回 err=invalid_json 的显式错误体（不伪装成功）。 */
export function safeParseApiResult(raw: string): Object {
  const parsed: SafeParseResult = safeParseJson(raw);
  if (parsed.ok && parsed.data !== null) {
    return parsed.data as Object;
  }
  const reason: string = parsed.ok ? 'null response' : parsed.error;
  const failed: InvalidJsonResult = { err: 'invalid_json', msg: `response JSON parse failed: ${reason}` };
  return failed as Object;
}

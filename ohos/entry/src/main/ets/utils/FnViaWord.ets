/**
 * 连接方式徽标词汇表（#332 用户 12-05 拍板口径，单一映射表）。
 *
 * relay=中继 / direct=局域网 / p2p=组网 / public=公网——一词一行，
 * 截图目验后若用户坚持只留两词（Q1-A/C 口径），只改这张表，勿散落文案。
 * 颜色不在此表：徽标统一用既有 brand_primary / brand_primary_light 令牌。
 */
export interface FnViaWordRow {
  via: string;
  word: string;
}

export const FN_VIA_WORD_TABLE: FnViaWordRow[] = [
  { via: 'relay', word: '中继' },
  { via: 'direct', word: '局域网' },
  { via: 'p2p', word: '组网' },
  { via: 'public', word: '公网' },
];

/**
 * `FNConnectionStatus.via`（最近一次成功调用的实际通道）→ 徽标词。
 *
 * `''`（尚无成功调用）或未登记的 via 一律返回空串：调用方据此整体隐藏徽标
 * （Q4-A：没有 via 不猜、不占位）。
 */
export function fnViaWord(via: string): string {
  for (let i = 0; i < FN_VIA_WORD_TABLE.length; i++) {
    if (FN_VIA_WORD_TABLE[i].via === via) {
      return FN_VIA_WORD_TABLE[i].word;
    }
  }
  return '';
}

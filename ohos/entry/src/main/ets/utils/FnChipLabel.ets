import { FNConnectState, FNConnectionStatus } from 'fnconnect';

/**
 * 徽标文案/色点判定（纯函数，harness 可测；FnStatusChip 只做资源映射）。
 *
 * 宿主实证（bizFresh=数据通道近期有真实成功业务）优先于 kit 自身结论：
 * mybooks 数据通道不经 kit dispatch（#2081），kit 的 BLOCKED 常只是其探测
 * 滞后于真实状态——12-02 板上复验实证：小说 tab 2239 本全活、徽标仍报
 * 「需重登」。NativeCore.talebookGet 对 !ok 信封必抛，resolve 即过门实证。
 */
export function chipShortLabel(s: FNConnectionStatus, bizFresh: boolean): string {
  if (s.state === FNConnectState.CONNECTED) {
    return '飞牛已连通';
  }
  if (s.state === FNConnectState.BLOCKED) {
    if (bizFresh) {
      return '飞牛已连通';
    }
    return s.hasEntryToken ? '飞牛需重登' : '飞牛凭据过期';
  }
  if (s.state === FNConnectState.UNPROBED) {
    // kit 无过门结论（数据通道不经 kit dispatch 是常态）→ 宿主实证优先
    return bizFresh ? '飞牛已连通' : '飞牛待实测';
  }
  return '飞牛未登录';
}

/** 色点键（与文案同源判定，避免绿点配「需重登」类自相矛盾） */
export function chipDotKey(s: FNConnectionStatus, bizFresh: boolean): string {
  const label: string = chipShortLabel(s, bizFresh);
  if (label === '飞牛已连通') {
    return 'success';
  }
  if (label === '飞牛需重登' || label === '飞牛凭据过期') {
    return 'error';
  }
  return 'tertiary';
}

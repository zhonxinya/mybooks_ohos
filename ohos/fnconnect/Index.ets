/**
 * FNConnectKit 公共 API —— 宿主只需要这三层：
 *  1. 门面：fnConnect（init/配置/登录/调用/状态）
 *  2. UI：FNLoginPage（成品登录页，onDone 回调）/ LoginPortal（ArkWeb 兜底组件）
 *  3. 类型与纯函数：ServiceSpec/CallResult/FNCallError(+needsLogin/isTransient)/枚举/快照
 *     + 各特性的可自测纯函数（登录语义/局域网/网络自适应/排序决策核/桥合并）
 * 调度（PathPlanner）、云 API（CloudEndpoint）、传输（RelayClient）、
 * 存储（TokenVault）、协议（DirectLogin）、哨兵（NetWatch）均为内部实现；
 * 决策逻辑以无副作用纯函数形式导出，宿主可用同一套语义自行断言/诊断。
 */
export { FNConnectKit, fnConnect } from './src/main/ets/FNConnectKit';
export { LoginPortal } from './src/main/ets/LoginPortal';
// 成品登录页（#1998）：直登+网页兜底双模式全内置，嵌入即用，成功回调 onDone
export { FNLoginPage } from './src/main/ets/FNLoginPage';
export {
  FNConnectConfig,
  ServiceSpec,
  CallResult,
  FnCallOptions,
  FnNativeAccess,
  FNCallError,
  FNErrorKind,
  ViaKind,
  ConnectionPreference,
  FNStateSnapshot,
  fnIdToPanelHost,
  // 三云根域名（fnos.net/5ddd.com/trzznas.com）：宿主判定「这是不是 FN 域名」与组件同事实源
  FN_CLOUD_ROOTS,
  // 跨应用共享基础登录（#1969/#1988）：宿主实现 FnAuthBridge 并 setAuthBridge 注入；
  // 合并语义纯函数同样导出——自研桥可用组件同一规则做墓碑/新者胜合并
  FNSession,
  FnAuthBridge,
  FNRevoked,
  MergeResult,
  mergeAuthSessions,
  mergeRevokedMaps,
  // 登录反馈（#1991）：FNCallError.hint 直接可展示；阶段回调做实时进度
  FNLoginStage,
  FNStageCb,
  loginHint,
  loginStageLabel,
  // P2P/LAN 直连（#1992）：局域网地址判定与拼装的纯函数（宿主可自测复用）
  isUsableIpv4,
  lanFromCloud,
  normalizeHostInput,
  lanUrlFor,
  // 网络环境自适应（#1993/#1997）：同网段判定与 bearer 门禁纯函数（哨兵本体在组件内部）
  isSameIpv4Subnet,
  peerBoostAllowed,
  // 排序决策核（#1995）：给定通道+偏好+boost → 候选 rank，宿主可自测/诊断选路顺序
  rankVia,
  // 零配置探测地址推导（#1998）：显式传入 > 服务表第一个应用推导 > 空串（宁缺勿猜），
  // 与 LoginPortal 收割同一逻辑
  defaultProbeUrl,
  // 连接状态（#2006）：聚合纯函数与类型；获取口 fnConnect.connectionStatus()，
  // 变化订阅 fnConnect.addConnectionStatusCb()/removeConnectionStatusCb()
  FNConnectState,
  FNConnectionStatus,
  FNChannelLatency,
  connStateOf,
  connLabel
} from './src/main/ets/Types';

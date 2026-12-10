/**
 * 翻页手势的参数与结算判据（纯函数，便于离线验证）。
 *
 * 为什么单独抽出来：抬手结算的判据同时吃「位移 + 速度 + 屏宽 + 两个用户可调阈值」，
 * 藏进 `ReaderView` 里就只能靠上板试手感；抽成纯函数后，门禁可以拿真实方法体跑
 * 正负样本（拖得不够不翻、拖够就翻、反向甩不翻、边界不翻）。
 *
 * 单位：位移与屏宽都是 vp，速度是 vp/s（与 `GestureEvent.velocityX` 同口径）。
 */

/** 位移阈值：拖过屏宽的这个比例就算翻页。 */
export const FLIP_RATIO_MIN: number = 0.15;
export const FLIP_RATIO_MAX: number = 0.45;
export const FLIP_RATIO_DEFAULT: number = 0.25;
/** 甩动速度阈值（vp/s）：位移不够但甩得快也算翻页。 */
export const FLING_MIN_VP: number = 200;
export const FLING_MAX_VP: number = 800;
export const FLING_DEFAULT_VP: number = 400;

/** 设置面板滑杆的步长：阈值 5%、速度 50 vp/s。 */
export const FLIP_RATIO_STEP: number = 0.05;
export const FLING_STEP_VP: number = 50;

function clamp(value: number, min: number, max: number): number {
  return Math.min(max, Math.max(min, value));
}

/** 阈值与速度的归一化、判据。纯函数，无状态。 */
export class ReaderFlipTuning {
  /** 位移阈值归一化：越界/NaN 夹到区间内，坏偏好不会让翻页失效。 */
  static normalizeRatio(value: number): number {
    if (!Number.isFinite(value)) {
      return FLIP_RATIO_DEFAULT;
    }
    return clamp(value, FLIP_RATIO_MIN, FLIP_RATIO_MAX);
  }

  /** 甩动速度阈值归一化。 */
  static normalizeFling(value: number): number {
    if (!Number.isFinite(value)) {
      return FLING_DEFAULT_VP;
    }
    return clamp(value, FLING_MIN_VP, FLING_MAX_VP);
  }

  /**
   * 抬手是否翻页。
   *
   * @param dragVp 拖拽位移（vp）：向下一页拖为负、向上一页拖为正（与 `dragRaw` 同号）
   * @param velocityVp 手势速度（vp/s）：正 = 向右
   * @param dir 拖拽方向（1 = 下一页，-1 = 上一页）
   * @param widthVp 内容区宽度（vp）
   * @param ratio 位移阈值比例（屏宽百分比）
   * @param flingVp 甩动速度阈值（vp/s）
   */
  static shouldTurn(dragVp: number, velocityVp: number, dir: number, widthVp: number,
    ratio: number, flingVp: number): boolean {
    if (dir === 0 || widthVp <= 0) {
      return false;
    }
    // 沿翻页方向真正拖出的距离：dir=1 时向左拖（dragVp 负）才算数
    const along: number = -dir * dragVp;
    if (along >= widthVp * ReaderFlipTuning.normalizeRatio(ratio)) {
      return true;
    }
    // 甩动：方向必须与翻页方向一致（dir=1 时向左甩，velocity 为负）
    return Math.abs(velocityVp) >= ReaderFlipTuning.normalizeFling(flingVp) && velocityVp * dir < 0;
  }

  /** 边界提示文案：书首/书末各一句，方向不明时不提示。 */
  static boundaryHint(dir: number): string {
    if (dir > 0) {
      return '已经是最后一页';
    }
    if (dir < 0) {
      return '已经是第一页';
    }
    return '';
  }
}

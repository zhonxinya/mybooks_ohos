#!/usr/bin/env bash
#
# 构建 HarmonyOS HAP（ArkUI-X / ACE Tools 工具链）。
#
# 与 build-apk.sh 共用同一套 ACE Tools，只是 target 不同（hap=HarmonyOS，apk=Android）。
# 说明：`ace modify` 已把本工程切为 ArkUI-X 工程结构（hvigorfile.ts 使用 ArkUI-X 任务类），
#       因此 HAP 同样走 ace；直接用裸 hvigorw 会因缺少跨端配置而失败。
#
# 依赖：ArkUI-X SDK + 鸿蒙工具链 + JDK 11+（均见 scripts/android-env.sh）
#
# 用法：
#   scripts/build-hap.sh              # debug HAP
#   scripts/build-hap.sh release      # release HAP
#
# 产物：ohos/entry/build/default/outputs/default/entry-default-unsigned.hap
set -euo pipefail

MODE="${1:-debug}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_DIR="$ROOT/ohos"

# shellcheck source=/dev/null
if [ -f "$ROOT/scripts/android-env.sh" ]; then
  source "$ROOT/scripts/android-env.sh"
else
  echo "错误：缺少 scripts/android-env.sh（可从 android-env.example.sh 复制并填写路径）。" >&2
  exit 1
fi

# shellcheck source=/dev/null
source "$ROOT/scripts/ace-build-gate.sh"

# 全部门禁 + 自测（清单唯一来源见 gates_selftest.mjs GATES，批O 建议 #1854 收敛）
"$ROOT/scripts/run-gates.sh"

command -v ace >/dev/null 2>&1 || {

  echo "错误：未找到 ace 命令（ACE Tools）。请检查 scripts/android-env.sh 中的 ARKUI_X_SDK。" >&2
  exit 1
}

cd "$APP_DIR"

OUT="$APP_DIR/entry/build/default/outputs/default"
# 先删掉上一次的产物：ace 构建失败时**仍返回 0**（实测两类失败样本见
# scripts/check_ace_build_gate.mjs），留着旧 HAP 会让后面「未找到 HAP」的判断
# 把陈旧产物当成新构建结果。
rm -f "$OUT"/*.hap

ACE_LOG="$(mktemp -t ace-hap-XXXXXX.log)"
set +e
if [ "$MODE" = "release" ]; then
  echo "==> 构建 release HAP（target: HarmonyOS）"
  ace build hap --release 2>&1 | tee "$ACE_LOG"
else
  echo "==> 构建 debug HAP（target: HarmonyOS）"
  ace build hap --debug 2>&1 | tee "$ACE_LOG"
fi
ACE_STATUS="${PIPESTATUS[0]}"
set -e
# F3：ace 失败时退出码为 0，只认 `COMPILE RESULT:FAIL` 会漏掉 ohpm/工具链类失败
# （实测日志仅 `ohpm ERROR: ...` + `Run tasks failed.` + `Compile failed.`）。
ACE_FAIL_HIT="$(ace_log_failure "$ACE_LOG")" || true
if [ "$ACE_STATUS" -ne 0 ] || [ -n "$ACE_FAIL_HIT" ]; then
  echo "错误：HAP 构建失败（ace 退出码 $ACE_STATUS，日志特征：${ACE_FAIL_HIT:-无}），完整日志：$ACE_LOG" >&2
  exit 1
fi

# host 头守卫（批J 建议 #1287）：拦截 curl 依赖探测泄漏的 -I/usr/include
"$ROOT/scripts/check_native_host_include.sh" "$ROOT"

# 产物目录必须存在：`find` 遇到缺失目录会非零退出，`set -e` 下无任何提示就中断，
# 排查时极易被误判成门禁/native 编译之类的原因（W589 复核）。显式判并给出期望路径。
if [ ! -d "$OUT" ]; then
  echo "错误：HAP 产物目录不存在：$OUT" >&2
  echo "  该目录由 \`ace build hap --$MODE\` 生成（本脚本第 53 行起调用，产物落 ohos/entry/build/…）。" >&2
  echo "  目录缺失通常意味着 ace 没真正跑到打包阶段（SDK 路径见 scripts/android-env.sh 的 ARKUI_X_SDK）。" >&2
  echo "  构建日志：$ACE_LOG" >&2
  exit 1
fi

# 产物兜底：日志特征变了也不至于放行——没产出 HAP 就算失败（旧产物已在构建前删掉）
HAP_FILE="$(find "$OUT" -name '*.hap' -print -quit 2>/dev/null)"
if [ -z "$HAP_FILE" ]; then
  echo "错误：构建日志无非失败特征但未产出 HAP（$OUT），完整日志：$ACE_LOG" >&2
  exit 1
fi
rm -f "$ACE_LOG"

echo
echo "构建完成，产物目录：$OUT"
find "$OUT" -name '*.hap' -print 2>/dev/null

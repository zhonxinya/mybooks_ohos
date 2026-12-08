#!/usr/bin/env bash
#
# ace 构建日志判据（F3，QA W579）：ace 构建失败时**退出码仍是 0**，
# 只靠退出码或单一 `COMPILE RESULT:FAIL` 都会漏判——例如 ohpm 依赖解析失败
# 只打印 `ohpm ERROR: ...` / `Run tasks failed.` / `Compile failed.`，
# 完全没有 `COMPILE RESULT:FAIL` 那行，于是脚本「构建成功」放行旧产物（假绿）。
#
# 用法（source 后调用）：
#   source "$ROOT/scripts/ace-build-gate.sh"
#   ace_log_failure "$ACE_LOG"   # 命中返回 0（失败），并 echo 命中的特征
#
# 判据是「真实失败特征」的并集，不依赖退出码——两类失败（ArkTS 编译 / 工具链
# 或依赖解析）实测样本见仓库 scripts/check_ace_build_gate.mjs 的自检样例。

# 任一命中即构建失败。刻意保持「完整特征串 + 冒号」形态，避免命中正文里的普通词。
ACE_FAIL_MARKERS=(
  'COMPILE RESULT:FAIL'
  'Compile failed.'
  'Run tasks failed.'
  'BUILD FAILED'
  'hvigor ERROR:'
  'ohpm ERROR:'
)

# 日志是否表示构建失败：失败时打印命中特征到 stdout 并返回 0
ace_log_failure() {
  local log="$1"
  [ -f "$log" ] || { echo "（日志缺失）"; return 0; }
  local marker
  for marker in "${ACE_FAIL_MARKERS[@]}"; do
    if grep -qF -- "$marker" "$log"; then
      echo "$marker"
      return 0
    fi
  done
  return 1
}

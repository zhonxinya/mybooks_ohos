#!/usr/bin/env bash
# fnconnect HAR 一致性校验（只读，不下载、不改文件）。
#
# 守的是一条链：**仓内 HAR 实物 == 登记的 sha256 == 依赖引用 == 文档登记 == HAR 内部版本号**。
# 任一环对不上就失败——同名换内容、换了文件忘改 oh-package.json5、改了版本忘更新登记，
# 都会被这里拦住。来源：suwayomi_flutter `scripts/check-fnconnect-har.sh`（本仓路径不同：
# HAR 在 `ohos/libs/`、登记在 `ohos/third_party/README.md`，故全部走变量不硬编码）。
#
# 用法：bash scripts/check-fnconnect-har.sh
#       MYBOOKS_ROOT=<fixture> bash scripts/check-fnconnect-har.sh   # 自检用（见 check_fnconnect_har.mjs）
set -euo pipefail

ROOT="${MYBOOKS_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
HAR_DIR="$ROOT/ohos/libs"
PKG="$ROOT/ohos/entry/oh-package.json5"
DOC="$ROOT/ohos/third_party/README.md"

fail=0
report() {
  echo "check-fnconnect-har: FAIL - $1"
  fail=1
}

# 1. 仓内只允许存在一份 fnconnect HAR（多份共存时「哪份在生效」会变成靠 oh-package 猜）
shopt -s nullglob
hars=("$HAR_DIR"/fnconnect-*.har)
shopt -u nullglob
if [ "${#hars[@]}" -eq 0 ]; then
  echo "check-fnconnect-har: SKIP - ohos/libs 下没有 fnconnect HAR（本仓未消费该组件）"
  exit 0
fi
if [ "${#hars[@]}" -gt 1 ]; then
  report "ohos/libs 下存在多份 fnconnect HAR：$(printf '%s ' "${hars[@]##*/}")——只保留在用的那一份"
fi

HAR="${hars[0]}"
HAR_NAME="$(basename "$HAR")"

# 2. 文件名必须带版本号，且能与内部版本号对上
NAME_VER="$(sed -n 's/^fnconnect-\([0-9][0-9.]*\).*\.har$/\1/p' <<<"$HAR_NAME")"
if [ -z "$NAME_VER" ]; then
  report "HAR 文件名不含可解析版本号：$HAR_NAME（约定 fnconnect-<x.y.z>.har）"
fi
INNER_VER="$(tar xzOf "$HAR" package/oh-package.json5 2>/dev/null \
  | grep -o '"version" *: *"[^"]*"' | head -1 | sed 's/.*"version" *: *"//; s/"$//')"
if [ -z "$INNER_VER" ]; then
  report "无法从 $HAR_NAME 读取 package/oh-package.json5 的 version（HAR 结构异常）"
elif [ "$INNER_VER" != "$NAME_VER" ]; then
  report "文件名版本（$NAME_VER）与 HAR 内部 version（$INNER_VER）不一致"
fi

# 3. sha256 旁挂文件：必须存在、内容对得上实物、路径写法对得上文件名
SHA_FILE="$HAR_DIR/$HAR_NAME.sha256"
if [ ! -f "$SHA_FILE" ]; then
  report "缺少 $HAR_NAME.sha256（换装时必须登记字节指纹，否则同名换内容查不出来）"
else
  if ! ( cd "$ROOT" && sha256sum -c "$SHA_FILE" >/dev/null 2>&1 ); then
    report "$HAR_NAME.sha256 与实物不符（sha256sum -c 失败；可能换了文件没更新指纹）"
  fi
  if ! grep -q "$HAR_NAME\$" "$SHA_FILE"; then
    report "$SHA_FILE 登记的路径不是 $HAR_NAME"
  fi
fi

# 4. 依赖引用必须指向这份文件
if ! grep -q 'fnconnect-.*\.har' "$PKG"; then
  report "ohos/entry/oh-package.json5 未声明 fnconnect 依赖"
elif ! grep -q "$HAR_NAME" "$PKG"; then
  report "oh-package.json5 引用的不是当前 HAR（应为 $HAR_NAME）"
fi

# 5. 文档登记必须与实物一致（版本号 + sha256 都出现）
if [ ! -f "$DOC" ]; then
  report "缺少 ohos/third_party/README.md（本仓的 HAR 登记处）"
else
  if [ -n "$NAME_VER" ] && ! grep -q "$NAME_VER" "$DOC"; then
    report "ohos/third_party/README.md 未登记版本 $NAME_VER"
  fi
  if [ -f "$SHA_FILE" ]; then
    SHA="$(awk '{print $1}' "$SHA_FILE" | head -1)"
    if ! grep -q "$SHA" "$DOC"; then
      report "ohos/third_party/README.md 未登记 sha256 ${SHA:0:12}…（换装需同步登记字节指纹）"
    fi
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "check-fnconnect-har: PASS（$HAR_NAME，版本 $NAME_VER）"

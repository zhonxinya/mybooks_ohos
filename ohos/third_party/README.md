# Third-party libraries (shared by native modules)

`ohos/third_party/` 为两个 native 模块共用的第三方库根目录：

| 使用方 | 模块 | 取自本目录 |
|---|---|---|
| `libentry.so` | `ohos/entry/src/main/cpp/` | `cjson/`、`curl/include/`（配预编译 `libcurl.so`） |
| `libmybooks_core.so` | `ohos/mybooks_core/src/main/cpp/` | `sqlite/`、`curl/curl-8.23.0/`、`mbedtls/`、`miniz/` |

两处 CMake 均以 `${NATIVERENDER_ROOT_PATH}/../../../../third_party` 指向本目录。

## fnconnect HAR (MIT) — ArkTS 组件，不是 native 源码

与上面的 C/C++ 库不同：这是一份**编译好的 ArkTS 组件包**（HAR），放在 `ohos/libs/`，
由 `ohos/entry/oh-package.json5` 以 `file:` 依赖引用。登记在此以免升级时无据可查
（本仓此前只有一句「Keep in sync」，四仓里唯一缺登记）。

| 项 | 值 |
|---|---|
| 组件 | fnconnect（FNConnectKit for HarmonyOS / ArkUI-X） |
| 版本 | 0.10.6（HAR 内 `package/oh-package.json5` 的 `version` 字段实测） |
| 许可 | MIT（HAR 内 `package/THIRD_PARTY_NOTICES.md`） |
| HAR | `ohos/libs/fnconnect-0.10.6.har`，138582 字节 |
| sha256 | `bfcb24ed5d0cd57999a3e128cf6e0fc247ff0b4b8179dbbd5967fcaf576d89e1`（Release 附件实测） |
| 对质文件 | `ohos/libs/fnconnect-0.10.6.har.sha256`（`sha256sum -c` 可验） |
| 来源 | Gitea Release `v0.10.6`（release id **8100**）：`http://127.0.0.1:13001/zxy/fn_connect_ohos/releases/download/v0.10.6/fnconnect-0.10.6.har` |
| 锚 | `tag v0.10.6` 的 Release 附件（非 dist 直取）；附件自带 `fnconnect-0.10.6.har.sha256`，与本仓登记一致 |

> **两个 sha 的成因（W700 修正）**：早前 `819e9266…a3fb` 来自 kit `dist/` 直取，tar 条目权限位
> 受打包者 umask 影响为 `-rwx------`（22 个文件 + 4 个目录 `drwx------`）；CI 正式发布时
> 归一化为 `-rw-r--r--` / `drwxr-xr-x`（目录也多出 `package/libs/` 一条），**内容逐文件相同**
> （`diff -r` 两棵树 exit 0）、字节流不同 → sha 不同。本仓现按**Release 附件**登记，
> 与其它消费仓对齐；验包只认 `sha256sum -c`，不看字节大小。

校验：`bash scripts/check-fnconnect-har.sh`（实物 / 指纹 / 依赖 / 本文登记 / HAR 内部版本
五环一致才 PASS；本仓无 HAR 时 SKIP）。已挂进 `scripts/gates_selftest.mjs`，`run-gates.sh`
与 `build-hap.sh` 自动跑。

### 0.10.x 破坏性行为与宿主适配

- 0.10.0 起凭据**只写 asset/HUKS**，写失败即抛、不回退明文 preferences。本仓已在
  `services/FnConnect.ets` 把「旧明文迁移失败 → kit init 挂」做成显式降级：置
  `kitInitFailed`、`authHint()` 给「飞牛凭据需重新登录」、403 兜底改为先重登再重试
  （W573，PR #224），绝不自行改回明文。
- 0.10.0 自动填表 origin 白名单：本仓登录是原生表单（`loginDirect`），不嵌 WebView，
  不受此闸门影响。
- 0.10.2/0.10.3 凭据绑定与会话落盘失败非致命、云查询后台化，本仓被动受益，无适配项。
- 0.10.4 门链四态分类（`classifyGate`/`probeGate`）纯新增导出，本仓未调用，行为不变。
- 0.10.5 请求头统一浏览器形态（UA/Accept/Sec-Fetch-*）：**若 fnOS 把登录态绑 UA，升级后
  首次请求可能 403**。处置按 kit 的提示走——当作 `needsLogin` 重登一次，不归因成业务回退；
  本仓重登路径即 W573 的 `authHint()`/403 兜底。设备侧待验（PENDING_SMOKE）。
- 0.10.6 修掉安全存储两处标签错误（`secureRead` 补 `RETURN_TYPE=ALL`、
  `secureWrite` 去掉 `IS_PERSISTENT`），并把 `init()` 的 vault 恢复包进 try/catch——
  本仓 W573 的「迁移失败非致命」降级仍然保留且更少被触发（kit 自己先降级），
  `TokenVault.loadCookie()` 的 fail-closed throw 未变（门禁 `check_fn_credential_migration.mjs`
  已按此翻转断言：旧「kit 缺陷在」改为「kit 缺陷已修」）。

### 升级规程（五步）

1. 读 kit `CHANGELOG.md` 目标版本的破坏性行为条目，先在宿主侧确认适配点。
2. `sha256sum ohos/libs/fnconnect-*.har` 对质 release 锚，确认同名同版、字节数一致。
3. 换 HAR + 改 `ohos/entry/oh-package.json5` + 同步 `ohos/libs/<name>.sha256`。
4. 更新本节表格（版本 / 字节数 / sha256 / peeled sha / release URL）。
5. 清 ohpm 缓存与 `oh_modules` 后重装依赖，跑 `scripts/check-fnconnect-har.sh` PASS，
   再 `bash scripts/build-hap.sh debug` 绿。

旧版 HAR 不保留副本（多份共存时「哪份在生效」只能靠 oh-package 猜）。

## cjson (MIT)

- Version: v1.7.19
- Files: `cjson/cJSON.c`, `cjson/cJSON.h`
- License: MIT (https://github.com/DaveGamble/cJSON/blob/master/LICENSE)
- Usage: `entry` 模块的 JSON 读写（preferences / secure storage / `talebook_api.cpp` / `sonovel_api.cpp`）
- 更新：

```bash
curl -o cjson/cJSON.c https://raw.githubusercontent.com/DaveGamble/cJSON/master/cJSON.c
curl -o cjson/cJSON.h https://raw.githubusercontent.com/DaveGamble/cJSON/master/cJSON.h
```

## curl headers for entry (curl license)

- Version: 8.23.0（`curl/include/curl/curlver.h`，随源码版同步）
- Path: `curl/include/`
- Usage: `libentry.so` 的编译期头文件，链接 `ohos/entry/libs/arm64-v8a/libcurl.so`
- ⚠️ 既有不一致：头文件自报 8.23.0，而预编译 `.so` 自报 `libcurl/8.5.0-DEV`（OpenSSL 后端）。
  `entry` 用到的 `CURLOPT_*` 全部 ≤ 7.85（`CURLOPT_PROTOCOLS_STR`），在该 `.so` 中均存在；
  替换预编译 `.so` 前仍需回归 HTTPS 请求 / 下载 / Cookie 会话。

## sqlite (public domain)

- Version: amalgamation 3.54.1 (`sqlite-amalgamation-3540100`)
- Files: `sqlite/sqlite3.c`, `sqlite/sqlite3.h`
- License: Public Domain (https://www.sqlite.org/copyright.html)
- Usage: primary persistence for download records, history, bookmarks, KV/secure store
- 升级记录：3.46.1 → 3.54.1（2026-10-16），修 CVE-2025-6965 / CVE-2025-29087 / CVE-2025-70873

## curl source (MIT/curl license)

- Version: 8.23.0（2026-10-14 发布，最新稳定版）
- Path: `curl/curl-8.23.0/`（全量源码；`curl/curl.tar.gz` 为上游归档，构建不使用）
- License: https://curl.se/docs/copyright.html
- Build: static `libcurl` via CMake（**mbedTLS SSL backend**）
- Usage: HTTP/HTTPS client, cookies, streaming download, SoNovel SSE
- 升级记录：8.5.0 → 8.23.0（2026-10-31）。8.5.0 命中 55 条 curl 安全公告
  （14 Medium / 41 Low），本次一并清除（含 CVE-2024-0853 OCSP 绕过、CVE-2024-2398
  HTTP/2 push 泄漏、CVE-2025-0725 gzip 整数溢出、CVE-2026-92392 HTTP/2 上传 UAF）。
- ⚠️ 构建层变更（升级时同步改过）：
  1. curl ≥ 8.18.0 要求 mbedTLS ≥ 3.2.0（`CMakeLists.txt` 有 `FATAL_ERROR`），故本次与
     mbedTLS 3.6.7 捆绑升级，二者不可再单独升。
  2. 8.23 移除 `HTTP_ONLY` 选项，改为逐协议 `CURL_DISABLE_*`；本工程显式关掉
     FILE/FTP/DICT/GOPHER/TELNET/TFTP/IMAP/POP3/SMTP/MQTT/RTSP/WEBSOCKETS，保持原有 HTTP(S) 协议面。
  3. `CMake/FindMbedTLS.cmake` 由 `MBEDTLS_INCLUDE_DIRS` 改为单数 `MBEDTLS_INCLUDE_DIR`，
     两处 CMakeLists 均已补预置，否则报 `Could NOT find MbedTLS (missing: MBEDTLS_INCLUDE_DIR)`。
- 注：curl 的 mbedTLS 后端自 8.7 起无条件调用 `mbedtls_ssl_set_hostname()`
  （`lib/vtls/mbedtls.c:995`，sni 为空时回退 `peer.hostname`），CVE-2024-2466 已在上游修复，
  本地补丁随之移除。

## mbedtls (Apache-2.0)

- Version: 3.6.7 LTS (self-contained; curl mbedtls backend)
- Path: `mbedtls/`
- License: Apache-2.0
- Build: static `mbedtls` / `mbedx509` / `mbedcrypto`
- Usage: TLS backend for curl HTTPS
- Note: `http_client.cpp` 不再硬编码 `CURLOPT_SSL_VERIFYPEER=0`；证书校验默认开启，仅在用户显式开启
  「跳过 SSL 验证」（偏好键 `allow_insecure_ssl`）时才关闭。校验开关见 `include/http_client.h`
  的 `setSslVerify()`。

### 已处理的历史安全项

1. **CVE-2025-27809 / CVE-2025-27810（HIGH）— 客户端可能静默跳过服务器身份校验**
   - mbedtls 在客户端未调用 `mbedtls_ssl_set_hostname()` 时会跳过证书 CN/SAN 校验
     （影响所有 ≤ 2.28.9 版本）。
   - curl 的 mbedtls 后端**仅在 `peer.sni` 非空时**调用该函数
     （`curl-8.5.0/lib/vtls/mbedtls.c:642`），而 `curl-8.5.0/lib/vtls/vtls.c:1600-1602`
     对 IP 形式主机名**不设置 `sni`**。因此以 `https://<IP>:端口` 连接时（本项目自建服务端
     的常见形态），签发链会被校验但**证书主体不会被校验**。
   - **状态：已修复（2026-10-29）**。mbedtls 升至 2.28.10；同时把 curl 的
     `set_hostname` 调用改为无条件（sni 为空时回退 `peer.hostname`），即上游
     CVE-2024-2466 修复。
   - 注：`entry` 模块使用预编译 `libcurl.so`（OpenSSL 系后端，见下），**不受此条影响**。

2. **缺少 CA 信任库 — 默认开启校验时 HTTPS 无法握手**（**未处理，仍待办**）
   - 本模块未设置 `CURLOPT_CAINFO` / `CURLOPT_CAPATH`，mbedtls 亦无内置信任库，
     故签发链校验必然失败（`MBEDTLS_X509_BADCERT_NOT_TRUSTED`），
     即 `sslVerify=true`（默认）下 HTTPS 不可用，用户只能通过关闭校验使用 HTTPS。
   - 修复：随包提供 CA bundle，并设置 `CURLOPT_CAINFO`（或 `CURLOPT_CAINFO_BLOB`）。
   - ✅ **iPAddress SAN 限制已解除**：mbedTLS 3.6.7 的 `x509_crt_check_san()` 已匹配
     `MBEDTLS_X509_SAN_IP_ADDRESS`（`library/x509_crt.c:2924`），`https://<IP>` + 仅 IP SAN
     的证书可正常通过主体校验（2.28.x 会以 `BADCERT_CN_MISMATCH` 失败）。

## 关联：`entry` 模块的 libcurl

`ohos/entry/libs/arm64-v8a/libcurl.so` 为预编译产物（`libcurl/8.5.0-DEV`，OpenSSL 系 TLS 后端，
由 `libentry.so` 链接，头文件见上文 `curl/include/`）。

⚠️ 本目录虽已共用，但两套 native 模块仍**各自持有独立的 curl 与 TLS 栈**
（`entry` 用预编译 `.so` + OpenSSL 后端；`mybooks_core` 用 8.23.0 源码静态编译 + mbedTLS 3.6.7 后端），
安全策略与版本需**分别评估**，不可只看其中一处。

## miniz (MIT)

- Version: 3.1.2（`miniz.h` 的 `MZ_VERSION` 宏；README 旧记录 3.0.2 为笔误，实际文件头即 3.1.2）
- Path: `miniz/`
- License: MIT
- Usage: raw deflate inflate for EPUB ZIP method 8 entries (`epub_parser.cpp`)

## tinyxml2 (zlib license)

- Version: 11.0.0
- Path: `tinyxml2/tinyxml2.{h,cpp}`
- License: zlib
- Status: vendored for optional EPUB OPF XML parsing; current parser uses lightweight string tags
- 升级记录：10.0.0 → 11.0.0（2025-03-15），修 CVE-2024-50615（字符编码解析越界）；
  含 10.1.0 起 `int` → `size_t` 的内部字段变更（对象大小变化，API 不变）
- 注：当前未接入 CMake 编译（`grep tinyxml2 --include=CMakeLists.txt` 无匹配），仅作可选依赖保留

## EPUB parsing

- Implemented in `src/main/cpp/epub_parser.cpp`
- Supports ZIP stored (method 0) and deflated (method 8) entries via miniz tinfl
- Extracts OPF metadata (title, creator, language, identifier)
- Display/reading remains HarmonyOS `@kit.ReaderKit`

## fn_relay (local, header-only)
- FN Connect relay bridging helpers shared by mybooks_core & entry libcurl stacks (plan #254 phase 2)
- `fn_relay.h`: *.fnos.net-style cloud-root detection, `/?api=<path>` URL rewrite (idempotent),
  session cookie -> Netscape lines for `CURLOPT_COOKIELIST` injection
- Keep in sync with `ohos/fnconnect` (FNConnectKit RelayClient.urlFor / FN_CLOUD_ROOTS)

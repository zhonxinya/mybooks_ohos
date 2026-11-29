#pragma once
// FN Connect 中继桥接 helpers（计划#254 阶段2）。
// mybooks_core 与 entry 两套 libcurl 栈共用——同建议 #1227 收敛教训：
// 协议事实（云根三件套、?api= 改写、门 cookie 行）单点实现，改动只落一处。
// 与 FNConnectKit（ohos/fnconnect）的 RelayClient.urlFor 同构，升级需同步。
#include <ctime>
#include <string>
#include <vector>

namespace mybooks {
namespace fnrelay {

// FN Connect 中继云根三件套（协议常量，与 kit FN_CLOUD_ROOTS 同事实源）
static const char *const kCloudRoots[] = {"fnos.net", "5ddd.com", "trzznas.com"};

// scheme://host[:port] → host（去端口；非 URL 返回空）
inline std::string hostOf(const std::string &url) {
    const size_t scheme = url.find("://");
    if (scheme == std::string::npos) return "";
    const size_t start = scheme + 3;
    const size_t end = url.find_first_of("/?", start);
    std::string host = url.substr(start, end == std::string::npos ? std::string::npos : end - start);
    const size_t colon = host.find(':');
    if (colon != std::string::npos) host = host.substr(0, colon);
    return host;
}

inline bool isFnRelayUrl(const std::string &url) {
    const std::string host = hostOf(url);
    if (host.empty()) return false;
    for (const char *root : kCloudRoots) {
        const std::string suffix = std::string(".") + root;
        if (host == root || (host.size() >= suffix.size() &&
            host.compare(host.size() - suffix.size(), suffix.size(), suffix) == 0)) {
            return true;
        }
    }
    return false;
}

// encodeURIComponent 同语义：仅 unreserved 字符原样
inline std::string pctEncode(const std::string &s) {
    static const char *hex = "0123456789ABCDEF";
    std::string out;
    out.reserve(s.size() + 8);
    for (const char raw : s) {
        const unsigned char c = static_cast<unsigned char>(raw);
        if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') ||
            c == '-' || c == '_' || c == '.' || c == '~') {
            out += static_cast<char>(c);
        } else {
            out += '%';
            out += hex[c >> 4];
            out += hex[c & 0xF];
        }
    }
    return out;
}

// 中继 URL 改写：`<origin>/path?q` → `<origin>/?api=<enc(path)>&q`。
// 门后应用以「根路径 + api 参数」形态挂载；普通路径形态必吃 403 门页。
// 幂等：非 FN 域、无路径、已是 `?api=` 形态的原样返回。
inline std::string rewriteUrl(const std::string &url) {
    if (!isFnRelayUrl(url)) return url;
    const size_t scheme = url.find("://");
    const size_t hostStart = scheme + 3;
    const size_t pathPos = url.find('/', hostStart);
    if (pathPos == std::string::npos) return url; // 无路径段：本来就是根请求
    const size_t queryPos = url.find('?', pathPos);
    const std::string path = queryPos == std::string::npos ? url.substr(pathPos)
                                                           : url.substr(pathPos, queryPos - pathPos);
    const std::string query = queryPos == std::string::npos ? "" : url.substr(queryPos + 1);
    if (query.compare(0, 4, "api=") == 0) return url;
    std::string out = url.substr(0, pathPos) + "/?api=" + pctEncode(path);
    if (!query.empty()) out += "&" + query;
    return out;
}

// 会话 cookie "k=v; k2=v2" → 该 URL 主机的 Netscape 行集（灌 CURLOPT_COOKIELIST）。
// 到期 400 天≈entry-token 13 个月寿命；会话级(0)在部分清理路径会丢。
inline std::vector<std::string> cookieLines(const std::string &url, const std::string &pairs) {
    std::vector<std::string> lines;
    const std::string host = hostOf(url);
    if (host.empty() || pairs.empty()) return lines;
    const long expiry = static_cast<long>(std::time(nullptr)) + 400L * 86400L;
    size_t pos = 0;
    while (pos < pairs.size()) {
        size_t semi = pairs.find(';', pos);
        if (semi == std::string::npos) semi = pairs.size();
        std::string pair = pairs.substr(pos, semi - pos);
        pos = semi + 1;
        const size_t b = pair.find_first_not_of(" \t");
        const size_t e = pair.find_last_not_of(" \t");
        if (b == std::string::npos) continue;
        pair = pair.substr(b, e - b + 1);
        const size_t eq = pair.find('=');
        if (eq == std::string::npos || eq == 0) continue;
        // domain includeSubDomains path secure expiry name value
        lines.push_back(host + "\tFALSE\t/\tFALSE\t" + std::to_string(expiry) +
                        "\t" + pair.substr(0, eq) + "\t" + pair.substr(eq + 1));
    }
    return lines;
}

} // namespace fnrelay
} // namespace mybooks

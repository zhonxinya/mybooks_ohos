#pragma once

#include <atomic>
#include <mutex>
#include <string>

namespace talebook {

struct HttpResponse {
    int statusCode = 0;
    std::string body;
    std::string error;
    bool ok() const { return statusCode >= 200 && statusCode < 300 && error.empty(); }
};

class HttpClient {
public:
    static HttpClient &instance();

    void setBaseUrl(const std::string &service, const std::string &url);
    std::string getBaseUrl(const std::string &service) const;
    void setCookieDir(const std::string &dir);
    void setSslVerify(bool verify);
    // FN Connect 中继桥接（计划#254 阶段2）：JS 层注入 kit 会话 cookie（含
    // entry-token 门钥匙）；空串=清除。仅 FN 中继域请求生效，直连不受影响。
    void setFnCookie(const std::string &pairs);
    std::string fnCookieFor(const std::string &url) const;
    /** 连接层性能日志开关（默认关；pref `http_perf_log=true` 时开启）。 */
    void setMetricsEnabled(bool enabled);
    bool sslVerify() const { return sslVerify_; }
    void loadCookies();
    void saveCookies();
    void clearCookies();

    HttpResponse get(const std::string &service, const std::string &path,
                     const std::string &query = "", long connectTimeoutSec = 5,
                     long timeoutSec = 30);
    HttpResponse post(const std::string &service, const std::string &path,
                      const std::string &body, const std::string &contentType = "application/json");
    HttpResponse postForm(const std::string &service, const std::string &path,
                          const std::string &formBody);
    HttpResponse downloadToFile(const std::string &service, const std::string &path,
                                const std::string &destPath, const std::string &query = "");
    HttpResponse downloadUrlToFile(const std::string &url, const std::string &destPath);
    /** 预热 DNS / TLS session；连接已被本线程 handle 复用，预热即可让首个用户请求直接复用这条连接 */
    HttpResponse warmConnection(const std::string &service);

private:
    HttpClient() = default;
    HttpResponse request(const std::string &method, const std::string &service,
                         const std::string &path, const std::string &body,
                         const std::string &contentType);
    std::string buildUrl(const std::string &service, const std::string &path,
                         const std::string &query) const;

    // #1668：UI 线程保存服务商地址与请求线程拼接 URL 并发，std::string
    // 无锁读写=堆缓冲破坏（UAF/double-free 形态）；base 成员统一持锁访问。
    // 板上 SIGSEGV（MyBooksHttp worker，后台化+切身份并发时刻）同源补漏：
    // cookieDir_/cookieData_ 此前裸奔——worker 按值拷贝 cookieDir_ 时
    // napi 线程 setCookieDir 正在写同一 string。
    mutable std::mutex baseMutex_;
    std::string talebookBase_;
    std::string sonovelBase_;
    std::string cookieDir_;  // baseMutex_ 守护（读经 cookieDirCopy）
    std::string cookieData_; // baseMutex_ 守护
    std::string fnCookie_; // 计划#254：FN 门 cookie（baseMutex_ 守护）
    std::atomic<bool> sslVerify_{true};
    /** 持锁取 cookieDir_ 快照（请求线程用，避免拷贝与写并发）。 */
    std::string cookieDirCopy() const;
};

} // namespace talebook

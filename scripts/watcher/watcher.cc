/**
 * [INPUT]: 小智待机状态、滚轮/触屏、独占音频任务、本机 STA 网络就绪状态和本机构建时注入的配对参数。
 * [OUTPUT]: 向 WatcherLink 双向认证并传送事件和 PCM，回显加密状态。
 * [POS]: 仅随 Watcher 编译，队列隔离网络与收音，脱机恢复小智。
 * [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
 */
#include "application.h"
#include "board.h"
#include "display.h"
#include "watcher_private.h"
#include "esp_random.h"
#include "esp_log.h"
#include "esp_netif.h"
#include "freertos/queue.h"
#include "esp_timer.h"
#include "mbedtls/gcm.h"
#include "mbedtls/md.h"
#include "lwip/sockets.h"
#include "lwip/tcp.h"
#include <atomic>
#include <cstring>

namespace {
struct Frame {
    uint8_t code;
    uint8_t audio[320];
};
static_assert(sizeof(Frame) == 321);
QueueHandle_t outgoing;
std::atomic<bool> online{false}, failed{false}, recording{false}, yielded{false};
std::atomic<int> page{1};
std::atomic<uint32_t> deadline{0};
// 唤醒后默认停在电脑应用页，滚轮立即可用；小智页仍保留原生音量。
constexpr int kHomePage = 1;
constexpr const char* kPageNames[] = {"小智", "电脑应用", "语音输入", "小 E"};
uint32_t millisNow() { return esp_timer_get_time() / 1000; }
bool idle() { return Application::GetInstance().GetDeviceState() == kDeviceStateIdle; }
void notify(const std::string& text) {
    Application::GetInstance().Schedule([text] {
        // 状态和选中的应用名要能看清，默认 3 秒太短。
        if (auto display = Board::GetInstance().GetDisplay()) display->ShowNotification(text, 6000);
    });
}
void enqueue(uint8_t code) {
    Frame frame{code};
    if (!xQueueSend(outgoing, &frame, 0)) failed = true;
}

struct Channel {
    int fd;
    mbedtls_gcm_context aes;
    uint64_t tx = 0, rx = 0;
    explicit Channel(int socket) : fd(socket) { mbedtls_gcm_init(&aes); }
    ~Channel() { mbedtls_gcm_free(&aes); close(fd); }
    bool transfer(uint8_t* data, size_t size, bool writing) {
        while (size) {
            int n = writing ? send(fd, data, size, 0) : recv(fd, data, size, 0);
            if (n <= 0) return false;
            data += n;
            size -= n;
        }
        return true;
    }
    static void nonce(uint8_t* iv, uint64_t count) {
        for (int i = 11; i >= 4; --i, count >>= 8) iv[i] = count & 255;
    }
    bool writeFrame(const Frame& frame) {
        uint8_t bytes[337], iv[12] = {1};
        nonce(iv, tx++);
        return mbedtls_gcm_crypt_and_tag(&aes, MBEDTLS_GCM_ENCRYPT, sizeof(frame), iv, 12,
            nullptr, 0, reinterpret_cast<const uint8_t*>(&frame), bytes, 16, bytes + 321) == 0 &&
            transfer(bytes, sizeof(bytes), true);
    }
    bool readStatus(bool hello) {
        uint8_t bytes[80], iv[12] = {2}, label[65] = {};
        nonce(iv, rx++);
        if (!transfer(bytes, sizeof(bytes), false) ||
            mbedtls_gcm_auth_decrypt(&aes, 64, iv, 12, nullptr, 0, bytes + 64, 16, bytes, label)) return false;
        std::string text(reinterpret_cast<char*>(label));
        if (hello) return text == "PocketDesk";
        if (text != "PocketDesk" && text != "已取消") {
            if (recording && text != "听写中" && text != "小 E · 收音中") recording = false;
            notify(text);
        }
        return true;
    }
    bool handshake() {
        uint8_t challenge[64], key[32];
        esp_fill_random(challenge + 32, 32);
        if (!transfer(challenge, 32, false) || !transfer(challenge + 32, 32, true)) return false;
        if (mbedtls_md_hmac(mbedtls_md_info_from_type(MBEDTLS_MD_SHA256),
                watcherSecret, 32, challenge, 64, key) ||
            mbedtls_gcm_setkey(&aes, MBEDTLS_CIPHER_ID_AES, key, 256)) return false;
        return writeFrame(Frame{}) && readStatus(true);
    }
    void run() {
        sockaddr_in host{};
        host.sin_family = AF_INET;
        host.sin_port = htons(41765);
        host.sin_addr.s_addr = inet_addr(watcherHost);
        timeval limit{2,0};
        int yes = 1;
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, sizeof(limit));
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, sizeof(limit));
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &yes, sizeof(yes));
        if (connect(fd, reinterpret_cast<sockaddr*>(&host), sizeof(host)) || !handshake()) return;
        xQueueReset(outgoing);
        failed = false;
        ESP_LOGI("pd_link", "authenticated");
        online = true;
        yielded = false;
        page = kHomePage;
        deadline = millisNow() + 15000;
        if (idle()) notify(kPageNames[kHomePage]);
        uint32_t ping = millisNow(), last = ping;
        while (!failed && millisNow() - last < 5000) {
            if (page && !idle()) {
                // 小智自己在说话或收音，先把滚轮和按键还给它，空闲后再回到电脑应用页。
                recording = false;
                yielded = true;
                page = 0;
                enqueue(4);
            } else if (yielded && idle()) {
                yielded = false;
                page = kHomePage;
                deadline = millisNow() + 15000;
                notify(kPageNames[kHomePage]);
            } else if (page >= 2 && (int32_t)(millisNow() - deadline.load()) >= 0) {
                // 只有语音输入和小 E 会超时回首页，电脑应用页常驻。
                recording = false;
                page = kHomePage;
                deadline = millisNow() + 15000;
                notify(kPageNames[kHomePage]);
            }
            Frame frame{};
            if (xQueueReceive(outgoing, &frame, pdMS_TO_TICKS(10)) && !writeFrame(frame)) break;
            if (millisNow() - ping >= 1500) {
                if (!writeFrame(Frame{})) break;
                ping = millisNow();
            }
            uint8_t first;
            int n = recv(fd, &first, 1, MSG_PEEK | MSG_DONTWAIT);
            if (n == 0 || (n < 0 && errno != EWOULDBLOCK && errno != EAGAIN)) break;
            if (n > 0) {
                if (!readStatus(false)) break;
                last = millisNow();
            }
        }
        ESP_LOGI("pd_link", "disconnected");
        online = false;
        recording = false;
        yielded = false;
        page = kHomePage;
    }
};
}

// ---- 交互只在小智空闲时接管 ----
void watcherPage(int direction) {
    if (!online || !idle() || recording) {
        ESP_LOGI("pd_page", "refused online=%d idle=%d recording=%d", (int)online, (int)idle(), (int)recording);
        return;
    }
    if (page == 1) enqueue(4);
    int next = direction == 0 ? 0 : (page + direction + 4) % 4;
    deadline = millisNow() + 15000;
    page = next;
    notify(kPageNames[next]);
    ESP_LOGI("pd_page", "page=%d %s", next, kPageNames[next]);
}
// 三击只在电脑应用页和小智页之间来回切，不经过语音输入和小 E。
void watcherToggle() {
    if (!online || !idle() || recording) return;
    watcherPage(page == kHomePage ? 0 : kHomePage);
}
bool watcherRotate(bool clockwise) {
    if (!online || !idle() || !page) return false;
    if (page == kHomePage) {
        deadline = millisNow() + 15000;
        enqueue(clockwise ? 1 : 2);
    } else if (!recording) watcherPage(clockwise ? 1 : -1);
    return true;
}
bool watcherPress(bool twice) {
    if (!online || !idle()) return false;
    if (recording.exchange(false)) {
        enqueue(8);
        page = kHomePage;
        deadline = millisNow() + 15000;
        return true;
    }
    if (twice || page >= 2) {
        deadline = millisNow() + 50000;
        page = twice ? 2 : page.load();
        enqueue(page == 3 ? 6 : 5);
        recording = true;
        return true;
    }
    if (page == kHomePage) {
        enqueue(3);
        page = kHomePage;
        deadline = millisNow() + 15000;
        return true;
    }
    return false;
}

bool watcherRecording() { return online && recording && idle(); }
void watcherSamples(const int16_t* samples, size_t count) {
    if (!watcherRecording() || count < 160) return;
    Frame frame{7};
    for (int i = 0; i < 160; i++) memcpy(frame.audio + 2*i, samples + i*(count/160), 2);
    if (!xQueueSend(outgoing, &frame, 0)) failed = true;
}

// 板级初始化早于网络栈就绪，此时调用 socket() 会触发 lwIP tcpip_mbox 断言并重启整机。
// 只读 esp_netif 的 STA 记录判断，不经过 tcpip_mbox，未初始化时也安全。
bool watcherNetworkReady() {
    esp_netif_t* netif = esp_netif_get_handle_from_ifkey("WIFI_STA_DEF");
    if (!netif) return false;
    esp_netif_ip_info_t ip{};
    return esp_netif_get_ip_info(netif, &ip) == ESP_OK && ip.ip.addr != 0;
}

void watcherStart() {
    outgoing = xQueueCreate(24, sizeof(Frame));
    if (!outgoing) return;
    xTaskCreate([](void*) {
        for (;;) {
            if (!watcherNetworkReady()) {
                vTaskDelay(pdMS_TO_TICKS(1000));
                continue;
            }
            int fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
            if (fd >= 0) Channel(fd).run();
            vTaskDelay(pdMS_TO_TICKS(4000));
        }
    }, "pd_link", 8192, nullptr, 4, nullptr);
}

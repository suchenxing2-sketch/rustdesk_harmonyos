#include "camera_h264_encoder.h"

#include <arpa/inet.h>
#include <fcntl.h>
#include <hilog/log.h>
#include <multimedia/player_framework/native_avbuffer.h>
#include <multimedia/player_framework/native_avcodec_base.h>
#include <multimedia/player_framework/native_avcodec_videoencoder.h>
#include <multimedia/player_framework/native_avformat.h>
#include <native_window/external_window.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <unistd.h>

#include <atomic>
#include <cerrno>
#include <condition_variable>
#include <cstdint>
#include <cstring>
#include <deque>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#undef LOG_DOMAIN
#undef LOG_TAG
#define LOG_DOMAIN 0x5253
#define LOG_TAG "ReskCamH264"

namespace resk_cam {
namespace {

constexpr size_t kMaxQueuePackets = 64;
constexpr size_t kMaxQueueBytes = 2 * 1024 * 1024;
constexpr int kConnectTimeoutSec = 2;

struct Packet {
    std::vector<uint8_t> data;
    bool is_key_or_cfg = false;
};

std::mutex g_lifecycle_mutex;
std::mutex g_queue_mutex;
std::condition_variable g_queue_cv;
std::deque<Packet> g_queue;
size_t g_queue_bytes = 0;

std::atomic<bool> g_running{false};
std::atomic<bool> g_connected{false};
std::atomic<int> g_sock{-1};

OH_AVCodec* g_encoder = nullptr;
OHNativeWindow* g_window = nullptr;
std::thread g_sender_thread;
std::atomic<uint64_t> g_sent_packets{0};

bool SendAll(int fd, const uint8_t* buf, size_t len) {
    size_t sent = 0;
    while (sent < len && g_running.load()) {
        ssize_t n = send(fd, buf + sent, len - sent, MSG_NOSIGNAL);
        if (n > 0) {
            sent += static_cast<size_t>(n);
            continue;
        }
        if (n < 0 && errno == EINTR) {
            continue;
        }
        return false;
    }
    return sent == len;
}

int ConnectTcpWithTimeout(const std::string& host, int32_t port) {
    struct addrinfo hints {};
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;

    std::string port_str = std::to_string(port);
    struct addrinfo* res = nullptr;
    int gai = getaddrinfo(host.c_str(), port_str.c_str(), &hints, &res);
    if (gai != 0 || res == nullptr) {
        OH_LOG_Print(LOG_APP, LOG_ERROR, LOG_DOMAIN, LOG_TAG,
                     "getaddrinfo failed for %{public}s:%{public}d", host.c_str(), port);
        return -1;
    }

    int sock = -1;
    for (struct addrinfo* p = res; p != nullptr; p = p->ai_next) {
        sock = socket(p->ai_family, p->ai_socktype, p->ai_protocol);
        if (sock < 0) {
            continue;
        }
        int flags = fcntl(sock, F_GETFL, 0);
        fcntl(sock, F_SETFL, flags | O_NONBLOCK);

        int rc = connect(sock, p->ai_addr, p->ai_addrlen);
        if (rc == 0) {
            fcntl(sock, F_SETFL, flags);
            break;
        }
        if (errno == EINPROGRESS) {
            fd_set wfds;
            FD_ZERO(&wfds);
            FD_SET(sock, &wfds);
            struct timeval tv {};
            tv.tv_sec = kConnectTimeoutSec;
            tv.tv_usec = 0;
            int sel = select(sock + 1, nullptr, &wfds, nullptr, &tv);
            if (sel > 0) {
                int so_err = 0;
                socklen_t slen = sizeof(so_err);
                if (getsockopt(sock, SOL_SOCKET, SO_ERROR, &so_err, &slen) == 0 && so_err == 0) {
                    fcntl(sock, F_SETFL, flags);
                    break;
                }
            }
        }
        close(sock);
        sock = -1;
    }
    freeaddrinfo(res);

    if (sock >= 0) {
        int one = 1;
        setsockopt(sock, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
        struct timeval snd_tv {};
        snd_tv.tv_sec = 3;
        snd_tv.tv_usec = 0;
        setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &snd_tv, sizeof(snd_tv));
    }
    return sock;
}

void SenderLoop() {
    while (g_running.load()) {
        Packet pkt;
        {
            std::unique_lock<std::mutex> lock(g_queue_mutex);
            g_queue_cv.wait(lock, [] { return !g_queue.empty() || !g_running.load(); });
            if (!g_running.load()) {
                break;
            }
            pkt = std::move(g_queue.front());
            g_queue.pop_front();
            g_queue_bytes -= pkt.data.size();
        }
        int fd = g_sock.load();
        if (fd < 0) {
            break;
        }
        uint32_t len_be = htonl(static_cast<uint32_t>(pkt.data.size()));
        if (!SendAll(fd, reinterpret_cast<const uint8_t*>(&len_be), sizeof(len_be)) ||
            !SendAll(fd, pkt.data.data(), pkt.data.size())) {
            OH_LOG_Print(LOG_APP, LOG_WARN, LOG_DOMAIN, LOG_TAG,
                         "TCP send failed after %{public}llu packets",
                         static_cast<unsigned long long>(g_sent_packets.load()));
            g_connected.store(false);
            g_running.store(false);
            break;
        }
        uint64_t count = ++g_sent_packets;
        if (count == 1 || count == 30) {
            OH_LOG_Print(LOG_APP, LOG_WARN, LOG_DOMAIN, LOG_TAG,
                         "Sent H264 packet #%{public}llu (%zu bytes)",
                         static_cast<unsigned long long>(count), pkt.data.size());
        }
    }
}

void OnCodecError(OH_AVCodec* codec, int32_t error_code, void* user_data) {
    (void)codec;
    (void)user_data;
    OH_LOG_Print(LOG_APP, LOG_ERROR, LOG_DOMAIN, LOG_TAG,
                 "OH_VideoEncoder error: %{public}d", error_code);
}

void OnStreamChanged(OH_AVCodec* codec, OH_AVFormat* format, void* user_data) {
    (void)codec;
    (void)format;
    (void)user_data;
}

void OnNeedInputBuffer(OH_AVCodec* codec, uint32_t index, OH_AVBuffer* buffer, void* user_data) {
    (void)codec;
    (void)index;
    (void)buffer;
    (void)user_data;
}

void OnNewOutputBuffer(OH_AVCodec* codec, uint32_t index, OH_AVBuffer* buffer, void* user_data) {
    (void)user_data;
    if (buffer != nullptr && g_running.load() && g_connected.load()) {
        OH_AVCodecBufferAttr attr {};
        if (OH_AVBuffer_GetBufferAttr(buffer, &attr) == AV_ERR_OK && attr.size > 0) {
            uint8_t* addr = OH_AVBuffer_GetAddr(buffer);
            if (addr != nullptr) {
                const bool important =
                    (attr.flags & AVCODEC_BUFFER_FLAGS_CODEC_DATA) != 0 ||
                    (attr.flags & AVCODEC_BUFFER_FLAGS_SYNC_FRAME) != 0;
                std::lock_guard<std::mutex> lock(g_queue_mutex);
                if (g_queue.size() >= kMaxQueuePackets || g_queue_bytes >= kMaxQueueBytes) {
                    if (!important) {
                        OH_VideoEncoder_FreeOutputBuffer(codec, index);
                        return;
                    }
                    // Evict oldest non-config packet to keep latency low.
                    for (auto it = g_queue.begin(); it != g_queue.end(); ++it) {
                        if (!it->is_key_or_cfg) {
                            g_queue_bytes -= it->data.size();
                            g_queue.erase(it);
                            break;
                        }
                    }
                }
                Packet pkt;
                pkt.is_key_or_cfg = important;
                pkt.data.assign(addr + attr.offset, addr + attr.offset + attr.size);
                g_queue_bytes += pkt.data.size();
                g_queue.push_back(std::move(pkt));
                g_queue_cv.notify_one();
            }
        }
    }
    OH_VideoEncoder_FreeOutputBuffer(codec, index);
}

void StopLocked() {
    g_running.store(false);
    g_connected.store(false);
    g_queue_cv.notify_all();

    if (g_encoder != nullptr) {
        OH_VideoEncoder_Stop(g_encoder);
        OH_VideoEncoder_Destroy(g_encoder);
        g_encoder = nullptr;
    }
    if (g_window != nullptr) {
        OH_NativeWindow_DestroyNativeWindow(g_window);
        g_window = nullptr;
    }

    int fd = g_sock.exchange(-1);
    if (fd >= 0) {
        shutdown(fd, SHUT_RDWR);
        close(fd);
    }

    if (g_sender_thread.joinable()) {
        g_sender_thread.join();
    }

    std::lock_guard<std::mutex> qlock(g_queue_mutex);
    g_queue.clear();
    g_queue_bytes = 0;
    g_sent_packets.store(0);
}

}  // namespace

std::string StartH264(const std::string& host,
                      int32_t tcp_port,
                      int32_t width,
                      int32_t height,
                      int32_t bitrate,
                      int32_t fps,
                      const std::string& token) {
    std::lock_guard<std::mutex> lock(g_lifecycle_mutex);
    StopLocked();

    if (host.empty() || tcp_port <= 0 || width <= 0 || height <= 0) {
        OH_LOG_Print(LOG_APP, LOG_ERROR, LOG_DOMAIN, LOG_TAG, "StartH264 invalid args");
        return "";
    }

    int sock = ConnectTcpWithTimeout(host, tcp_port);
    if (sock < 0) {
        OH_LOG_Print(LOG_APP, LOG_ERROR, LOG_DOMAIN, LOG_TAG,
                     "StartH264 TCP connect failed to %{public}s:%{public}d",
                     host.c_str(), tcp_port);
        return "";
    }

    g_sock.store(sock);
    g_running.store(true);
    g_connected.store(true);

    std::string handshake = "RESK-H264 " + token + " " + std::to_string(width) + " " +
                            std::to_string(height) + "\n";
    if (!SendAll(sock, reinterpret_cast<const uint8_t*>(handshake.data()), handshake.size())) {
        OH_LOG_Print(LOG_APP, LOG_ERROR, LOG_DOMAIN, LOG_TAG, "StartH264 handshake failed");
        StopLocked();
        return "";
    }

    OH_AVCodec* encoder = OH_VideoEncoder_CreateByMime(OH_AVCODEC_MIMETYPE_VIDEO_AVC);
    if (encoder == nullptr) {
        OH_LOG_Print(LOG_APP, LOG_ERROR, LOG_DOMAIN, LOG_TAG,
                     "OH_VideoEncoder_CreateByMime(H264) failed");
        StopLocked();
        return "";
    }
    g_encoder = encoder;

    OH_AVFormat* format = OH_AVFormat_Create();
    OH_AVFormat_SetIntValue(format, OH_MD_KEY_WIDTH, width);
    OH_AVFormat_SetIntValue(format, OH_MD_KEY_HEIGHT, height);
    OH_AVFormat_SetDoubleValue(format, OH_MD_KEY_FRAME_RATE, static_cast<double>(fps > 0 ? fps : 30));
    OH_AVFormat_SetLongValue(format, OH_MD_KEY_BITRATE,
                             static_cast<int64_t>(bitrate > 0 ? bitrate : 1500000));
    OH_AVFormat_SetIntValue(format, OH_MD_KEY_I_FRAME_INTERVAL, 1000);
    OH_AVFormat_SetIntValue(format, OH_MD_KEY_PIXEL_FORMAT, AV_PIXEL_FORMAT_SURFACE_FORMAT);
    OH_AVFormat_SetIntValue(format, OH_MD_KEY_VIDEO_ENCODE_BITRATE_MODE, CBR);
    OH_AVFormat_SetIntValue(format, OH_MD_KEY_PROFILE, AVC_PROFILE_BASELINE);

    OH_AVErrCode cfg_ret = OH_VideoEncoder_Configure(encoder, format);
    OH_AVFormat_Destroy(format);
    if (cfg_ret != AV_ERR_OK) {
        OH_LOG_Print(LOG_APP, LOG_ERROR, LOG_DOMAIN, LOG_TAG,
                     "OH_VideoEncoder_Configure failed: %{public}d", static_cast<int>(cfg_ret));
        StopLocked();
        return "";
    }

    OH_AVCodecCallback cb = {
        OnCodecError,
        OnStreamChanged,
        OnNeedInputBuffer,
        OnNewOutputBuffer,
    };
    if (OH_VideoEncoder_RegisterCallback(encoder, cb, nullptr) != AV_ERR_OK) {
        OH_LOG_Print(LOG_APP, LOG_ERROR, LOG_DOMAIN, LOG_TAG,
                     "OH_VideoEncoder_RegisterCallback failed");
        StopLocked();
        return "";
    }

    OHNativeWindow* window = nullptr;
    if (OH_VideoEncoder_GetSurface(encoder, &window) != AV_ERR_OK || window == nullptr) {
        OH_LOG_Print(LOG_APP, LOG_ERROR, LOG_DOMAIN, LOG_TAG,
                     "OH_VideoEncoder_GetSurface failed");
        StopLocked();
        return "";
    }
    g_window = window;

    uint64_t surface_id = 0;
    if (OH_NativeWindow_GetSurfaceId(window, &surface_id) != 0 || surface_id == 0) {
        OH_LOG_Print(LOG_APP, LOG_ERROR, LOG_DOMAIN, LOG_TAG,
                     "OH_NativeWindow_GetSurfaceId failed");
        StopLocked();
        return "";
    }

    if (OH_VideoEncoder_Prepare(encoder) != AV_ERR_OK) {
        OH_LOG_Print(LOG_APP, LOG_ERROR, LOG_DOMAIN, LOG_TAG,
                     "OH_VideoEncoder_Prepare failed");
        StopLocked();
        return "";
    }

    g_sender_thread = std::thread(SenderLoop);

    if (OH_VideoEncoder_Start(encoder) != AV_ERR_OK) {
        OH_LOG_Print(LOG_APP, LOG_ERROR, LOG_DOMAIN, LOG_TAG,
                     "OH_VideoEncoder_Start failed");
        StopLocked();
        return "";
    }

    OH_LOG_Print(LOG_APP, LOG_WARN, LOG_DOMAIN, LOG_TAG,
                 "StartH264 ok: %{public}dx%{public}d @%{public}dfps %{public}dbps "
                 "-> %{public}s:%{public}d surfaceId=%{public}llu",
                 width, height, fps, bitrate, host.c_str(), tcp_port,
                 static_cast<unsigned long long>(surface_id));
    return std::to_string(surface_id);
}

void StopH264() {
    std::lock_guard<std::mutex> lock(g_lifecycle_mutex);
    StopLocked();
}

bool IsH264Connected() {
    if (!g_connected.load() || !g_running.load()) {
        return false;
    }
    int fd = g_sock.load();
    if (fd < 0) {
        return false;
    }
    // Detect peer-initiated TCP FIN/RST even when no packets are being sent.
    char peek = 0;
    ssize_t r = recv(fd, &peek, 1, MSG_PEEK | MSG_DONTWAIT);
    if (r == 0 || (r < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)) {
        OH_LOG_Print(LOG_APP, LOG_WARN, LOG_DOMAIN, LOG_TAG,
                     "TCP peer closed (recv=%{public}zd errno=%{public}d)", r, errno);
        g_connected.store(false);
        return false;
    }
    return true;
}

}  // namespace resk_cam

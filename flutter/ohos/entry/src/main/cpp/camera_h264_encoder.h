#pragma once

#include <cstdint>
#include <string>

namespace resk_cam {

// Connects a low-latency TCP socket to host:tcp_port, sends the RESK-H264
// handshake, starts a HarmonyOS hardware H.264 encoder in Surface mode, and
// returns the decimal surfaceId string (empty string on failure).
std::string StartH264(const std::string& host,
                      int32_t tcp_port,
                      int32_t width,
                      int32_t height,
                      int32_t bitrate,
                      int32_t fps,
                      const std::string& token);

void StopH264();

bool IsH264Connected();

}  // namespace resk_cam

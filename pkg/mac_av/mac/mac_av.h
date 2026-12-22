#ifndef FRETCOACH_MAC_AV_H
#define FRETCOACH_MAC_AV_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Authorization status: 0 = not determined, 1 = restricted, 2 = denied, 3 = authorized
int32_t mac_av_mic_auth_status(void);
int32_t mac_av_cam_auth_status(void);

// Live CoreAudio input (AudioQueue, mono float32)
int32_t  mac_av_audio_in_start(uint32_t sample_rate);
void     mac_av_audio_in_stop(void);
uint64_t mac_av_audio_in_read(float *dst, size_t dst_len);
uint64_t mac_av_audio_in_dropped(void);

// Live CoreAudio output (AudioQueue, stereo interleaved float32)
int32_t  mac_av_audio_out_start(uint32_t sample_rate);
void     mac_av_audio_out_stop(void);
uint64_t mac_av_audio_out_write(const float *src, size_t src_len);
uint64_t mac_av_audio_out_buffered(void);

// Live AVFoundation webcam capture (latest RGBA8 frame mailbox)
int32_t  mac_av_cam_start(void);
void     mac_av_cam_stop(void);
uint32_t mac_av_cam_width(void);
uint32_t mac_av_cam_height(void);
uint64_t mac_av_cam_seq(void);
uint64_t mac_av_cam_copy_rgba(uint8_t *dst, size_t dst_len);

// CoreAudio input device enumeration & selection (built-in mic vs. USB audio interface)
// Input-only CoreAudio devices, in CoreAudio's stable enumeration order.
uint32_t mac_av_audio_in_device_count(void);
// Writes the UTF-8 device name (NUL-terminated, truncated to dst_len - 1) into dst.
// Returns bytes written (0 when index is out of range or dst_len == 0).
uint64_t mac_av_audio_in_device_name(uint32_t index, uint8_t *dst, size_t dst_len);
// Stores the device UID as the preferred input device and applies it to the live
// AudioQueue if one is open (also applied on every subsequent start/restart).
// Returns 0 on success, -1 for an out-of-range index, -2 if the device has no UID.
int32_t  mac_av_audio_in_select_device(uint32_t index);

// Optional ONNX Runtime C API probe via runtime dlopen (zero compile-time headers).
// Never fails at link time and never crashes if libonnxruntime.dylib is not installed.
// Returns 1 when libonnxruntime + OrtGetApiBase resolve, 0 otherwise.
int32_t  mac_av_ort_available(void);
// Copies the resolved ONNX Runtime version string (UTF-8, NUL-terminated) into dst.
// Returns bytes written (0 when ONNX Runtime is unavailable or dst_len == 0).
uint64_t mac_av_ort_version(uint8_t *dst, size_t dst_len);

#ifdef __cplusplus
}
#endif

#endif

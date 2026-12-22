#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <dlfcn.h>
#import <os/lock.h>
#import <stdatomic.h>
#import <string.h>
#import <stdlib.h>

#include "mac_av.h"

// ============================================================================
// 1. Authorization Status Helpers
// ============================================================================

static int32_t map_av_auth(AVAuthorizationStatus st) {
    switch (st) {
        case AVAuthorizationStatusNotDetermined: return 0;
        case AVAuthorizationStatusRestricted:    return 1;
        case AVAuthorizationStatusDenied:        return 2;
        case AVAuthorizationStatusAuthorized:    return 3;
    }
    return 0;
}

int32_t mac_av_mic_auth_status(void) {
    return map_av_auth([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio]);
}

int32_t mac_av_cam_auth_status(void) {
    return map_av_auth([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo]);
}

// ============================================================================
// 2. Lock-Free SPSC Float Ring Buffer (used by CoreAudio In & Out)
// ============================================================================

#define AUDIO_RING_CAP  65536u
#define AUDIO_RING_MASK (AUDIO_RING_CAP - 1u)

typedef struct {
    float buf[AUDIO_RING_CAP];
    _Atomic uint64_t write_pos;
    _Atomic uint64_t read_pos;
    _Atomic uint64_t dropped;
} AudioRing;

static uint64_t ring_push(AudioRing *r, const float *src, uint64_t count) {
    uint64_t w = atomic_load_explicit(&r->write_pos, memory_order_relaxed);
    uint64_t rd = atomic_load_explicit(&r->read_pos, memory_order_acquire);
    uint64_t avail = AUDIO_RING_CAP - (w - rd);
    uint64_t to_write = count < avail ? count : avail;
    if (count > to_write) {
        atomic_fetch_add_explicit(&r->dropped, count - to_write, memory_order_relaxed);
    }
    for (uint64_t i = 0; i < to_write; i++) {
        r->buf[(w + i) & AUDIO_RING_MASK] = src[i];
    }
    atomic_store_explicit(&r->write_pos, w + to_write, memory_order_release);
    return to_write;
}

static uint64_t ring_pop(AudioRing *r, float *dst, uint64_t cap) {
    uint64_t rd = atomic_load_explicit(&r->read_pos, memory_order_relaxed);
    uint64_t w = atomic_load_explicit(&r->write_pos, memory_order_acquire);
    uint64_t avail = w - rd;
    uint64_t to_read = cap < avail ? cap : avail;
    for (uint64_t i = 0; i < to_read; i++) {
        dst[i] = r->buf[(rd + i) & AUDIO_RING_MASK];
    }
    atomic_store_explicit(&r->read_pos, rd + to_read, memory_order_release);
    return to_read;
}

static uint64_t ring_len(AudioRing *r) {
    uint64_t w = atomic_load_explicit(&r->write_pos, memory_order_acquire);
    uint64_t rd = atomic_load_explicit(&r->read_pos, memory_order_acquire);
    return w - rd;
}

// ============================================================================
// 3. Live CoreAudio Input (AudioQueue, Mono Float32)
// ============================================================================

#define NUM_AUDIO_BUFS 3

static AudioQueueRef g_in_queue = NULL;
static AudioQueueBufferRef g_in_bufs[NUM_AUDIO_BUFS] = { NULL, NULL, NULL };
static AudioRing g_in_ring;
static _Atomic bool g_in_running = false;

// Preferred input device UID (selected through mac_av_audio_in_select_device).
static os_unfair_lock g_dev_lock = OS_UNFAIR_LOCK_INIT;
static char g_preferred_in_uid[256] = { 0 };
static bool g_has_preferred_in = false;

static void apply_preferred_input_device(AudioQueueRef q) {
    if (q == NULL) return;
    os_unfair_lock_lock(&g_dev_lock);
    bool has = g_has_preferred_in;
    char uid_buf[256];
    if (has) {
        memcpy(uid_buf, g_preferred_in_uid, sizeof(uid_buf));
        uid_buf[sizeof(uid_buf) - 1] = '\0';
    }
    os_unfair_lock_unlock(&g_dev_lock);
    if (!has) return;
    CFStringRef uid = CFStringCreateWithCString(kCFAllocatorDefault, uid_buf, kCFStringEncodingUTF8);
    if (uid != NULL) {
        AudioQueueSetProperty(q, kAudioQueueProperty_CurrentDevice, &uid, sizeof(uid));
        CFRelease(uid);
    }
}

static void audio_in_callback(
    void *user_data,
    AudioQueueRef inAQ,
    AudioQueueBufferRef inBuffer,
    const AudioTimeStamp *inStartTime,
    UInt32 inNumberPacketDescriptions,
    const AudioStreamPacketDescription *inPacketDescs
) {
    (void)user_data;
    (void)inStartTime;
    (void)inNumberPacketDescriptions;
    (void)inPacketDescs;

    if (!atomic_load_explicit(&g_in_running, memory_order_acquire)) {
        return;
    }

    uint64_t sample_count = (uint64_t)(inBuffer->mAudioDataByteSize / sizeof(float));
    if (sample_count > 0 && inBuffer->mAudioData != NULL) {
        ring_push(&g_in_ring, (const float *)inBuffer->mAudioData, sample_count);
    }

    AudioQueueEnqueueBuffer(inAQ, inBuffer, 0, NULL);
}

int32_t mac_av_audio_in_start(uint32_t sample_rate) {
    if (atomic_load(&g_in_running)) {
        return 0;
    }
    if (sample_rate == 0) {
        sample_rate = 48000;
    }

    atomic_store(&g_in_ring.write_pos, 0);
    atomic_store(&g_in_ring.read_pos, 0);
    atomic_store(&g_in_ring.dropped, 0);

    AudioStreamBasicDescription fmt;
    memset(&fmt, 0, sizeof(fmt));
    fmt.mSampleRate = (Float64)sample_rate;
    fmt.mFormatID = kAudioFormatLinearPCM;
    fmt.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    fmt.mFramesPerPacket = 1;
    fmt.mChannelsPerFrame = 1;
    fmt.mBitsPerChannel = 32;
    fmt.mBytesPerPacket = sizeof(float);
    fmt.mBytesPerFrame = sizeof(float);

    OSStatus st = AudioQueueNewInput(&fmt, audio_in_callback, NULL, NULL, NULL, 0, &g_in_queue);
    if (st != noErr || g_in_queue == NULL) {
        return (int32_t)st;
    }

    // Route the queue to the user's chosen input (built-in mic or USB guitar interface).
    apply_preferred_input_device(g_in_queue);

    // ~20 ms chunks at 48 kHz (960 frames)
    UInt32 frames = sample_rate / 50;
    if (frames < 256) frames = 256;
    if (frames > 4096) frames = 4096;
    UInt32 byte_size = frames * sizeof(float);

    for (int i = 0; i < NUM_AUDIO_BUFS; i++) {
        st = AudioQueueAllocateBuffer(g_in_queue, byte_size, &g_in_bufs[i]);
        if (st != noErr) {
            mac_av_audio_in_stop();
            return (int32_t)st;
        }
        AudioQueueEnqueueBuffer(g_in_queue, g_in_bufs[i], 0, NULL);
    }

    atomic_store_explicit(&g_in_running, true, memory_order_release);
    st = AudioQueueStart(g_in_queue, NULL);
    if (st != noErr) {
        mac_av_audio_in_stop();
        return (int32_t)st;
    }
    return 0;
}

void mac_av_audio_in_stop(void) {
    atomic_store_explicit(&g_in_running, false, memory_order_release);
    if (g_in_queue != NULL) {
        AudioQueueStop(g_in_queue, true);
        AudioQueueDispose(g_in_queue, true);
        g_in_queue = NULL;
    }
    for (int i = 0; i < NUM_AUDIO_BUFS; i++) {
        g_in_bufs[i] = NULL;
    }
}

uint64_t mac_av_audio_in_read(float *dst, size_t dst_len) {
    if (dst == NULL || dst_len == 0) return 0;
    return ring_pop(&g_in_ring, dst, (uint64_t)dst_len);
}

uint64_t mac_av_audio_in_dropped(void) {
    return atomic_load_explicit(&g_in_ring.dropped, memory_order_relaxed);
}

// ============================================================================
// 4. Live CoreAudio Output (AudioQueue, Stereo Interleaved Float32)
// ============================================================================

static AudioQueueRef g_out_queue = NULL;
static AudioQueueBufferRef g_out_bufs[NUM_AUDIO_BUFS] = { NULL, NULL, NULL };
static AudioRing g_out_ring;
static _Atomic bool g_out_running = false;
static UInt32 g_out_chunk_floats = 1024;

static void audio_out_callback(void *user_data, AudioQueueRef outAQ, AudioQueueBufferRef outBuffer) {
    (void)user_data;
    if (!atomic_load_explicit(&g_out_running, memory_order_acquire)) {
        return;
    }

    float *dst = (float *)outBuffer->mAudioData;
    uint64_t need = (uint64_t)g_out_chunk_floats;
    uint64_t got = ring_pop(&g_out_ring, dst, need);
    if (got < need) {
        memset(dst + got, 0, (size_t)(need - got) * sizeof(float));
    }
    outBuffer->mAudioDataByteSize = (UInt32)(need * sizeof(float));
    AudioQueueEnqueueBuffer(outAQ, outBuffer, 0, NULL);
}

int32_t mac_av_audio_out_start(uint32_t sample_rate) {
    if (atomic_load(&g_out_running)) {
        return 0;
    }
    if (sample_rate == 0) {
        sample_rate = 48000;
    }

    atomic_store(&g_out_ring.write_pos, 0);
    atomic_store(&g_out_ring.read_pos, 0);
    atomic_store(&g_out_ring.dropped, 0);

    AudioStreamBasicDescription fmt;
    memset(&fmt, 0, sizeof(fmt));
    fmt.mSampleRate = (Float64)sample_rate;
    fmt.mFormatID = kAudioFormatLinearPCM;
    fmt.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    fmt.mFramesPerPacket = 1;
    fmt.mChannelsPerFrame = 2;
    fmt.mBitsPerChannel = 32;
    fmt.mBytesPerPacket = 2 * sizeof(float);
    fmt.mBytesPerFrame = 2 * sizeof(float);

    OSStatus st = AudioQueueNewOutput(&fmt, audio_out_callback, NULL, NULL, NULL, 0, &g_out_queue);
    if (st != noErr || g_out_queue == NULL) {
        return (int32_t)st;
    }

    // ~10.6 ms per stereo buffer at 48 kHz (512 stereo frames = 1024 floats)
    UInt32 frames = 512;
    g_out_chunk_floats = frames * 2;
    UInt32 byte_size = g_out_chunk_floats * sizeof(float);

    atomic_store_explicit(&g_out_running, true, memory_order_release);
    for (int i = 0; i < NUM_AUDIO_BUFS; i++) {
        st = AudioQueueAllocateBuffer(g_out_queue, byte_size, &g_out_bufs[i]);
        if (st != noErr) {
            mac_av_audio_out_stop();
            return (int32_t)st;
        }
        memset(g_out_bufs[i]->mAudioData, 0, byte_size);
        g_out_bufs[i]->mAudioDataByteSize = byte_size;
        AudioQueueEnqueueBuffer(g_out_queue, g_out_bufs[i], 0, NULL);
    }

    st = AudioQueueStart(g_out_queue, NULL);
    if (st != noErr) {
        mac_av_audio_out_stop();
        return (int32_t)st;
    }
    return 0;
}

void mac_av_audio_out_stop(void) {
    atomic_store_explicit(&g_out_running, false, memory_order_release);
    if (g_out_queue != NULL) {
        AudioQueueStop(g_out_queue, true);
        AudioQueueDispose(g_out_queue, true);
        g_out_queue = NULL;
    }
    for (int i = 0; i < NUM_AUDIO_BUFS; i++) {
        g_out_bufs[i] = NULL;
    }
}

uint64_t mac_av_audio_out_write(const float *src, size_t src_len) {
    if (src == NULL || src_len == 0) return 0;
    return ring_push(&g_out_ring, src, (uint64_t)src_len);
}

uint64_t mac_av_audio_out_buffered(void) {
    return ring_len(&g_out_ring);
}

// ============================================================================
// 5. Live AVFoundation Webcam Capture (Latest RGBA8 Mailbox)
// ============================================================================

static os_unfair_lock g_cam_lock = OS_UNFAIR_LOCK_INIT;
static uint8_t *g_cam_rgba = NULL;
static size_t   g_cam_cap = 0;
static uint32_t g_cam_w = 0;
static uint32_t g_cam_h = 0;
static uint64_t g_cam_seq = 0;

@interface FretCoachCamDelegate : NSObject <AVCaptureVideoDataOutputSampleBufferDelegate>
@end

@implementation FretCoachCamDelegate

- (void)captureOutput:(AVCaptureOutput *)output
didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
       fromConnection:(AVCaptureConnection *)connection {
    (void)output;
    (void)connection;

    CVImageBufferRef img = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (img == NULL) return;

    CVPixelBufferLockBaseAddress(img, kCVPixelBufferLock_ReadOnly);
    size_t w = CVPixelBufferGetWidth(img);
    size_t h = CVPixelBufferGetHeight(img);
    size_t bpr = CVPixelBufferGetBytesPerRow(img);
    const uint8_t *src = (const uint8_t *)CVPixelBufferGetBaseAddress(img);

    if (src != NULL && w > 0 && h > 0) {
        size_t need = w * h * 4;
        os_unfair_lock_lock(&g_cam_lock);
        if (need > g_cam_cap) {
            uint8_t *nb = (uint8_t *)realloc(g_cam_rgba, need);
            if (nb != NULL) {
                g_cam_rgba = nb;
                g_cam_cap = need;
            }
        }
        if (g_cam_rgba != NULL && need <= g_cam_cap) {
            // Convert tightly-packed 32BGRA -> straight RGBA8
            for (size_t y = 0; y < h; y++) {
                const uint8_t *srow = src + y * bpr;
                uint8_t *drow = g_cam_rgba + y * w * 4;
                for (size_t x = 0; x < w; x++) {
                    size_t i = x * 4;
                    drow[i + 0] = srow[i + 2]; // R
                    drow[i + 1] = srow[i + 1]; // G
                    drow[i + 2] = srow[i + 0]; // B
                    drow[i + 3] = 255;         // A
                }
            }
            g_cam_w = (uint32_t)w;
            g_cam_h = (uint32_t)h;
            g_cam_seq += 1;
        }
        os_unfair_lock_unlock(&g_cam_lock);
    }

    CVPixelBufferUnlockBaseAddress(img, kCVPixelBufferLock_ReadOnly);
}

@end

static AVCaptureSession *g_cam_session = NULL;
static FretCoachCamDelegate *g_cam_delegate = NULL;
static dispatch_queue_t g_cam_queue = NULL;

int32_t mac_av_cam_start(void) {
    if (g_cam_session != NULL) {
        return 0;
    }

    @autoreleasepool {
        // Prefer built-in wide-angle camera so nearby iPhone Continuity Camera doesn't hijack.
        AVCaptureDevice *device = [AVCaptureDevice defaultDeviceWithDeviceType:AVCaptureDeviceTypeBuiltInWideAngleCamera
                                                                     mediaType:AVMediaTypeVideo
                                                                      position:AVCaptureDevicePositionUnspecified];
        if (device == NULL) {
            device = [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeVideo];
        }
        if (device == NULL) {
            return -1;
        }

        NSError *err = nil;
        AVCaptureDeviceInput *input = [AVCaptureDeviceInput deviceInputWithDevice:device error:&err];
        if (input == NULL || err != nil) {
            return -2;
        }

        AVCaptureSession *session = [[AVCaptureSession alloc] init];
        [session beginConfiguration];
        if ([session canSetSessionPreset:AVCaptureSessionPreset640x480]) {
            session.sessionPreset = AVCaptureSessionPreset640x480;
        }
        if (![session canAddInput:input]) {
            [session commitConfiguration];
            return -3;
        }
        [session addInput:input];

        AVCaptureVideoDataOutput *output = [[AVCaptureVideoDataOutput alloc] init];
        output.alwaysDiscardsLateVideoFrames = YES;
        output.videoSettings = @{
            (id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA)
        };

        g_cam_delegate = [[FretCoachCamDelegate alloc] init];
        g_cam_queue = dispatch_queue_create("com.fretcoach.cam", DISPATCH_QUEUE_SERIAL);
        [output setSampleBufferDelegate:g_cam_delegate queue:g_cam_queue];

        if (![session canAddOutput:output]) {
            [session commitConfiguration];
            return -4;
        }
        [session addOutput:output];
        [session commitConfiguration];

        g_cam_session = session;
        [g_cam_session startRunning];
        return 0;
    }
}

void mac_av_cam_stop(void) {
    @autoreleasepool {
        if (g_cam_session != NULL) {
            [g_cam_session stopRunning];
            g_cam_session = NULL;
        }
        g_cam_delegate = NULL;
        g_cam_queue = NULL;
    }
}

uint32_t mac_av_cam_width(void) {
    os_unfair_lock_lock(&g_cam_lock);
    uint32_t w = g_cam_w;
    os_unfair_lock_unlock(&g_cam_lock);
    return w;
}

uint32_t mac_av_cam_height(void) {
    os_unfair_lock_lock(&g_cam_lock);
    uint32_t h = g_cam_h;
    os_unfair_lock_unlock(&g_cam_lock);
    return h;
}

uint64_t mac_av_cam_seq(void) {
    os_unfair_lock_lock(&g_cam_lock);
    uint64_t s = g_cam_seq;
    os_unfair_lock_unlock(&g_cam_lock);
    return s;
}

uint64_t mac_av_cam_copy_rgba(uint8_t *dst, size_t dst_len) {
    if (dst == NULL || dst_len == 0) return 0;
    os_unfair_lock_lock(&g_cam_lock);
    uint64_t seq = g_cam_seq;
    size_t need = (size_t)g_cam_w * (size_t)g_cam_h * 4;
    if (seq > 0 && g_cam_rgba != NULL && need > 0 && dst_len >= need) {
        memcpy(dst, g_cam_rgba, need);
    } else {
        seq = 0;
    }
    os_unfair_lock_unlock(&g_cam_lock);
    return seq;
}

// ============================================================================
// 6. CoreAudio Input Device Enumeration & Selection
// ============================================================================

static bool device_has_input_channels(AudioDeviceID dev) {
    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyStreamConfiguration,
        kAudioDevicePropertyScopeInput,
        kAudioObjectPropertyElementMain
    };
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(dev, &addr, 0, NULL, &size) != noErr || size == 0) {
        return false;
    }
    AudioBufferList *list = (AudioBufferList *)malloc((size_t)size);
    if (list == NULL) return false;
    bool has = false;
    if (AudioObjectGetPropertyData(dev, &addr, 0, NULL, &size, list) == noErr) {
        for (UInt32 i = 0; i < list->mNumberBuffers; i++) {
            if (list->mBuffers[i].mNumberChannels > 0) {
                has = true;
                break;
            }
        }
    }
    free(list);
    return has;
}

// Returns a malloc'd array of input-capable CoreAudio device IDs (caller frees).
static AudioDeviceID *copy_input_devices(UInt32 *out_count) {
    *out_count = 0;
    AudioObjectPropertyAddress addr = {
        kAudioHardwarePropertyDevices,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &addr, 0, NULL, &size) != noErr || size == 0) {
        return NULL;
    }
    UInt32 total = size / (UInt32)sizeof(AudioDeviceID);
    if (total == 0) return NULL;
    AudioDeviceID *all = (AudioDeviceID *)malloc((size_t)size);
    if (all == NULL) return NULL;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &size, all) != noErr) {
        free(all);
        return NULL;
    }
    UInt32 actual = size / (UInt32)sizeof(AudioDeviceID);
    if (actual > total) actual = total;

    UInt32 count = 0;
    for (UInt32 i = 0; i < actual; i++) {
        if (device_has_input_channels(all[i])) {
            all[count++] = all[i];
        }
    }
    *out_count = count;
    if (count == 0) {
        free(all);
        return NULL;
    }
    return all;
}

static uint64_t copy_device_name_utf8(AudioDeviceID dev, uint8_t *dst, size_t dst_len) {
    if (dst == NULL || dst_len == 0) return 0;
    dst[0] = 0;
    AudioObjectPropertyAddress addr = {
        kAudioObjectPropertyName,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    CFStringRef cf_name = NULL;
    UInt32 size = (UInt32)sizeof(cf_name);
    if (AudioObjectGetPropertyData(dev, &addr, 0, NULL, &size, &cf_name) != noErr || cf_name == NULL) {
        return 0;
    }
    NSString *name = CFBridgingRelease(cf_name);
    const char *utf8 = name.UTF8String;
    if (utf8 == NULL) return 0;
    size_t len = strlen(utf8);
    size_t cap = dst_len - 1;
    if (len > cap) len = cap;
    memcpy(dst, utf8, len);
    dst[len] = 0;
    return (uint64_t)len;
}

uint32_t mac_av_audio_in_device_count(void) {
    UInt32 count = 0;
    AudioDeviceID *devs = copy_input_devices(&count);
    free(devs);
    return (uint32_t)count;
}

uint64_t mac_av_audio_in_device_name(uint32_t index, uint8_t *dst, size_t dst_len) {
    if (dst == NULL || dst_len == 0) return 0;
    dst[0] = 0;
    UInt32 count = 0;
    AudioDeviceID *devs = copy_input_devices(&count);
    if (devs == NULL) return 0;
    uint64_t written = 0;
    if (index < count) {
        written = copy_device_name_utf8(devs[index], dst, dst_len);
    }
    free(devs);
    return written;
}

int32_t mac_av_audio_in_select_device(uint32_t index) {
    UInt32 count = 0;
    AudioDeviceID *devs = copy_input_devices(&count);
    if (devs == NULL) return -1;
    if (index >= count) {
        free(devs);
        return -1;
    }
    AudioDeviceID dev = devs[index];
    free(devs);

    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyDeviceUID,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    CFStringRef cf_uid = NULL;
    UInt32 size = (UInt32)sizeof(cf_uid);
    if (AudioObjectGetPropertyData(dev, &addr, 0, NULL, &size, &cf_uid) != noErr || cf_uid == NULL) {
        return -2;
    }
    NSString *uid = CFBridgingRelease(cf_uid);
    const char *utf8 = uid.UTF8String;
    if (utf8 == NULL) return -2;

    os_unfair_lock_lock(&g_dev_lock);
    size_t len = strlen(utf8);
    if (len >= sizeof(g_preferred_in_uid)) {
        len = sizeof(g_preferred_in_uid) - 1;
    }
    memcpy(g_preferred_in_uid, utf8, len);
    g_preferred_in_uid[len] = '\0';
    g_has_preferred_in = true;
    AudioQueueRef q = g_in_queue;
    if (q != NULL) {
        CFStringRef new_uid = CFStringCreateWithCString(kCFAllocatorDefault, g_preferred_in_uid, kCFStringEncodingUTF8);
        if (new_uid != NULL) {
            AudioQueueSetProperty(q, kAudioQueueProperty_CurrentDevice, &new_uid, sizeof(new_uid));
            CFRelease(new_uid);
        }
    }
    os_unfair_lock_unlock(&g_dev_lock);
    return 0;
}

// ============================================================================
// 7. Optional ONNX Runtime C API Probe (runtime dlopen, no compile-time headers)
// ============================================================================

// ABI prefix of OrtApiBase from onnxruntime_c_api.h (function pointers only).
typedef struct {
    const void *(*GetApi)(uint32_t version);
    const char *(*GetVersionString)(void);
} MacAvOrtApiBase;

typedef const MacAvOrtApiBase *(*MacAvOrtGetApiBaseFn)(void);

static os_unfair_lock g_ort_lock = OS_UNFAIR_LOCK_INIT;
static bool g_ort_checked = false;
static bool g_ort_ok = false;
static void *g_ort_handle = NULL;
static char g_ort_version[64] = { 0 };

static void ort_probe_locked(void) {
    if (g_ort_checked) return;
    g_ort_checked = true;
    g_ort_ok = false;
    g_ort_version[0] = '\0';

    static const char *const candidates[] = {
        "/opt/homebrew/lib/libonnxruntime.dylib",
        "/usr/local/lib/libonnxruntime.dylib",
        "libonnxruntime.dylib",
    };
    void *handle = NULL;
    for (size_t i = 0; i < sizeof(candidates) / sizeof(candidates[0]); i++) {
        handle = dlopen(candidates[i], RTLD_LAZY | RTLD_LOCAL);
        if (handle != NULL) break;
    }
    if (handle == NULL) return;

    dlerror();
    MacAvOrtGetApiBaseFn get_base = (MacAvOrtGetApiBaseFn)dlsym(handle, "OrtGetApiBase");
    const char *sym_err = dlerror();
    if (sym_err != NULL || get_base == NULL) {
        dlclose(handle);
        return;
    }
    const MacAvOrtApiBase *base = get_base();
    if (base == NULL) {
        dlclose(handle);
        return;
    }

    g_ort_handle = handle;
    g_ort_ok = true;
    if (base->GetVersionString != NULL) {
        const char *ver = base->GetVersionString();
        if (ver != NULL) {
            size_t len = strlen(ver);
            if (len >= sizeof(g_ort_version)) {
                len = sizeof(g_ort_version) - 1;
            }
            memcpy(g_ort_version, ver, len);
            g_ort_version[len] = '\0';
        }
    }
}

int32_t mac_av_ort_available(void) {
    os_unfair_lock_lock(&g_ort_lock);
    ort_probe_locked();
    int32_t ok = g_ort_ok ? 1 : 0;
    os_unfair_lock_unlock(&g_ort_lock);
    return ok;
}

uint64_t mac_av_ort_version(uint8_t *dst, size_t dst_len) {
    if (dst == NULL || dst_len == 0) return 0;
    dst[0] = 0;
    os_unfair_lock_lock(&g_ort_lock);
    ort_probe_locked();
    uint64_t written = 0;
    if (g_ort_ok) {
        size_t len = strlen(g_ort_version);
        if (len >= dst_len) {
            len = dst_len - 1;
        }
        memcpy(dst, g_ort_version, len);
        dst[len] = 0;
        written = (uint64_t)len;
    }
    os_unfair_lock_unlock(&g_ort_lock);
    return written;
}

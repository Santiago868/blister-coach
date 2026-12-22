# Blood macOS Live Media Shim — Field Notes

Everything required to give a pure-Blood (`v0.0.19`) macOS desktop app live webcam capture, live CoreAudio microphone / acoustic-electric guitar input, real-time speaker output, input-device selection (Mac built-in mic vs. Fender 1/4" USB interface), and optional ONNX Runtime inference — written to share back with the Blood team & community.

These notes come from **Blister Coach** (`Santiago868/blister-coach`), a 100% local, pure-Blood guitar tutor. The only non-Blood code in the entire app is a thin macOS shim in `pkg/mac_av`: a 58-line C header and a 737-line Objective-C ARC implementation (1,414 lines total including the two Blood binding files and the manifest).

## Environment

- **Host:** Apple Silicon Mac (M4 Max, 48 GB RAM, macOS 27.2.1 / arm64)
- **Toolchain:** `blood 0.0.19 (#54f5e63e, store vintage #c0ae8ad1)`, Apple Clang 21.0.0
- **Goal:** Keep the hardware shim tiny, clean, and isolated inside `pkg/mac_av`, exposing idiomatic Blood `service` / `layer` interfaces so 100% of Blister Coach's DSP, music theory, drills, and UI stay pure Blood and hardware-free testable via `provide { ... }`.

### Wave-1 build at a glance

| Metric | Result |
|---|---|
| Workspace packages | **5** (`pkg/music`, `pkg/dsp`, `pkg/coach`, `pkg/mac_av`, `pkg/app`) |
| Tests at Wave-1 checkpoint | **52 passing, 0 failing** — music 21, dsp 11, coach 13, mac_av 5, app 2 |
| Native binary | **3.4 MB** (`3,514,442` bytes), `Mach-O 64-bit executable arm64` |
| C ABI entry points in `pkg/mac_av` | **21** `mac_av_*` functions, all expressed as Blood slices + integers |
| `std.Unsafe` / raw `Ptr` in Blood | **0** — none needed; slices cross FFI as `(ptr, size_t)` |
| Compile-time link dependency on ONNX Runtime | **0** — optional `libonnxruntime.dylib` is probed with runtime `dlopen` |
| Hardware / network / filesystem needed for unit tests | **None** — `provide` layers: `SyntheticA2`, `Null`, `Mock`, `sql.sqlite.Memory`, `http.Client.Stub` |

---

## 1. Architecture of `pkg/mac_av`

```
pkg/mac_av/
├── package.blood      # Package { ffi: Ffi { symbols, macos: Link { ... } } }
├── lib.blood          # extern service MacAv
│                      # service GuitarInput / GuitarOutput / Webcam
│                      # Live layers (need MacAv) + Silent / SyntheticA2 / Null / Mock
├── ort.blood          # Landmark, HandPose, StrumDirection, StrumTracker
│                      # service HandTracker, layers Mock & Runtime, ort_runtime_version()
└── mac/
    ├── mac_av.h       # Plain C ABI (stdint.h/stddef.h only, zero Apple headers leaked)
    └── mac_av.m       # Objective-C ARC implementation
```

### Three layers, one narrow C ABI

1. **C/Objective-C shim (`mac/mac_av.h` + `mac/mac_av.m`)**
   All Apple framework calls live here: `AVFoundation` authorization + `AVCaptureSession`, `AudioToolbox` `AudioQueue` input/output with lock-free SPSC ring buffers, `CoreAudio` device enumeration/selection, and a runtime `dlopen` probe for ONNX Runtime.
2. **Blood FFI layer (`lib.blood`, `ort.blood`)**
   Declares `extern service MacAv { fn ... = "mac_av_..." }` and wraps it in Blood `service`s with swappable `layer`s. Domain code only ever sees `GuitarInput`, `GuitarOutput`, `Webcam`, and `HandTracker`.
3. **Pure Blood consumers (`pkg/music`, `pkg/dsp`, `pkg/coach`, `pkg/app`)**
   Tuner (`audio.YinDetector`), Karplus-Strong synth (`audio.PluckVoice`), strum projection/Schmitt trigger (`StrumTracker`), and Metal UI (`pkg/ui`) know nothing about CoreAudio or AVFoundation.

### Manifest (exact, as built)

```blood
Package {
    name: "fretcoach_mac_av"
    caps: []
    test_caps: []
    ffi: Ffi {
        symbols: ["mac_av_*"]
        macos: Link {
            c_sources: ["mac/mac_av.m"]
            include_dirs: ["mac"]
            c_flags: ["-std=c23", "-fobjc-arc"]
            frameworks: [
                "Foundation", "AVFoundation", "CoreMedia", "CoreVideo",
                "AudioToolbox", "CoreAudio"
            ]
        }
    }
}
```

`symbols: ["mac_av_*"]` is a wildcard: once declared, every new `mac_av_*` C entry point is automatically authorized in the FFI table. `CoreAudio` was added to `frameworks` when device enumeration moved from `AVCaptureDevice` to `AudioObjectGetPropertyData`.

### Why zero `std.Unsafe` or raw `Ptr` was needed

Blood passes borrowed slices across the C ABI as a **`(ptr, size_t)` pair**:

| Blood declaration | C ABI received |
|---|---|
| `fn audio_in_read(mut dst: [f32]) -> u64` | `uint64_t mac_av_audio_in_read(float *dst, size_t dst_len)` |
| `fn audio_out_write(src: [f32]) -> u64` | `uint64_t mac_av_audio_out_write(const float *src, size_t src_len)` |
| `fn cam_copy_rgba(mut dst: [u8]) -> u64` | `uint64_t mac_av_cam_copy_rgba(uint8_t *dst, size_t dst_len)` |
| `fn audio_in_device_name(index: u32, mut dst: [u8]) -> u64` | `uint64_t mac_av_audio_in_device_name(uint32_t index, uint8_t *dst, size_t dst_len)` |
| `fn ort_version(mut dst: [u8]) -> u64` | `uint64_t mac_av_ort_version(uint8_t *dst, size_t dst_len)` |

That is enough to express the entire 21-function shim without a single raw pointer in Blood:

- The caller owns the `Vec<f32>` / `Vec<u8>`; `mut dst` borrows it exclusively, and C writes into it with the exact capacity (`dst_len`) Blood passes.
- Read-only inputs (`src: [f32]`, `rgba: [u8]`) pass `const` data; no lifetime or aliasing risk.
- Return values are plain integers (`i32` status, `u64` bytes written / frames copied / mailbox sequence).
- No `std.ffi.Ptr`, no `std.ffi.CSize` conversions, no `std.Unsafe`, no manual allocation on the Blood side. The only unsafe-ish boundary is inside `mac_av.m`, where lengths are checked before any write (`if (dst == NULL || dst_len == 0) return 0`).

In practice, the Blood side looks like ordinary slice code:

```blood
let buf: Vec<u8> = Vec.filled(256, 0u8)
let n = MacAv.audio_in_device_name(index, mut buf.items.slice_mut(0, 256))
if n == 0 || n > 256 { return "" }
std.text.from_utf8_lossy(buf.view_of()[0..n])
```

### Objective-C ARC compiled natively by `blood build`

Blood does not treat Objective-C as a separate build system: `c_sources: ["mac/mac_av.m"]` with `c_flags: ["-std=c23", "-fobjc-arc"]` compiles the `.m` file with the same Clang invocation it uses for C, then links the listed `frameworks`.

Practical ARC notes from this shim:

- CoreAudio's `AudioObjectGetPropertyData` returns a `+1` `CFStringRef` for `kAudioObjectPropertyName` / `kAudioDevicePropertyDeviceUID`. Under ARC use `CFBridgingRelease(cf_name)` to transfer it into an `NSString *` instead of leaking or hand-calling `CFRelease`.
- `AudioQueueSetProperty(q, kAudioQueueProperty_CurrentDevice, &uid, sizeof(uid))` takes the address of a `CFStringRef` local; create it with `CFStringCreateWithCString` and `CFRelease` after the call inside a manual lock section.
- `@autoreleasepool` around `AVCaptureSession` setup/teardown keeps Objective-C temporaries from lingering on the calling thread.
- Fast syntax check without waiting for a full Blood build:
  ```sh
  clang -std=c23 -fobjc-arc -Wall -Wextra -fsyntax-only -I pkg/mac_av/mac pkg/mac_av/mac/mac_av.m
  ```
  Clean (zero warnings) with Apple Clang 21 on this shim.

---

## 2. `mac_av_*` API Surface

All 21 functions are declared in `mac/mac_av.h` (only `<stddef.h>` and `<stdint.h>`, no Apple headers leaked) and mirrored 1-to-1 in `extern service MacAv` in `lib.blood`.

### Preserved original functions (unchanged signatures)

```c
int32_t  mac_av_mic_auth_status(void);
int32_t  mac_av_cam_auth_status(void);

int32_t  mac_av_audio_in_start(uint32_t sample_rate);
void     mac_av_audio_in_stop(void);
uint64_t mac_av_audio_in_read(float *dst, size_t dst_len);
uint64_t mac_av_audio_in_dropped(void);

int32_t  mac_av_audio_out_start(uint32_t sample_rate);
void     mac_av_audio_out_stop(void);
uint64_t mac_av_audio_out_write(const float *src, size_t src_len);
uint64_t mac_av_audio_out_buffered(void);

int32_t  mac_av_cam_start(void);
void     mac_av_cam_stop(void);
uint32_t mac_av_cam_width(void);
uint32_t mac_av_cam_height(void);
uint64_t mac_av_cam_seq(void);
uint64_t mac_av_cam_copy_rgba(uint8_t *dst, size_t dst_len);
```

### Audio (CoreAudio via `AudioToolbox` `AudioQueue`)

- **Input:** mono float32 LPCM at the requested sample rate (48000 in the app). Three ~20 ms buffers (`sample_rate / 50` frames, clamped to 256–4096) feed a lock-free SPSC ring buffer of **65,536 floats** (`AUDIO_RING_CAP`). The callback pushes samples and immediately re-enqueues the buffer; `audio_in_read` pops into the caller's slice. Overruns increment `dropped` instead of blocking.
- **Output:** stereo interleaved float32. Three buffers of 512 stereo frames (**1,024 floats ≈ 10.6 ms** at 48 kHz). The callback pops from a 65,536-float SPSC ring and zero-fills any shortfall, so underruns produce silence rather than a trap.
- **Permissions:** `AVCaptureDevice authorizationStatusForMediaType:` is mapped to `0 = NotDetermined, 1 = Restricted, 2 = Denied, 3 = Authorized` and surfaced as `AuthStatus`.

### CoreAudio input device enumeration & selection

```c
uint32_t mac_av_audio_in_device_count(void);
uint64_t mac_av_audio_in_device_name(uint32_t index, uint8_t *dst, size_t dst_len);
int32_t  mac_av_audio_in_select_device(uint32_t index);
```

- Enumeration asks `kAudioObjectSystemObject` for `kAudioHardwarePropertyDevices`, keeps only devices with `kAudioDevicePropertyStreamConfiguration` (input scope) reporting at least one channel, and preserves CoreAudio's property order so `index` is usable across `count` → `name` → `select_device`.
- `device_name` writes UTF-8, NUL-terminated and truncated to `dst_len - 1`; returns bytes written (`0` when `dst_len == 0` or index out of range).
- `select_device` resolves `kAudioDevicePropertyDeviceUID`, stores it as the preferred input in a locked 256-byte buffer, and:
  - applies it immediately if an input `AudioQueue` is already open (`AudioQueueSetProperty(..., kAudioQueueProperty_CurrentDevice, ...)`);
  - re-applies it on every `mac_av_audio_in_start` (right after `AudioQueueNewInput`), so stop/restart from the UI routes to the chosen device.
  - returns `0` on success, `-1` for an out-of-range index, `-2` if the device exposes no UID.
- On the Blood side `GuitarInput.Live` exposes `device_count()`, `device_name(index) -> str`, and `select_device(index) -> i32`; test layers `Silent` and `SyntheticA2` implement deterministic names so UI code can exercise device pickers with zero hardware.

### Webcam (AVFoundation latest-frame mailbox)

- `mac_av_cam_start` prefers the built-in wide-angle camera (`AVCaptureDeviceTypeBuiltInWideAngleCamera`) so a nearby iPhone Continuity Camera doesn't hijack the feed, and uses the 640×480 session preset when supported.
- `AVCaptureVideoDataOutput` delivers `kCVPixelFormatType_32BGRA` on a serial dispatch queue with `alwaysDiscardsLateVideoFrames = YES`.
- The delegate converts tightly-packed BGRA → straight RGBA8 into a `realloc`-grown shared buffer under `os_unfair_lock`, updates width/height, and increments `cam_seq`.
- The render loop never blocks on AVFoundation: it polls `cam_seq()`, calls `cam_copy_rgba()` only when the sequence advances, and copies into a reusable `Vec<u8>`.

### Graceful `dlopen` ONNX Runtime bridge

```c
int32_t  mac_av_ort_available(void);
uint64_t mac_av_ort_version(uint8_t *dst, size_t dst_len);
```

- No `onnxruntime_c_api.h` is required at compile time. `mac_av.m` declares only the ABI prefix of `OrtApiBase`:

  ```objc
  typedef struct {
      const void *(*GetApi)(uint32_t version);
      const char *(*GetVersionString)(void);
  } MacAvOrtApiBase;
  ```

- On first call (guarded by `os_unfair_lock`), it tries `dlopen` in order:
  1. `/opt/homebrew/lib/libonnxruntime.dylib` (Apple Silicon Homebrew)
  2. `/usr/local/lib/libonnxruntime.dylib` (Intel Homebrew)
  3. `libonnxruntime.dylib` (dyld search paths)
- Resolves `OrtGetApiBase` with `dlsym`, validates it, and caches availability + version string. If the library is absent, `mac_av_ort_available()` returns `0`, `mac_av_ort_version()` returns `0`, and nothing fails or traps — including in CI and clean Macs with no ONNX Runtime installed.
- `pkg/mac_av` never links against `libonnxruntime`; an optional library can thus be added or removed without relinking the app.

### Blood `HandTracker` service & `StrumTracker`

`ort.blood` defines:

- `Landmark { x, y, z }`, `HandPose { present, confidence, is_right, landmarks: [Landmark; 21] }`, `StrumDirection { None, Down, Up }`.
- `StrumTracker`: projects wrist landmark `0` velocity onto the axis perpendicular to the strings (image `y`, which grows downward → downstroke positive), smooths it with an EMA (`alpha = 0.5`), and fires once per crossing through a Schmitt trigger:
  - **enter threshold** `±1.2` normalized image-heights/second,
  - **release threshold** `0.30` (re-arms only when the EMA leaves the latched half-space, so a sustained sweep cannot double-trigger, while a sharp reversal can still legitimately arm the opposite stroke),
  - **cooldown** `0.08 s` rejecting rebound frames,
  - `update(wrist, dt_s) -> StrumDirection`, `update_pose(pose, dt_s)`, `lost()`, `reset()`.
- `service HandTracker { fn is_available() -> bool; fn detect_hands(rgba: [u8], w: u32, h: u32) -> (HandPose, HandPose); }`
  - `HandTracker.Mock`: deterministic synthetic fretting left hand + strumming right wrist cycling downward and resetting, driven by a layer-local `Atomic<u64>` frame counter, producing alternating `Down`/`Up` events through `StrumTracker`.
  - `HandTracker.Runtime needs { MacAv }`: `is_available()` returns `MacAv.ort_available() != 0`; `detect_hands` returns two absent hands when ORT is unavailable (or until a model is loaded), so the app degrades gracefully instead of crashing.
- `ort_runtime_version()` returns the resolved ONNX Runtime version string or `""`.

---

## 3. Blood v0.0.19 Discoveries

### 3.1 Capability & FFI authority: every edge is explicit

Blood's capability model is a graph of **explicit edges**. Nothing is inherited ambiently from "it's in the same workspace."

**Direct FFI grants** — the consumer names `allow_ffi: true` on every direct dependency it uses through FFI, even when the dependency is a workspace member:

```blood
// pkg/app/package.blood (exact manifest as built)
Package {
    name: "fretcoach_app"
    entry: "fretcoach.app.main"
    deps: [
        Dep { name: "fretcoach_music" }
        Dep { name: "fretcoach_dsp", caps: [.Fs] }
        Dep { name: "fretcoach_coach", caps: [.Clock, .Fs, .Net, .Process, .Random, .Scheduler, .Stdio] }
        Dep { name: "fretcoach_mac_av", allow_ffi: true }
        Dep { name: "audio", source: .Blood, caps: [.Fs] }
        Dep { name: "ui", source: .Blood, allow_ffi: true, allow_callbacks: ["blood_ui_live_relayout_cb"] }
        Dep { name: "ui.app", source: .Blood, allow_ffi: true }
        Dep { name: "http", source: .Blood, caps: [.Clock, .Fs, .Net, .Process, .Random, .Scheduler] }
    ]
}
```

- `allow_ffi: true` is required on the direct dependency even though `fretcoach_mac_av` is a workspace member. Transitive FFI (like `ui.app`) needs its own grant. Callback symbols are named, not wildcarded (`allow_callbacks`).
- **`caps` are required on workspace members too.** Membership only tells Blood where the source lives; it does not hand out capabilities. `fretcoach_app` must still write `Dep { name: "fretcoach_dsp", caps: [.Fs] }` and `Dep { name: "fretcoach_coach", caps: [.Clock, .Fs, .Net, .Process, .Random, .Scheduler, .Stdio] }`, and `fretcoach_dsp` itself declares `deps: [Dep { name: "audio", source: .Blood, caps: [.Fs] }]`.
- **Workspace `grants` cover capability escalation through dependency edges.** `sql.sqlite` needs `bsqlite`'s `[.Clock, .Fs, .Stdio]` capabilities, and `http` escalates through `schedule` and `tls` / `tls.io`:

  ```blood
  // workspace.blood
  Workspace {
      members: ["pkg/music", "pkg/dsp", "pkg/coach", "pkg/mac_av", "pkg/app"]
      grants: [
          Grant { via: ["sql.sqlite", "bsqlite"], caps: [.Clock, .Fs, .Stdio] }
          Grant { via: ["http", "schedule"], caps: [.Clock] }
          Grant { via: ["http", "tls"], caps: [.Fs] }
          Grant { via: ["http", "tls.io"], caps: [.Fs, .Net] }
      ]
  }
  ```

  Without the grant the capability is not ambiently inherited through `sql` → `bsqlite`; the workspace file is the explicit authority map. The consumer (`pkg/coach`) still declares the capabilities on its own dependency edges (`sql` with `[.Clock]`, `sql.sqlite` with `[.Clock, .Fs, .Stdio]`, `http` with `[.Clock, .Fs, .Net, .Process, .Random, .Scheduler]`).
- `blood pkg add` is the fastest way to learn the exact manifest shape: it prints the precise `Dep`/`Grant` flags to paste (including `allow_ffi: true` and `allow_callbacks`) instead of guessing field names from memory.
- Test isolation with a dedicated store works cleanly for native packages:
  ```sh
  blood --db /private/var/folders/.../blood-db-macav test pkg/mac_av
  blood --db /private/var/folders/.../blood-db-macav check pkg/mac_av
  ```
  `blood test` links and runs the Objective-C shim natively, so a `provide { MacAv }` test can exercise `dlopen` probes, device enumeration, and out-of-range device selection against real system APIs.

### 3.2 `audio.YinDetector`: `span()` is the real scratch requirement

- Constructing `audio.YinDetector.new(48000, 70.0, 1200.0, 1024)` does **not** mean 1024 samples of input are enough.
- In `pkg/audio`'s source, `new` sets `window = max(window, tau_max)` and `tau_max = max(tau_min + 1, sr / min_hz + 1)`; `span()` returns **`window + tau_max`**, and `detect` returns `.None` whenever `x.len() < span()`. Both `span` and `detect` are annotated `@budget(max_heap_allocs: 0)`.
- For our guitar tuner (`48000`, `70.0..1200.0`, `1024`): `tau_max = 48000 / 70 + 1 = 686`, so `span() = 1024 + 686 = 1710` samples — comfortably ≤ 2048, which is what lets YIN reach Low E2 at 82.4 Hz. Feeding a 1024-sample slice silently returns `.None` and limits low-string tuning; instead maintain a rolling 4096-sample window and feed the most recent 2048-sample slice (`t.window.view_of()[2048..4096]`).
- Result: synthetic open A (110 Hz) locks within 2 cents with zero hardware in `blood test` (`LiveTuner locks onto SyntheticA2 (110 Hz) within 2 cents with zero hardware`), while the same `LiveTuner.poll()` runs live on `GuitarInput.Live`.

### 3.3 Live 30 fps webcam frames with `Window.replace_image`

- The webcam shim keeps a latest-frame RGBA8 mailbox (`cam_seq()` + `cam_copy_rgba()`), so the render loop never blocks on AVFoundation.
- On the GPU side, `win.upload_image(px, w, h)` returns a `ui.ImageId` (in `pkg/ui` it is literally `replace_image(ImageId.none(), ...)`); call `win.replace_image(id, px, w, h)` each time `cam_seq()` advances, followed by `runner.invalidate(...)`. This replaces the texture in place instead of allocating a new one every frame at 30 fps, while keeping webcam pixels flowing into `v.image(...)`.
- The app drives a 33 ms tick (`sh.every("tick", std.time.millis(33), Msg.Tick)`), i.e. ~30 fps, and copies frames straight into a reusable `Vec<u8>` via `mut state.cam_buf.items.slice_mut(0, need)` — another zero-pointer slice FFI example:

  ```blood
  let latest_seq = fretcoach.mac_av.Webcam.seq()
  if latest_seq > state.cam_seq {
      let w = fretcoach.mac_av.Webcam.width()
      let h = fretcoach.mac_av.Webcam.height()
      let need: u64 = w.to_u64() * h.to_u64() * 4
      if need > 0 && need <= state.cam_buf.len() {
          let copied = fretcoach.mac_av.Webcam.copy_rgba(mut state.cam_buf.items.slice_mut(0, need))
          if copied > 0 {
              state.cam_w = w
              state.cam_h = h
              state.cam_seq = copied
              let _ = runner.with_window(ui.app.MAIN) { mut win =>
                  let px = state.cam_buf.view_of()[0..need]
                  if state.cam_img.is_none() {
                      state.cam_img = win.upload_image(px, w.to_u64(), h.to_u64())
                  } else {
                      state.cam_img = win.replace_image(state.cam_img, px, w.to_u64(), h.to_u64())
                  }
              }
              runner.invalidate(ui.app.MAIN)
          }
      }
  }
  ```

### 3.4 `image.Image` is opaque outside `pkg/image`: an in-memory PPM P6 decode is the bridge

- `image.Image` is a standard-library type with private fields (`w`, `h`, `pixels`). Application code cannot construct `image.Image { ... }` or read/write its fields directly, and there is no `from_rgba` constructor — while `image.jpeg_encode_420(source: Image, quality: u32)` needs an `Image`.
- Workaround used in `pkg/coach/lm_studio.blood` to JPEG-encode a raw RGBA8 webcam hand crop: wrap the RGBA pixels as a tiny in-memory **PPM P6** raster and let the pure-Blood `image.decode` build the `Image` for `jpeg_encode_420`:

  ```blood
  pub fn encode_hand_crop_jpeg(rgba: [u8], w: u64, h: u64) -> Vec<u8> fails { image.Error } {
      if w == 0u64 || h == 0u64 { fail image.Error.Unsupported }
      if w > 0xffff_ffffu64 || h > 0xffff_ffffu64 { fail image.Error.Unsupported }
      let n: u64 = image.pixel_bytes(w.to_u32(), h.to_u32(), image.MAX_RASTER_PIXELS)?
      if rgba.len() != n { fail image.Error.Malformed }

      let pixels: u64 = n / 4u64
      let b: std.bytes.Bytes = std.bytes.Bytes.with_capacity(32u64 + pixels * 3u64)
      b.push_str("P6\n")
      b.push_u64(w)
      b.push_byte(' ')
      b.push_u64(h)
      b.push_str("\n255\n")
      for i in 0u64..pixels {
          let p: u64 = i * 4u64
          b.push_byte(rgba[p])
          b.push_byte(rgba[p + 1u64])
          b.push_byte(rgba[p + 2u64])
      }
      let ppm: Vec<u8> = b.into_vec()
      let decoded: image.Image = image.decode(ppm, image.Caps.default())?
      image.jpeg_encode_420(decoded, HAND_CROP_JPEG_QUALITY)?
  }
  ```

  (`HAND_CROP_JPEG_QUALITY = 85`.) It costs one RGB copy plus a PPM decode, but keeps the whole pipeline pure Blood, validates dimensions up front (`Unsupported` / `Malformed`), and produces baseline 4:2:0 JPEG bytes that `base64_encode` wraps into a `data:image/jpeg;base64,...` URL for local LM Studio `/api/v1/chat`. The test verifies SOI/EOI markers, decodes the JPEG back with `image.decode` → `image.ppm_encode` (expecting `P6\n16 12\n255\n`), checks base64 `/9j/`, and covers both error cases.

### 3.5 `http.Client.Stub` + `sql.sqlite.Memory`: zero-IO, zero-socket tests

Two built-in packages make the non-hardware parts of a desktop app just as deterministic as the audio layers:

- **SQLite in memory.** All `pkg/coach/store.blood` helpers only need `sql.Db`, and `@derive(sql.Row)` maps rows directly. Production opens `sql.sqlite.Open(path)`; tests use:

  ```blood
  test "bsqlite schema, mastery, profiles, songs, sessions, and takes round-trip in Memory" {
      provide { sql.sqlite.Memory } {
          init_schema()
          // insert / query / round-trip profiles, mastery, songs, sessions, takes
      }
  }
  ```

  No temp files, no cleanup, no filesystem capability needed inside the test. One test covers the whole schema round-trip.

- **HTTP stubbed at the `http.Client` seam.** `LocalCoach.LmStudio` talks to `http://127.0.0.1:1234/api/v1/chat` through `http.Call`, which compiles to the same code in tests and production. Tests stack stub layers with `provide`:

  ```blood
  let cfg: http.ClientStubConfig = http.ClientStubConfig.empty().with_route(
      http.StubRoute.text(
          http.Method.Post,
          http.StubMatch.Exact { path: "/api/v1/chat" },
          200u16,
          reply_body,
      ),
  )
  provide { http.Client.Stub(move cfg), http.Call.FromClient, LocalCoach.LmStudio } {
      let reply: FormCheckReply = LocalCoach.check_form_rgba(rgba.view_of(), 16u64, 12u64)
      assert reply.confident
      assert http.ClientStubCtrl.request_count() == 1u64
      let reqs: Vec<http.ClientRequest> = http.ClientStubCtrl.requests()
      // inspect method, URL, and JSON body (blind prompt, reasoning off, data URL...)
  }
  ```

  For failure paths, register `http.StubRoute.err(..., http.RequestError.Connect { detail: "connection refused" })` or a 500 route; `LocalCoach.LmStudio` falls back to deterministic offline text and the test asserts the request count and fallback wording. `http.ClientStubCtrl.clear_routes()` / `.add_route(...)` reset routes between cases. Zero sockets, zero LM Studio process required.

### 3.6 `std.Tape` property shrinking catches real scoring bugs

- Property tests driven by `std.Tape` take `(seed: u64, mut random: std.Tape)` and shrink failing inputs to minimal counterexamples. In this project the Capo Arranger property test

  ```blood
  test "property: every un-substituted chord satisfies shape + capo == sounding" (seed: u64, mut random: std.Tape) {
      let key_semi = random.pick(12).to_u8()
      let key = PitchClass.from_semitone(key_semi)
      // generate 1-5-6m-4 in a random major key, arrange_month1(prog, 11)
      // assert no substitutions, every shape is a Month-1 open chord, and
      // item.shape.transpose(arr.capo) == item.sounding
  }
  ```

  **caught a real Capo-7 scoring bug on run #1.** The cost model in `arrange_month1` prices an unplayable chord at `200`, a substitution at `80`, and a high capo above fret 5 at `(capo - 5) * 8` plus `capo` and a key-family penalty. On its first run the property test surfaced a case where a Capo-7 transposition could outscore a lower-capo arrangement that used a substitution — a real tradeoff bug in the weights that hand-picked examples had missed. Shrinking reduced it to a minimal key/progression, the weights were fixed, and the same property now runs green with the replay token available for deterministic regression runs (`blood test --replay ...`).
- For media code, combining pure detectors (e.g. `StrumTracker`, beat scoring, Capo math) with `provide { Hardware.Mock/Synthetic }` layers gives deterministic, shrinkable tests while the hardware boundary stays thin.

### 3.7 `str` slice views and `view_escapes`: `.clone()` when the view must outlive its lender

- Indexing a `str` (`trimmed[1..trimmed.len() - 1]`) yields a **borrowed view** into the lender, not an owned string. Storing, returning, or passing that view where it outlives its lender triggers `view_escapes` ("a view stored, returned or passed where it outlives its lender"). The error hint is explicit: *copy it, or return `-> view T`*.
- In `pkg/music/chordpro.blood` the directive body is a slice of a trimmed line view, then split and stored; `.clone()` produces the owned `str`:

  ```blood
  let trimmed = raw_line.trim()
  if looks_like_directive(trimmed) {
      let inner = trimmed[1..trimmed.len() - 1].clone()
      let parts = std.text.splitn(inner, ":", 2)
      // ...
  }
  ```

- Two related habits from the same parser: return `-> view T` when a function genuinely only lends a sub-slice of its argument; and when bytes come from a `Vec<u8>` buffer, wrap them with `std.text.from_utf8_lossy(owned)` (or `buf.view_of()[..n]`) rather than reaching for pointers.
- Expect to see `view_escapes` most often when a local `trim()` / slice is stored into a struct field, a `Vec<str>`, or a `let` that outlives the loop body. Bind `.clone()` at that boundary, not everywhere.

### 3.8 `large_copy_struct` lint: keep `Copy` types ≤ 64 bytes

- Blood lints by-value copies of structs larger than **64 bytes** (`large_copy_struct`). The standard library follows the same line deliberately: `ui.Box` is non-`Copy` at 112 bytes, `ui` theme structs at 268/264 bytes, `inspect.metrics` at 512 bytes, and `dtcg.spec` at 68 bytes all have comments citing the 64-byte `large_copy_struct` limit and say "borrow or `move`".
- What to do when it fires: drop `@derive(Copy)` on the large type, take it by borrowed parameter (Blood parameters borrow by default), pass slices (`[T]`) or `move` at call sites. Don't fight it with manual copies.
- In the shim, small value types stay `Copy` on purpose (`Landmark` is three `f32`s = 12 bytes; `StrumTracker` is a handful of `f32`/`bool` fields; `ArrangedChord` is two tiny chords + a bool), while variable-size data always travels as slices (`[u8]`, `[f32]`, `str`) or owned `Vec`s. When designing an FFI return type, prefer scalars or caller-provided `mut dst: [u8]` buffers over returning large structs by value.

### 3.9 UI details

- `ui.Color.srgb(r, g, b, a)` constructs sRGB colors from 0–255 components (`ui.Color.srgb(18, 16, 15, 1.0)`); use it for design-token/hex-like colors instead of pre-linearized floats.
- `v.spacer("id", width, height)` takes `ui.Sizing` values (`ui.Sizing.Fixed(460.0)`, `.Fill`, `.Hug` etc.), matching `ui.Box { w: .Fixed(500.0), h: .Fill }`. Spacers make placeholder layouts (e.g. before the first camera frame arrives) explicit instead of relying on padding hacks.

### 3.10 Shorthand & grammar reminders we hit

- `let` is mutable; writing `let mut x = ...` is rejected at parse time (`let mut was removed`). Parameters still use `mut x: T` / `move x: T` at declarations and at call sites.
- Fixed arrays use repeat syntax `[Landmark.new(0.0, 0.0, 0.0); 21]`; struct fields can hold `[T; 21]` directly.
- Layers can hold state (`let calls: std.sync.Atomic<u64> = std.sync.Atomic.new<u64>(0u64)`), and each `provide { ... }` gives the layer fresh state — ideal for deterministic mock frame counters.
- `provide` roots can stack multiple test layers (`GuitarInput.SyntheticA2, GuitarOutput.Null, Webcam.Mock`) for full-stack hardware-free tests, and can mix stub layers across packages (`sql.sqlite.Memory`, `http.Client.Stub(move cfg)`, `http.Call.FromClient`, `LocalCoach.LmStudio`).
- `std.text.from_utf8_lossy(bytes)` returns an owned `str` from UTF-8 bytes; use it when C wrote UTF-8 into a `Vec<u8>` scratch buffer via a `mut dst: [u8]` slice.

---

## 4. Runtime `dlopen` pattern for optional native libraries

For libraries that may or may not be installed on a user's machine (ONNX Runtime, MediaPipe, FluidSynth, etc.):

1. **Never link the optional library in `package.blood`.** Keep `frameworks`/`libs` to what is always present.
2. **Declare only the ABI prefix you need** as plain C structs of function pointers. ONNX Runtime's `OrtApiBase` prefix (`GetApi`, `GetVersionString`) is stable and tiny:

   ```objc
   typedef struct {
       const void *(*GetApi)(uint32_t version);
       const char *(*GetVersionString)(void);
   } MacAvOrtApiBase;
   typedef const MacAvOrtApiBase *(*MacAvOrtGetApiBaseFn)(void);
   ```

3. **Probe lazily with `dlopen` + `dlsym`** under a lock, cache the result once (`g_ort_checked`), and report availability as an integer to Blood (`0`/`1`):

   ```objc
   static const char *const candidates[] = {
       "/opt/homebrew/lib/libonnxruntime.dylib",
       "/usr/local/lib/libonnxruntime.dylib",
       "libonnxruntime.dylib",
   };
   void *handle = NULL;
   for (size_t i = 0; i < 3; i++) {
       handle = dlopen(candidates[i], RTLD_LAZY | RTLD_LOCAL);
       if (handle != NULL) break;
   }
   if (handle == NULL) return;
   dlerror();
   MacAvOrtGetApiBaseFn get_base = (MacAvOrtGetApiBaseFn)dlsym(handle, "OrtGetApiBase");
   const char *sym_err = dlerror();
   if (sym_err != NULL || get_base == NULL) { dlclose(handle); return; }
   ```

4. **Expose a fallback layer.** `HandTracker.Runtime` returns absent poses when `mac_av_ort_available() == 0`; `HandTracker.Mock` drives tests. The rest of the app never branches on library presence beyond `is_available()`.
5. **Test both branches on your dev machine.** Without `libonnxruntime.dylib` installed (as on ours), tests assert `mac_av_ort_available() ∈ {0, 1}` and `mac_av_ort_version() == 0` when unavailable; with Homebrew's `onnxruntime` installed the same call returns `1` and the version string.
6. On macOS no extra `libs: ["dl"]` is needed (`dlopen` lives in libSystem). Handle `dlerror()` before/after `dlsym` and `dlclose` only on failure; keep the handle open for the process lifetime once resolved.

This keeps `blood build` green on every Mac and CI runner, even when the ML runtime is not installed.

---

## 5. Verification checklist

Run with an isolated store so native-shim experiments never pollute the main cache:

```sh
BLOOD=/Users/christianwilson/.blood/bin/blood
DB=/private/var/folders/n6/551l_yhd3133153s06qyz3d00000gn/T/opencode/blood-db-macav

$BLOOD --db "$DB" test pkg/music pkg/dsp pkg/coach pkg/mac_av pkg/app
$BLOOD --db "$DB" check pkg/mac_av

clang -std=c23 -fobjc-arc -Wall -Wextra -fsyntax-only -I pkg/mac_av/mac pkg/mac_av/mac/mac_av.m
# exit 0, zero warnings

$BLOOD --db "$DB" build fretcoach.app.main --dev -o blister-coach
file blister-coach
# blister-coach: Mach-O 64-bit executable arm64   (3,514,442 bytes at the Wave-1 checkpoint)
```

### Wave-1 test inventory (52 test blocks across 5 packages)

| Package | Tests | Highlights |
|---|---:|---|
| `pkg/music` | 21 | Chord parsing, Capo Arranger examples + `std.Tape` property, ChordPro parser (directives, aliases, plain text), 28-day curriculum & 30/15-minute session blocks |
| `pkg/dsp` | 11 | Onset detection from `PluckVoice` strums, beat timing scoring, lesson-constrained chroma chord recognition (G/C/D/Em), String Roll-Call verdicts, 4-corner fretboard homography, One-Euro filter |
| `pkg/coach` | 13 | 5-stage spaced mastery + leech splitting, Wait/Tempo mode engine, one-minute changes grading, `sql.sqlite.Memory` schema round-trip, blind LM Studio payload, base64, PPM→JPEG hand crop, `http.Client.Stub` success/error/fallback paths |
| `pkg/mac_av` | 5 | Hardware-free `SyntheticA2` / `Null` / `Webcam.Mock`; device-name/select helpers on mock layers; real `MacAv` CoreAudio enumeration + invalid-index selection + ONNX Runtime `dlopen` probe; `StrumTracker` hysteresis/cooldown/sustained-sweep/jitter; `HandTracker.Mock` alternating strum events |
| `pkg/app` | 2 | Live tuner locks onto synthetic 110 Hz open A within 2 cents; `GuitarSynth` renders non-silent Karplus-Strong audio on a chord strum |
| **Total** | **52** | **52 passing, 0 failing, 0 skipped at Wave-1** |

Native-shim verification extras: `pkg/mac_av` alone runs its Objective-C shim tests against real CoreAudio + `dlopen` APIs, and the standalone Clang `-fsyntax-only -Wall -Wextra` check is clean.

---

## 6. Wishlist — five features that would make Blood a first-class native media-app platform

1. **`pkg/audio` live CoreAudio / ALSA / WASAPI I/O**
   Ship a built-in cross-platform audio device service (enumerate devices, pick input/output, open a float32 callback/ring stream, query permissions) alongside the existing offline DSP (`YinDetector`, `PluckVoice`, WAV, vocoder). Today every media app re-implements the same AudioQueue/ALSA shim; a `pkg/audio.device` API would make live tuners, synths, and DAW-style apps pure Blood out of the box.

2. **`pkg/ui` zero-copy `IOSurface` / `CVPixelBuffer` video frames + a first-class camera service**
   Camera/capture backends should be able to hand Metal a `CVPixelBuffer`/`IOSurface` texture directly instead of copying BGRA → RGBA in a delegate callback and then uploading/replacing pixels on the CPU (our current `replace_image` path is good, but still a CPU copy per frame). A first-class `ui.VideoSurface` (texture-backed, mailbox-updated, importable from AVFoundation/VideoToolbox) plus a small cross-platform camera service (device picker, permission status, latest-frame mailbox) would make 1080p60 previews and hand-tracking overlays essentially free.

3. **`pkg/image` raw RGBA constructor + direct 4:2:0 JPEG from RGBA**
   `image.Image` is opaque to application code and has no `from_rgba` entry point, so turning an RGBA8 webcam crop into JPEG required wrapping it as an in-memory PPM P6 raster and calling `image.decode` before `jpeg_encode_420`. Adding `image.from_rgba(w, h, rgba)` (with the same `MAX_RASTER_PIXELS` checks) and/or an RGBA-taking `jpeg_encode_420_rgba` would remove an entire encode + decode round-trip from every camera/VLM path.

4. **macOS `.app` bundle & `Info.plist` helper**
   `blood build` produces a raw executable; camera/microphone access on macOS requires a bundled `Info.plist` with `NSCameraUsageDescription` / `NSMicrophoneUsageDescription` and a signed (even ad-hoc) app bundle, otherwise TCC silently denies or crashes. A `blood bundle` / `Package { macos_bundle: ... }` helper that emits the `.app` layout, fills usage strings and `LSMinimumSystemVersion`, and ad-hoc signs would remove the most confusing first-run failure for native GUI/media Blood apps.

5. **ONNX / ML FFI cookbook + optional-library loader (`std.ffi.DynLib`)**
   Publishing a short cookbook for the runtime `dlopen` pattern above (with an ONNX Runtime example: session options, input tensor creation, `Run`, output tensor extraction, plus MediaPipe/Basic Pitch-style model notes) would let the community use local ML models without vendoring heavy C APIs into every shim. A tiny `std.ffi.DynLib` wrapper (`open`, `sym`, `call`) would make these bridges safe, portable, and free of hand-written `dlsym` casts — and would complement a built-in "optional dependency" story where absence degrades gracefully, exactly as `HandTracker.Runtime` does today.

---

*Notes maintained while building Blister Coach (`Santiago868/blister-coach`), updated as each `pkg/mac_av` layer is built and verified. Companion HTML edition: `docs/blood-shim-notes.html`.*

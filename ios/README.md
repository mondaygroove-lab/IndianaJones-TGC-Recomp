# Great Circle Recomp on iPhone (experimental, untested)

DOOM Eternal Recomp's iOS port, carried over for Motor. What this game needs that Eternal did not:
[../docs/PORTING.md](../docs/PORTING.md). Build steps: [BUILDING.md](BUILDING.md).

## How it fits together
- **Same translation as macOS.** `make gen gen-dll gen-bink` makes the C; `ios/Makefile` compiles it for arm64 iOS into
  static libraries, plus the renderer (`src/render`, `librender.a`). Xcode (`ios/app/project.yml`) links them with the framework
  runtime, `ios/runtime` and `src/game.c` / `src/galaxy.c`.
- **Framework stays pristine.** `ios/Makefile` copies and patches `rt.c` (claims the guest address strip at launch: iOS can't
  re-exec without ASLR), `kernel32.c` (16 KB pages, 8 GB machine reported), `xaudio2.c` (video audio), `steam.c` (saves, below)
  and generates `display_ios.c`. The patches are the DOOM/Wolfenstein ones.
- **Address strip.** The exe at 0x140000000 and the three DLLs at their macOS rebases (0x160000000-0x163000000): one strip of
  0x24000000 bytes claimed by a constructor before UIKit starts. It fails on some launches ("Couldn't reserve memory": reopen).
- **Renderer on iOS.** `#if TARGET_OS_IPHONE` in `src/render`: EDR headroom and refresh rate from UIScreen (`rn_frame.m`), no
  `displaySyncEnabled` (iOS always syncs), shaders missing from the library are saved to `Documents/shaders-late` instead of being
  converted by Python (`rn_pipeline.m`), and command buffers wait while the app is in the background (`rn_mtl.m` +
  `ios/runtime/gpu_ios.c`). The library is found at `<app>/shaders/greatcircle.metallib`.
- **Shaders.** `tools/shaders.py --ios` compiles the metallib with the iPhone SDK. The SPIR-V comes from a capture run on the phone
  (`RT_RN_SHADER_CAPTURE`, set by `boot_ios.m` when the app has no library, or Settings > "Collect shaders again").
- **Saves (Steam release).** The game keeps its saves in Steam Cloud through ISteamRemoteStorage. There is no Steam client on a phone,
  so `ios/runtime/steam_storage_ios.inc` (appended to `steam.c`) keeps those files in `Documents/SteamCloud`, in Steam's own layout.
  The GOG release keeps its saves through `src/galaxy.c` as on macOS.
- **Input.** Touch controls (Indiana Jones and the Great Circle's default PC keys), gyro aiming, game controllers (`gamepad.m`), hardware keyboard and
  mouse. id Tech 7 reads the mouse through Raw Input: touch and gyro motion reach it through `dinput.c` -> `rawinput.c`.

## GPU requirement
Hardware ray tracing is required and cannot be switched off: the engine refuses to create a device without the ray
tracing extensions and says so ("Hardware ray tracing is required"). On iOS that means an A17 Pro or later, and it
means `src/render/rn_rt.m` has to work before the first correct frame -- there is no non-ray-traced path to fall back
on, and no Vulkan reference build either, because KosmicKrisp implements no ray tracing at all.

The game's textures are BC-compressed (BC1-BC7). iOS Metal has BC formats only on Apple9 GPUs and later (iPhone 15 Pro / A17 Pro
and newer; `MTLDevice.supportsBCTextureCompression`). Older iPhones would need the textures transcoded, which this port does not do.

## Memory (the big risk)
An iPhone app gets about 6 GB with the `increased-memory-limit` entitlement (more on phones with more memory). Indiana Jones
and the Great Circle asks for 16 GB of RAM on PC and requires a ray tracing GPU at every preset. For scale, DOOM Eternal
Recomp on an A20 Pro peaked at a 7,995 MB footprint with 197 MB to spare, and that game uses ray tracing for reflections
only, where this one depends on it for its base lighting. Start with the lowest texture quality and resolution in the
game's settings, keep "Show memory usage" on, and watch `[perf] footprint=` and `[vmtags]` in the log. A `JetsamEvent` crash report
with `per-process-limit` means memory.

## Not done / unknown
- Nothing here has been compiled or run yet: expect build fixes on the first pass (framework files added since the Wolfenstein port:
  `ucrt.c`, `msvcp.c`, `cxxeh.c`, `iocp.c`, `schannel.c`, `crypt32.c` without OpenSSL, `rawinput.c`).
- The capture run's end condition on iOS (it waits for presented frames and the ray tracing pipeline).
- Ray tracing (A17 Pro and later have it in hardware) and MetalFX: as on macOS, untested here.
- Online features: off. This game is single-player, so there is no multiplayer to leave out.

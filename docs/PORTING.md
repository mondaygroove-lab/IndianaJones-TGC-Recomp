# Porting notes: Indiana Jones and the Great Circle (Motor, id Tech 7)

> **On the `gog-port` branch** the renderer is yoshisuga's Mac port (see the README), so the order of work below, which
> maps the renderer by hand from DOOM Eternal's, is out of date. The findings about the exe still stand.

What the exe says before any code is written. Everything below was measured from the GOG exe itself; what is
assumed or still unknown says so.

## The exe

GOG release, **SHA-256 `16eab3f4827d37ef93111173a831b0f668ef8bdffa4442c740f2574f23dcc120`**, 79,232,920 bytes
(record as `SHA_GOG`).

- **Plain, and verified so.** Nine sections (`.text .rdata .data .pdata _RDATA .mydata .xbld .rsrc .reloc`), no
  `.bind`, no SteamStub, entry point inside `.text`. The Authenticode signature **verifies**: the signed digest
  equals the file's own, countersigned to `MachineGames Sweden AB`. So the file is byte-for-byte as MachineGames
  shipped it.
  - Two false alarms worth recording so they are not re-investigated: the string `.bind` occurs 16 times in data
    and is not a section, and the six `Denuvo` hits are `DenuvoAntiCheat` network log strings from the shared
    engine's multiplayer SDK, not Anti-Tamper. A Steam copy of this exe exists with `.bind` present but bypassed
    and a signature that no longer verifies; that one is a DRM-stripped build and is not what this project targets.
- **GOG, not Steam.** Imports `Galaxy64.dll` (2) and `GalaxySteamWrapper64.dll` (11, Steam's own API names routed
  through Galaxy) in place of `steam_api64.dll`. The Eternal port's GOG edition handling is the closest precedent
  (`src/galaxy.c`).
- **Fits the iOS guest strip.** Image base 0x140000000, SizeOfImage 0x746e000, so the image ends at 0x14746e000,
  well inside `GUEST_STRIP` 0x24000000 (ends 0x164000000), leaving room for the DLL modules.
- **Code size.** `.text` is 0x2be76cc (43.8 MB) against DOOM Eternal's 44 MB and Dark Ages' 54 MB, so expect
  generated C comparable to Eternal's, not Dark Ages'.
- **154,582 functions** in the exception directory.

## AVX: measured by the translator

`make gen` translated **139,398 functions** (88,152 from `.pdata`, 51,246 found by following calls) against this exe
and reports what it could not translate. Counted from the generated C, which is ground truth:

| | Great Circle | Dark Ages |
| --- | --- | --- |
| functions holding untranslatable instructions | **203** of 139,398 (0.15%) | 3,169 of 218,599 (1.4%) |
| AVX / AVX-512 instructions | **85,755** | 92,099 |
| distinct AVX mnemonics | 168 | - |
| AVX-512 (EVEX-only forms) | 5,077 | ~15,000 |

So the *volume* of instruction-set work is comparable to Dark Ages. What differs is its shape: it is concentrated in
203 functions, median 239 instructions each, the heaviest being `1400aa710` with 6,284 -- compiler-vectorised or
hand-written SIMD kernels -- rather than spread across 3,169 functions. Fewer places to verify, the same breadth of
instructions to implement. The AVX work belongs to the framework's translator, so every port gets it: it is not a
reason to choose this game over another.

Also untranslated: 35 `shlx` (BMI2). The 3,923 `int3` and 73 `ud2` sites are alignment padding and deliberate traps,
not work.

**A correction, recorded so it is not repeated.** An earlier static scan of this exe reported 14 functions and 286 AVX
instructions, and a verdict was built on it. It was wrong by two orders of magnitude. The scan disassembled each
`.pdata` function linearly from its start, which desynchronises the moment padding or inline data is decoded as an
instruction -- so it stopped seeing VEX encodings in precisely the large SIMD kernels that hold almost all of them.
Two later guesses at the cause were also wrong: the functions are not missing from `.pdata` (91.8% of them are listed
there), and `bad_insn` is not only about AVX (3,014 of the 3,217 functions carrying one hold nothing but `int3`
padding). Trust `recomp64.py`, which follows control flow, over any linear sweep.

What does still hold, because it came from strings rather than disassembly: **the CPU gate does not require AVX.** Its
fatal messages stop at SSE4.2, there is no "does not support AVX" message in the image, and `AVX & ` is used only by
the CPU description builder at `140552388`.

## The AVX is Intel's texture compressor, and it is dispatched away

**Identified.** 189 of the 203 functions sit in the first megabyte of `.text` and are
**Intel's ISPC Texture Compressor** (`ispc_texcomp`): the image carries its assertion strings, naming
`kernel.ispc` with `mode <= 7` (BC7's eight modes), `qep` (quantised endpoints), `qblock` and `best_q>=0`.
Each assertion appears exactly **9 times**, which is ISPC compiling one kernel per ISA target. The engine reaches it
from the image pipeline -- walking the call graph out of the cluster lands in `idImageManager` (`.bimage`,
`ScratchImage`, `_defaultCube`, `_blackr8`, `_noFalloff`).

**It is runtime-dispatched, and the SSE path is fully present.** Eight exported entry points at `140001180`,
`140001200`, `140001280`, `140001300`, `140001380`, `140001410`, `1400014a0` and `140001530`, each switching on one
global (`143e2f1b0`) that is set from `cpuid` (`__get_system_isa`, the cpuid call at `140001070` via `140001160`).
Each stub selects between six variants, and counting the AVX in each variant's whole call tree shows two of them hold
**none at all**:

| stub | AVX tiers (instructions in the call tree) | AVX-free tiers |
| --- | --- | --- |
| `140001380` | `140034540`: 5,456 / `14007d360`: 11,277 / `1400db9a0`: 17,598 | `140126fe0`: **0** (34 fns) / `14017a020`: **0** (34 fns) |
| `140001410` | `1400333d0`: 5,399 / `14007b690`: 9,613 / `1400d7ee0`: 15,164 | `140125e20`: **0** / `140178e00`: **0** |
| `1400014a0` | `1400323d0`: 4,631 / `14007a240`: 9,257 / `1400d6a20`: 11,597 | `140124c60`: **0** / `140177b80`: **0** |

So a full SSE implementation of every kernel is in the binary and translates cleanly.

**And the framework already reports no AVX.** `cpu_cpuid` in `framework/runtime/rt.c` sets leaf 1 ecx to SSE3, SSSE3,
CX16, SSE4.1, SSE4.2 and POPCNT with the comment "no AVX/OSXSAVE/FMA", and returns leaf 7 as all zeros ("no
AVX2/BMI"). So `__get_system_isa` should resolve to an SSE tier and the AVX variants should never be entered.

**The other 14 functions, 4,216 instructions, are dispatch-gated too.** The two largest (`142480510`, 2,162 and
`14247def0`, 1,615) are called only from `141fed070`, which belongs to the `141fexxxxx` group that calls its own
`cpuid` at `141fece90`; `142483ed0` and `142483d20` hang off the same group. Six more (`142b3a300`, `142b3a540`,
`142b3a6a0`, `142b3a4b0`, `142b34a70`, `142004fa0`) have no direct caller at all and are reached only through
pointers -- the CRT's function-pointer dispatch for its vectorised `memcpy`/`memset`. That leaves four functions with
direct callers and **71 instructions between them** (`1422899d0` 59, `141ff6f20` 5, `142b70940` 4, `140d582c0` 3).

**What this means for the port: the AVX translator work is probably not needed for this game.** Not "deferred" --
not needed, because the code is never entered. That is a different conclusion from the one in the commit that
introduced these notes, which costed it at 30-70 hours.

**How it will be confirmed, cheaply.** This is static reasoning, and `bad_insn` aborts loudly with the instruction
and its address, so a single run settles it: if the dispatcher does resolve to SSE, no `bad_insn` in this cluster is
ever reached. Nothing needs building first beyond what a normal boot requires. If one *is* reached, the log names
exactly which function, and the fix is to look at why `__get_system_isa` chose that tier rather than to implement
AVX.

**Worth re-asking for Dark Ages.** Its notes cost 3,169 functions and 92,099 instructions as translator work and set
"AVX in the translator" as the next step. If its AVX is also ISPC and CRT dispatch, the same reasoning may retire
most of that too. Its notes already found that the CPU gate wants SSE4.2 rather than AVX, and that it boots.

## Imports (what has to be replaced or stubbed)

`vulkan-1.dll` (98 commands, against Dark Ages' 62), `oo2core_9_win64.dll` (9), `bink2w64.dll` (24),
`XINPUT1_4.dll`, `XCurl.dll` (16), and four the Eternal port never had:

- **`NRC_Vulkan.dll` (15)** — NVIDIA Neural Radiance Cache, C++-mangled `nrc::vulkan::Context` methods
  (`BeginFrame`, `QueryAndTrain`, `Resolve`, `EndFrame`). Path-tracing-era NVIDIA tech; almost certainly tied to
  the path tracing mode and so a candidate for stubbing.
- **`NRD.dll` (7)** and **`NRI.dll` (4)** — NVIDIA Real-Time Denoisers behind NVIDIA's render interface, the same
  pair Dark Ages imports. `GetComputeDispatches` hands the engine a list of compute passes, so this is CPU-side
  code plus embedded shaders: a translated module, or stubbed at the cost of noisy lighting.
- **`libxess.dll` (15)** — Intel XeSS upscaling. MetalFX covers upscaling on iOS, so stub and point the engine at
  the MetalFX path, as the Dark Ages notes plan for FidelityFX.

## The renderer is close to Eternal's

`tools/vk_xref.py` (from the Dark Ages tree) charges every Vulkan call to its containing function: **212
functions**, 5 import thunks, 111 dispatch-table slots. Matched against `docs/eternal-reference/vk-xref.txt`,
several entry points have **identical call signatures** — the same commands, the same counts:

| Great Circle | calls | Eternal counterpart |
| --- | --- | --- |
| `140c34d60` | `vkCmdPipelineBarrier`*2, `vkCmdBindDescriptorSets`, `vkCmdBindPipeline`, `vkCmdDispatch`, `vkCmdCopyImageToBuffer` | `141c647e0` — identical |
| `140dd6cc0` | pass begin/end + `vkCreateRenderPass`, `vkCreateImageView`, `vkCreateFramebuffer`, `vkCmdClearColorImage`, 2 barriers | `rn_pass_begin` `141d20080` — identical |
| `140dd6910` | `vkCmdCopyBufferToImage`, `vkCmdPipelineBarrier`, `vkCmdCopyBuffer`, `vkCmdCopyImageToBuffer` | `rn_transfer_run` `141d1fd34` — identical |
| `140db1984` | `vkCmdBindDescriptorSets`, `vkCmdTraceRaysKHR` | `141c358ac` — identical |
| `140da00f0` | `vkDestroyShaderModule`, `vkCreateShaderModule` | `rn_shader_create` `141c12a20` — identical |
| `140dd7ba0`, `140dd7cc0` | `vkCreateImage`, `vkGetImageMemoryRequirements`, `vkDestroyImage` | `rn_image_create` `141d3a590` — identical |
| `140dd9075` | `vkBindImageMemory`*3, `vkDestroyImage`*2 | `141d39350` — identical |
| `140dacd4f` | `vkCreatePipelineLayout`, `vkCreateDeferredOperationKHR`, `vkCreateRayTracingPipelinesKHR`, `vkGetDeferredOperationMaxConcurrencyKHR` | `141c30ab7` — same but for the layout call |
| `140daeb30` | `vkCreateComputePipelines` | `rn_compute_create` `141c2f610` |
| `140da5560` / `140da5a62` | `vkCreateFramebuffer` / `vkCmdBeginRenderPass` | `141c361f0` / `141c35d6e` |
| `140dabe10` | `vkCreateGraphicsPipelines` | `141c2f781` |
| `140dcdac0` | `vkQueuePresentKHR`*2, `vkWaitForPresentKHR`, `vkQueueSubmit` | `rn_swap_present` `141d09670` + present_wait |
| `140dcd846` | `vkAcquireNextImageKHR`*2, `vkAcquireFullScreenExclusiveModeEXT` | `rn_swap_acquire` `141d0934e` |
| `140dcce3c` | `vkCreateSwapchainKHR`*5, `vkGetSwapchainImagesKHR`*4, `vkCreateSemaphore`, `vkCreateImageView` | `rn_swap_recreate` `141d099ae` |
| `140dce140` | `vkGetAccelerationStructureBuildSizesKHR`, `vkCreateAccelerationStructureKHR`, `vkGetAccelerationStructureDeviceAddressKHR`, `vkCmdBuildAccelerationStructuresKHR`, barrier | ray tracing (`src/render/rn_rt.m`) |

**No dynamic rendering.** `vkCmdBeginRendering` / `vkCmdEndRendering` appear nowhere in the image, exactly as in
Eternal. Dark Ages uses both the render-pass and the dynamic-rendering path and needs both to work; this engine
needs only the one `src/render/rn_pass.m` already models. This is the second big saving over Dark Ages.

**Where it differs, and what that costs:**

- **The draw path.** Eternal's draw functions issue 12-13 dynamic state commands each (`vkCmdSetViewport`,
  `SetScissor`, `SetDepthBias`, `SetLineWidth`, `SetStencilCompareMask`, ...); the counterparts here
  (`140db4657`, `140db4a26`, `140dc2fb5`, `140db4...`) issue 5 (`BindPipeline`, `BindDescriptorSets`,
  `BindVertexBuffers`, `BindIndexBuffer`, the draw). The exe links `VK_EXT_extended_dynamic_state`, so state is
  being set differently. Every draw patch needs its arguments read out at the site regardless, but do not expect
  Eternal's patch list to map one-to-one here.
- **`vkWaitForPresentKHR`** (`VK_KHR_present_wait`) in the present path, which Eternal does not use.
- **A second, self-contained Vulkan renderer** at `142066ad0`, `142068050`, `1420673d0`, `142069090`,
  `1420694b0`: its own image creation, swapchain, render pass, draw and present loop, in the high `.text` range
  away from the engine renderer. Probably a bootstrap or loading-screen renderer, or a statically linked
  library's. **Unidentified — identify it before assuming the engine renderer is all of it.**

## Ray tracing: not optional, and the Vulkan reference route is closed

The missing-extension errors say so in as many words: `Missing Vulkan instance extension(s). ... Hardware ray
tracing is required.`, and the same for device extensions and device properties. There is a separate
`Please update your driver: %s is required for path tracing.`, which suggests path tracing is gated apart from
base ray tracing; **which extensions are fatal and which only clear a feature flag has not been worked out** (the
Dark Ages equivalent is the `F_140c2eda0`..`F_140c2f5f8` walk).

The five ray tracing extensions (`VK_KHR_acceleration_structure`, `ray_tracing_pipeline`, `ray_query`,
`deferred_host_operations`, `pipeline_library`) sit together in a 32-entry pointer table at `142e72128`; the
optional-extension walks that name strings directly are at `140dc51ae` and `140dbf6b0`, and the instance one at
`140dbe666`.

What follows for the port:

- **KosmicKrisp cannot run this game.** The driver implements no ray tracing at all, and unlike Dark Ages — which
  logs `GPU Notice: Dynamically disabling Dynamic GI` and carries on — this engine refuses to start. So there is
  no Vulkan reference build to boot first and no equivalent of the Dark Ages black-screen debugging route. The
  native Metal renderer has to produce a correct frame from the start.
- **That renderer's ray tracing now works on a phone.** DOOM Eternal Recomp's `src/render/rn_rt.m` ran ray-traced
  reflections on an A20 Pro on 2026-12-20 (log `DOOMEternal-recomp.prev-4.log`: ray tracing kernel ready, 44
  modules, `r_useRayTracing 1`, ~11 minutes at a 30 fps cap). Start from that file, not Dark Ages' older copy.
- **It is used for far more here.** Eternal uses ray tracing for reflections only; this game's base lighting
  depends on it. Expect the acceleration structure and trace load to be much heavier than anything measured.

## Memory is the open risk

The same Eternal run peaked at a **7,995 MB footprint with 197 MB available**, bottoming out at 154 MB free, with
the GPU at 84-88% and the phone at thermal state 2 — and that is the lighter game with ray tracing confined to
reflections. The Great Circle asks for 16 GB and an 8 GB GPU on PC. It does ship on Switch 2 (12 May 2026), so
the content can be cut down for a portable machine, but that is a separately optimised build and not this exe.
Whether it fits an iPhone cannot be answered until it runs.

## Order of work

1. Skeleton from DOOM Eternal Recomp (not Dark Ages): `framework/`, `ios/`, `src/render`, `tools/`, with every
   engine address taken out and Eternal's kept in `docs/eternal-reference/`. Carry `src/galaxy.c` across; this is
   a GOG build.
2. `make check-exe` (pin `SHA_GOG` above), `make imports`, `make gen`. Done once already: it completes and emits
   139,398 functions. Its 203 untranslated functions are the dispatched-away AVX above; expect to need none of them.
3. Link and boot with the renderer's natives off, and read the log's unimplemented-import lines.
4. Fill `tools/native.txt` from the table above, confirming each address against its prologue first — several are
   call-site owners from the exception table rather than true entry points.
5. `tools/patches.txt`: the draw, pass and submit sites, arguments read out at each site.
6. Ray tracing before anything else can look right, from Eternal's current `rn_rt.m`.
7. iOS: capture build, shaders, then memory.

## Still unknown

- Which device extensions and properties are fatal, and whether base ray tracing is separable from path tracing.
- Whether the shaders use ray queries as well as ray tracing pipelines (the shaders are in the game data, not the
  exe, so this cannot be answered from the image).
- What the `142066ad0` renderer cluster is.
- The Steam app id (`src/game.c` has 0): unknown, and unused while the GOG release is the only target.
- Whether the game fits in an iPhone's memory at any settings.

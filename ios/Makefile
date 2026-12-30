# iOS build of Great Circle Recomp: static libraries and patched/generated runtime files for the Xcode target in ios/app.
#   make -f ios/Makefile libs -j8      (from the repository's top folder; see ios/BUILDING.md)
# Translate first, with the top Makefile, exactly as for macOS (the generated C is the same; only the compiler target differs):
#   make gen gen-dll gen-bink gen-party
# The DLLs keep the macOS rebases (Oodle 0x160000000, Bink 0x161000000, Party 0x162000000): on iOS they sit inside the address
# strip the runtime claims at launch, 0x140000000-0x164000000 (ios/patches/framework/0001 + the GUEST_STRIP edit below).
FW     = framework
OUT    = ios/build
PYTHON = .venv/bin/python
SDK   := $(shell xcrun --sdk iphoneos --show-sdk-path)
CC     = xcrun clang -target arm64-apple-ios26.0 -isysroot $(SDK)
GEN_CFLAGS = -O2 -g0 -Wno-unused-variable -Wno-unused-but-set-variable -Wno-unused-label -Wno-parentheses-equality -DRT_RELAX_FP -I$(FW)/runtime
# the strip: the exe image from 0x140000000 (it ends at 0x14746e000) and the code DLLs up to 0x164000000
GUEST_STRIP = 0x24000000
# the edition, as the top Makefile finds it (Steam or GOG exe): the renderer and src/game.c are compiled for it
SHA_GOG = 998c2d64f51259a1b30cfcd1e24f8c809808b562428d25a0f03b1dd1a16ff43c
EDITION := $(shell [ "$$(shasum -a 256 orig.exe 2>/dev/null | cut -d' ' -f1)" = $(SHA_GOG) ] && echo gog || echo steam)
EDITION_DEF = $(if $(filter gog,$(EDITION)),-DGC_EDITION_GOG)

define LIB
$(1)_SRC = $$(sort $$(wildcard $(2)/code_*.c)) $(2)/tables.c
$(1)_OBJ = $$(patsubst %.c,$$(OUT)/%.o,$$($(1)_SRC))
$$(OUT)/$(2)/%.o: $(2)/%.c $(FW)/runtime/cpu.h $(FW)/runtime/tables.h
	@mkdir -p $$(dir $$@)
	$$(CC) $$(GEN_CFLAGS) $(3) -c $$< -o $$@
$$(OUT)/lib$(1).a: $$($(1)_OBJ)
	rm -f $$@; ar rcs $$@ $$^
endef
$(eval $(call LIB,game,gen,))
# The texture quality setting's streaming pool sizes (idGameSettings, function 0x1414222d0: 1024..4608 MB by quality)
# go through ios_pool_clamp (ios/runtime/memcaps_ios.c), so the pool is never above Settings > "Texture pool". The game
# sets is_poolSize there itself, at its own time: only the number changes (a pool changed while a level loads stops
# the engine with "Unsupported heap size", playable-4). The shadow quality setting's atlas size (r_shadowAtlasWidth and
# Height, set in 0x141422000 from the quality's preset: up to 8192) goes through ios_shadow_clamp the same way, so the
# atlas stays at 4096. Steam build only (the GOG build's code differs).
ifneq ($(EDITION),gog)
$(OUT)/gen_patched/code_0233.c: gen/code_0233.c ios/Makefile
	@mkdir -p $(dir $@)
	{ printf '%s\n' 'unsigned ios_pool_clamp(unsigned mb);' 'unsigned ios_shadow_clamp(unsigned size);'; \
	 perl -0pe 's/(    R_rcx = \(uint64_t\)\(0x146b24620ull\);\n    R_rdx = \(uint32_t\)\(\(uint32_t\)0x[0-9a-f]+ull\);\n)/$$1    R_rdx = (uint32_t)ios_pool_clamp((unsigned)R_rdx);\n/g; s/(    R_rdx = \(uint32_t\)\(rds32\(\(uint64_t\)\(R_rsp \+ 0x3[04]ull\)\)\);\n    R_rcx = \(uint64_t\)\(0x146683(?:2a0|320)ull\);\n)/$$1    R_rdx = (uint32_t)ios_shadow_clamp((unsigned)R_rdx);\n/g' $<; } > $@
	@[ "$$(grep -c 'ios_pool_clamp((unsigned)R_rdx)' $@)" = 6 ] || { echo "ios/Makefile: gen/code_0233.c changed, the texture pool clamp did not apply 6 times"; mv -f $@ $@.bad; exit 1; }
	@[ "$$(grep -c 'ios_shadow_clamp((unsigned)R_rdx)' $@)" = 2 ] || { echo "ios/Makefile: gen/code_0233.c changed, the shadow map clamp did not apply 2 times"; mv -f $@ $@.bad; exit 1; }
$(OUT)/gen/code_0233.o: $(OUT)/gen_patched/code_0233.c $(FW)/runtime/cpu.h $(FW)/runtime/tables.h
	@mkdir -p $(dir $@)
	$(CC) $(GEN_CFLAGS) -Igen -c $< -o $@
endif
$(eval $(call LIB,oo2core_9_win64,gen_oodle,-DRT_TSO=0))
$(eval $(call LIB,bink2w64,gen_bink,-DRT_TSO=0))
$(eval $(call LIB,partywin,gen_party,))

# the native Metal renderer (src/render), compiled for iOS (the #if TARGET_OS_IPHONE parts: rn_frame.m, rn_pipeline.m, rn_mtl.m)
RENDER_SRC = $(wildcard src/render/*.m) $(wildcard src/render/*.c)
RENDER_OBJ = $(patsubst %,$(OUT)/render/%.o,$(notdir $(RENDER_SRC)))
RENDER_CFLAGS = -O2 -g -Isrc/render -I$(FW)/runtime -I$(FW)/third_party/vulkan/include -Wall -Wno-unused-function -Wno-unused-variable \
                -Wno-unused-but-set-variable -Werror=implicit-function-declaration $(EDITION_DEF)
$(OUT)/render/%.m.o: src/render/%.m $(wildcard src/render/*.h) $(OUT)/edition
	@mkdir -p $(dir $@)
	$(CC) $(RENDER_CFLAGS) -fobjc-arc -c $< -o $@
$(OUT)/render/%.c.o: src/render/%.c $(wildcard src/render/*.h) $(OUT)/edition
	@mkdir -p $(dir $@)
	$(CC) $(RENDER_CFLAGS) -c $< -o $@
$(OUT)/librender.a: $(RENDER_OBJ)
	rm -f $@; ar rcs $@ $^
$(OUT)/edition: FORCE
	@mkdir -p $(OUT); [ "$$(cat $@ 2>/dev/null)" = "$(EDITION)" ] || echo "$(EDITION)" > $@
	@echo "ios: $(EDITION) edition"
FORCE:

GENERATED = $(OUT)/rt.c $(OUT)/steam.c $(OUT)/kernel32.c $(OUT)/handles.c $(OUT)/xaudio2.c $(OUT)/input.c $(OUT)/gamepad.m $(OUT)/display_ios.c $(OUT)/TheGreatCircle.exe $(OUT)/edition.h
libs: $(OUT)/libgame.a $(OUT)/liboo2core_9_win64.a $(OUT)/libbink2w64.a $(OUT)/libpartywin.a $(OUT)/librender.a $(GENERATED)
	@mkdir -p $(OUT)/shaders   # xcodegen keeps the optional folder reference even when it is missing; an empty folder is the capture build
	@test -f $(OUT)/shaders/greatcircle.metallib && echo "ios: shaders/greatcircle.metallib present: playable build" \
	  || echo "ios: no shaders yet: this is the capture build (ios/BUILDING.md, step 5)"

# rt.c with the iOS guest-strip patch (the framework submodule stays pristine), the strip grown to GUEST_STRIP
$(OUT)/rt.c: $(FW)/runtime/rt.c ios/patches/framework/0001-ios-claim-guest-strip.patch ios/Makefile
	@mkdir -p $(OUT)
	cp $(FW)/runtime/rt.c $@
	patch $@ < ios/patches/framework/0001-ios-claim-guest-strip.patch
	sed -i '' 's|^#define GUEST_SEGMENT_SIZE 0x18000000$$|#define GUEST_SEGMENT_SIZE $(GUEST_STRIP)   /* iOS: Indiana Jones and the Great Circle exe + DLLs (ios/Makefile) */|' $@
	@grep -q 'GUEST_SEGMENT_SIZE $(GUEST_STRIP)' $@ || { echo "ios/Makefile: rt.c changed, the strip size edit did not apply"; rm -f $@; exit 1; }
# steam.c: a short offline-failure delay (DOOM port), and ISteamRemoteStorage on local files (the game's saves: steam_storage_ios.inc).
# GREATCIRCLE_ONLINE_LOGIN=1 restores the original delay.
$(OUT)/steam.c: $(FW)/runtime/steam.c ios/runtime/steam_storage_ios.inc
	@mkdir -p $(OUT)
	sed 's|^\#define OFFLINE_DELAY_MS 10000.*|static int offline_delay_ms(void) { const char *e = getenv("GREATCIRCLE_ONLINE_LOGIN"); return e \&\& *e == 0x31 ? 10000 : 300; }\n\#define OFFLINE_DELAY_MS offline_delay_ms()|' $< > $@
	@grep -q offline_delay_ms $@ || { echo "ios/Makefile: steam.c changed, the offline-delay edit did not apply"; rm -f $@; exit 1; }
	cat ios/runtime/steam_storage_ios.inc >> $@
# kernel32.c: decommit on 16 KB host pages (patches/framework/0002) and an 8 GB machine reported (the framework claims 16 GB, so the
# game would size its caches past the ~6 GB an iPhone app may use). The region table is already 65536 upstream.
# Available physical memory is min(os_proc_available_memory(), 5 GB) at call time: the app's real headroom under its iOS limit.
# SwitchToThread wait loops nap longer the longer they wait (20 us, then 50 us after ~4 ms, 200 us after ~40 ms: the added
# wake-up delay stays small next to the wait) and count calls and naps for the [perf] line (ios/runtime/kernel32_yield_ios.inc).
$(OUT)/kernel32.c: $(FW)/runtime/kernel32.c ios/patches/framework/0002-ios-decommit-host-pages.patch ios/runtime/kernel32_yield_ios.inc ios/Makefile ios/runtime/vmcensus_ios.inc
	@mkdir -p $(OUT)
	{ printf '%s\n' '#include <os/proc.h>' '#include <stdint.h>' 'static uint64_t ios_avail_phys(void) { uint64_t a = (uint64_t)os_proc_available_memory(), cap = 5ull << 30; return a && a < cap ? a : cap; }'; \
	 cat ios/runtime/kernel32_yield_ios.inc; \
	 sed -e 's|run = now - last_ns < 50000 ? run + 1 : 0;|static __thread uint32_t nap_ns; run = now - last_ns < 50000 + nap_ns ? run + 1 : 0; IOS_TALLY(ios_yields, 1);|' \
	     -e 's|if (!plain \&\& run > 64) { struct timespec ts = { 0, 20000 }; nanosleep(\&ts, NULL); }|if (!plain \&\& run > 64) { nap_ns = run > 1024 ? 200000 : run > 256 ? 50000 : 20000; struct timespec ts = { 0, (long)nap_ns }; nanosleep(\&ts, NULL); IOS_TALLY(ios_nap_us, nap_ns / 1000); }|' \
	     -e 's|^    else sched_yield();$$|    else { nap_ns = 0; sched_yield(); }|' \
	     -e 's|^\(void I_kernel32_dll_Sleep(CPU \*c) {.*\)else sched_yield(); }$$|\1else { IOS_TALLY(ios_sleep0, 1); sched_yield(); } }|' \
	 -e 's|^void I_kernel32_dll_QueryPerformanceCounter(CPU \*c) { wr64(|extern void ios_qpc_note(uint64_t); void I_kernel32_dll_QueryPerformanceCounter(CPU *c) { ios_qpc_note(rd64(C.rsp)); wr64(|' -e 's|total = 16ull << 30, avail = 12ull << 30|total = 8ull << 30, avail = ios_avail_phys()|' -e 's|wr64(b + 8, 16ull << 30); wr64(b + 16, 12ull << 30); wr64(b + 24, 32ull << 30); wr64(b + 32, 24ull << 30)|wr64(b + 8, 8ull << 30); wr64(b + 16, ios_avail_phys()); wr64(b + 24, 16ull << 30); wr64(b + 32, 10ull << 30)|' -e 's|if (nregions < 65536) regions\[nregions++\] = (Region){ G(p), size };|if (nregions < 65536) regions[nregions++] = (Region){ G(p), size }; else { static int full; if (full++ % 256 == 0) rt_log("[vm] region table full, allocation %d not tracked\\n", full); }|' $<; } > $@
	@grep -q 'total = 8ull << 30, avail = ios_avail_phys()' $@ && grep -q 'wr64(b + 16, ios_avail_phys())' $@ && grep -q 'region table full' $@ && grep -q 'nap_ns = run > 1024' $@ && grep -q 'IOS_TALLY(ios_sleep0' $@ && grep -q 'ios_qpc_note(rd64' $@ && grep -q 'else { nap_ns = 0; sched_yield(); }' $@ || { echo "ios/Makefile: kernel32.c changed, the memory or wait-loop edits did not apply"; rm -f $@; exit 1; }
	patch $@ < ios/patches/framework/0002-ios-decommit-host-pages.patch
	@printf '%s\n' 'void rt_ios_vm_stats(int *n, unsigned long long *bytes) { unsigned long long t = 0; pthread_mutex_lock(&vmu); *n = nregions; for (int i = 0; i < nregions; i++) t += regions[i].size; pthread_mutex_unlock(&vmu); *bytes = t; }' >> $@
	cat ios/runtime/vmcensus_ios.inc >> $@
# handles.c: the Windows waits counted by caller for the [wait] diagnostics lines (ios/runtime/handles_stats_ios.inc)
$(OUT)/handles.c: $(FW)/runtime/handles.c ios/runtime/handles_stats_ios.inc ios/Makefile
	@mkdir -p $(OUT)
	{ printf '%s\n' '#include <stdint.h>' 'static __thread uint64_t hw_ret;'; \
	 sed -e 's|^uint32_t h_wait(int n, const uint64_t \*hs, int all, uint32_t ms) {$$|static uint32_t h_wait_inner(int n, const uint64_t *hs, int all, uint32_t ms) {|' \
	     -e 's|{ uint64_t h = A0; RET(h_wait(|{ uint64_t h = A0; hw_ret = rd64(C.rsp); RET(h_wait(|' \
	     -e 's|^    RET(h_wait((int)n, hs, (int)A2, (uint32_t)A3));|    hw_ret = rd64(C.rsp); RET(h_wait((int)n, hs, (int)A2, (uint32_t)A3));|' $<; \
	 cat ios/runtime/handles_stats_ios.inc; } > $@
	@grep -q 'static uint32_t h_wait_inner' $@ && [ $$(grep -c 'hw_ret = rd64(C.rsp)' $@) = 3 ] || { echo "ios/Makefile: handles.c changed, the wait-count edits did not apply"; rm -f $@; exit 1; }
# xaudio2.c: a new mastering voice restarts a stopped engine (silent video audio otherwise; found in the DOOM port)
$(OUT)/xaudio2.c: $(FW)/runtime/xaudio2.c ios/patches/framework/0003-xaudio2-restart-on-mastering-voice.patch
	@mkdir -p $(OUT)
	cp $(FW)/runtime/xaudio2.c $@
	patch $@ < ios/patches/framework/0003-xaudio2-restart-on-mastering-voice.patch
# gamepad.m with ios/runtime/gamepad_extra.inc appended (gamepad_has: cocoa_ios.m's 1 s check)
$(OUT)/gamepad.m: $(FW)/runtime/gamepad.m ios/runtime/gamepad_extra.inc ios/Makefile
	@mkdir -p $(OUT)
	cat $< ios/runtime/gamepad_extra.inc > $@
# input.c: XInputGetState counts the game's polls per slot and can keep slot 1 connected (ios/runtime/devnotify_ios.c)
$(OUT)/input.c: $(FW)/runtime/input.c ios/Makefile
	@mkdir -p $(OUT)
	{ printf '%s\n' 'void ios_xinput_poll(unsigned user); int ios_pad_always(unsigned user, unsigned char st[16]); int ios_touch_stick(unsigned user, unsigned char st[16]); void ios_xinput_state(unsigned user, int ok, const unsigned char st[16]);'; \
	 sed 's|    if (!gamepad_state((int)(uint32_t)A0, st, guide)) { RET(ERROR_DEVICE_NOT_CONNECTED); return; }|    ios_xinput_poll((uint32_t)A0);\n    { int ok_ = gamepad_state((int)(uint32_t)A0, st, guide) \|\| ios_touch_stick((uint32_t)A0, st) \|\| ios_pad_always((uint32_t)A0, st); ios_xinput_state((uint32_t)A0, ok_, st);\n    if (!ok_) { RET(ERROR_DEVICE_NOT_CONNECTED); return; } }|' $<; } > $@
	@grep -q 'ios_xinput_poll((uint32_t)A0)' $@ || { echo "ios/Makefile: input.c changed, the XInput edit did not apply"; rm -f $@; exit 1; }
# display.c on one UIScreen
$(OUT)/display_ios.c: $(FW)/runtime/display.c ios/scripts/gen_display_ios.py
	@mkdir -p $(OUT)
	python3 ios/scripts/gen_display_ios.py . $@
# the exe the build translated, bundled into the app (src/game.c: rt_game.image on iOS)
$(OUT)/TheGreatCircle.exe: orig.exe
	@mkdir -p $(OUT)
	cp -L $< $@
# src/game.c and src/galaxy.c are compiled by Xcode: the edition goes there as a header Xcode force-includes
$(OUT)/edition.h: $(OUT)/edition
	@[ "$(EDITION)" = gog ] && echo '#define GC_EDITION_GOG 1' > $@ || echo '/* steam */' > $@

# ---- shaders (ios/BUILDING.md, step 6): the SPIR-V the capture build wrote to the phone's Documents/spirv, copied to SPIRV_DIR,
# converted with tools/shaders.py for iOS into ios/build/shaders (greatcircle.metallib + manifest.txt), which Xcode bundles.
SPIRV_DIR ?= ios/spirv
SPIRV_CROSS ?=
shaders:
	@ls $(SPIRV_DIR)/*.spv >/dev/null 2>&1 || { echo "no $(SPIRV_DIR)/*.spv: copy the phone's Documents/spirv folder there first"; exit 1; }
	$(PYTHON) -I tools/shaders.py $(SPIRV_DIR) $(OUT)/shaders --ios $(if $(SPIRV_CROSS),--spirv-cross "$(SPIRV_CROSS)")
# shaders the engine creates only later (the phone saves them to Documents/shaders-late): LATE_DIR holds the .spv files copied from
# there; each gets its .metal and .manifest next to it, to be copied back into the phone's Documents/shaders-late.
LATE_DIR ?= ios/shaders-late
shaders-late:
	@for f in $(LATE_DIR)/*.spv; do $(PYTHON) -I tools/shaders.py --one $$f $(LATE_DIR) $(if $(SPIRV_CROSS),--spirv-cross "$(SPIRV_CROSS)") || exit 1; done
	@echo "copy the .metal and .manifest files in $(LATE_DIR) to the phone's Documents/shaders-late"
.PHONY: libs shaders shaders-late FORCE

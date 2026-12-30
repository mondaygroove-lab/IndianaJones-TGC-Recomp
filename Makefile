# Indiana Jones and the Great Circle on Recomp-Framework (framework/, target win64): a 64-bit Windows game recompiled to native arm64 macOS.
#   make gen           translate orig.exe -> gen/*.c
#   make -j8 build     build build/boot
#   make package       build/IndianaJonesandtheGreatCircle.app
#   make -j6 ipa PLATFORM=ios   build-ios/IndianaJonesandtheGreatCircle.ipa, unsigned (README.md)
#   make runtime       compile the framework's runtime and src/ without the game (a quick check)
FW        = framework
# PLATFORM=ios on the command line: the same translation built for an iPhone (framework/docs/ios.md), in a folder of its own
BUILD     = $(if $(filter ios%,$(PLATFORM)),build-$(PLATFORM),build)
# orig.exe is a link to the player's TheGreatCircle.exe: the GOG release, which has no wrapper, so the file itself is
# what is translated and loaded. The addresses in patches_gog.txt and not_functions_gog.txt only fit that build.
GAME_EXE  = orig.exe
SHA_GOG   = 16eab3f4827d37ef93111173a831b0f668ef8bdffa4442c740f2574f23dcc120
APP_NAME  = IndianaJonesandtheGreatCircle
APP_DISPLAY = Indiana Jones and the Great Circle
BUNDLE_ID = com.nightsight.indianajones-tgc-recomp.gog
GAME_SRC  = src/game.c src/galaxy.c src/galaxy_steam.c src/job_sem.c src/frame_deadline.c src/unpack_meter.c
NATIVE    = native.txt
PATCHES   = patches_gog.txt
# the game's DLLs that are translated with it: written by `recomp modules`
# Motor (id Tech 7) as built for this game is compiled for AVX2: its ordinary code is VEX-encoded
RECOMP_AVX = 1
# store only the registers something reads at calls and returns
RECOMP_LIVE_REGS = 1
# branch targets the scans took for function starts (not_functions_gog.txt)
NOT_FUNCTIONS = not_functions_gog.txt
-include modules.mk
# the native Metal renderer, force-loaded so its strong I_vulkan_1_dll_* entries replace the translator's stubs.
# It starts from DOOM-The-Dark-Ages-Recomp's (MIT): its Vulkan-level natives work for any id Tech game; its engine-level
# hooks (rn_frame.m, rn_image_native.m, rn_upload.m, rn_descriptor.m's set_write, rn_streamline.m, rn_console.c) name
# Dark Ages addresses and stay unused until native.txt / patches.txt point Indy's own functions at them.
EXTRA_LIBS_FORCE += $(BUILD)/librender.a
# The renderer is Metal 4 only (rn_mtl.h), which needs macOS 26.
MACOS_MIN = 26.0
IOS_MIN = 26.0
include $(FW)/win64/win64.mk
# id Tech synchronizes its threads through integer flags and locks, so float and vector accesses don't need x86 ordering
# (as in the DOOM and Wolfenstein ports; framework README, "Memory ordering"). A change here needs the gen folders rebuilt.
GEN_CFLAGS += -DRT_RELAX_FP
ifeq ($(PLATFORM),ios)
GEN_CFLAGS += -mcpu=apple-a17   # (every phone with the memory for this game: some 3 % fewer instructions)
endif
LDFLAGS += $(if $(PLATFORM_IS_IOS),,-mmacosx-version-min=$(MACOS_MIN)) -framework CoreImage -framework ImageIO -framework MetalFX

# ---- no Vulkan at all: the framework's loader bridge (runtime/vulkan.c) is left out; every vulkan-1.dll entry is
# src/render's (a native, or a trap that logs the command and its call site) ----
FW_RT_C := $(filter-out vulkan.c,$(FW_RT_C))
RT_OBJ  := $(filter-out $(BUILD)/fw/vulkan.o $(BUILD)/fw/vulkan_ios.o,$(RT_OBJ))
APP_FLAGS += --no-vulkan --min-macos $(MACOS_MIN)
# the job system's semaphores are src/job_sem.c's; the runtime's functions stay, renamed, for every other handle
$(BUILD)/fw/handles.o: CFLAGS += $(foreach f,CreateSemaphoreA ReleaseSemaphore WaitForSingleObject CloseHandle,-DI_kernel32_dll_$(f)=fw_kernel32_$(f))

# everything the game unpacks goes through src/unpack_meter.c
$(BUILD)/gen_oo2core_9_win64/tables.o: GEN_CFLAGS += -DI_oo2core_9_win64_dll_OodleLZ_Decompress=fw_oo2core_OodleLZ_Decompress

# ---- the native Metal renderer (src/render): Objective-C and C, one static library ----
RENDER_SRC = $(wildcard src/render/*.m) $(wildcard src/render/*.c)
RENDER_OBJ = $(patsubst %,$(BUILD)/render/%.o,$(notdir $(RENDER_SRC)))
RENDER_HDR = $(wildcard src/render/*.h) $(FW_HDR)
RENDER_CFLAGS = $(CFLAGS) -O2 -Isrc/render -Wall -Wno-unused-function -Wno-unused-variable \
                -Wno-unused-but-set-variable -Werror=implicit-function-declaration
$(BUILD)/render/%.m.o: src/render/%.m $(RENDER_HDR)
	@mkdir -p $(dir $@)
	$(CC) $(RENDER_CFLAGS) -fobjc-arc -c $< -o $@
$(BUILD)/render/%.c.o: src/render/%.c $(RENDER_HDR)
	@mkdir -p $(dir $@)
	$(CC) $(RENDER_CFLAGS) -c $< -o $@
$(BUILD)/librender.a: $(RENDER_OBJ)
	rm -f $@; ar rcs $@ $^
render: $(BUILD)/librender.a
.PHONY: render

# ---- shaders: the game's SPIR-V (a capture run: RT_RN_SHADER_CAPTURE=<folder>) -> MSL through SPIRV-Cross ->
# build/shaders/doom.metallib + manifest.txt (tools/shaders.py, from DOOM-The-Dark-Ages-Recomp). The app also carries
# the tools and SPIRV-Cross, for a shader the engine creates that the library does not have (rn_pipeline.m,
# rn_shader_late).
# PLATFORM=ios: SPIRV_DIR is the spirv folder copied from the phone (src/render/rn_ios.m), LATE_DIR its shaders-late
SPIRV_DIR ?= $(if $(PLATFORM_IS_IOS),ios/spirv,$(HOME)/Library/Caches/IndianaJonesTGC-recomp/spirv)
LATE_DIR ?= ios/shaders-late
SPIRV_CROSS ?= $(or $(shell command -v spirv-cross),$(lastword $(sort $(wildcard $(HOME)/VulkanSDK/*/macOS/bin/spirv-cross))))
shaders:
	@ls "$(SPIRV_DIR)"/*.spv >/dev/null 2>&1 || { echo "error: no .spv files in $(SPIRV_DIR)" >&2; exit 1; }
	python3 -I tools/shaders.py "$(SPIRV_DIR)" "$(BUILD)/shaders" --spirv-cross "$(SPIRV_CROSS)" $(if $(PLATFORM_IS_IOS),--ios)
	$(if $(PLATFORM_IS_IOS),python3 -I tools/archive.py "$(BUILD)/shaders")
	$(if $(PLATFORM_IS_IOS),python3 -I tools/rays.py "$(BUILD)/shaders")
	$(if $(PLATFORM_IS_IOS),python3 -I tools/norays.py "$(BUILD)/shaders")
# the shaders a phone met that its library lacks: each gets a .metal and a .manifest, to copy back into shaders-late
shaders-late:
	@for f in "$(LATE_DIR)"/*.spv; do python3 -I tools/shaders.py --one "$$f" "$(LATE_DIR)" --spirv-cross "$(SPIRV_CROSS)" || exit 1; done
.PHONY: shaders shaders-late
$(BUILD)/shadertools: tools/shaders.py tools/rt_shaders.py tools/rt_glue.py tools/minmax_samplers.txt
	mkdir -p $@ && cp tools/shaders.py tools/rt_shaders.py tools/rt_glue.py tools/minmax_samplers.txt $@/
	$(if $(SPIRV_CROSS),cp -f "$(SPIRV_CROSS)" $@/spirv-cross.new && mv -f $@/spirv-cross.new $@/spirv-cross)
ifeq ($(PLATFORM_IS_IOS),1)
# (an app on a phone can't run the tools; its on-screen controls hide while a controller is connected)
IOS_TOUCH_CONTROLS = 1
LDFLAGS += -framework CoreMotion
# our own on-screen controls, and the framework's gamepad code with them as player 1 (rules by name win over the
# framework's pattern rules, so the framework stays as it is)
IOS_PAD_CFLAGS = $(CFLAGS) -Wall -fobjc-arc
$(BUILD)/host/touch_controls.o: src/ios/touch_controls.m src/ios/touch_pad.h src/ios/adventure_look.h
	@mkdir -p $(dir $@)
	$(CC) $(IOS_PAD_CFLAGS) -c $< -o $@
$(BUILD)/fw/gamepad.o: src/ios/gamepad.m src/ios/touch_pad.h src/ios/pad_packet.h $(FW)/win64/runtime/gamepad.m
	@mkdir -p $(dir $@)
	$(CC) $(IOS_PAD_CFLAGS) -c $< -o $@
$(BUILD)/fw/display.o: src/ios/display.c src/ios/screen_sizes.h $(FW)/win64/runtime/display.c
	@mkdir -p $(dir $@)
	$(CC) $(CFLAGS) -c $< -o $@
$(BUILD)/game/src/galaxy_steam.o $(BUILD)/host/touch_controls.o: src/ios/screen_sizes.h
IOS_ENTITLEMENTS = ios/app/TheGreatCircle.entitlements
else
app: $(BUILD)/shadertools
endif
APP_FLAGS += --resource $(BUILD)/shadertools
# the converted library, once `make shaders` has made it
ifneq ($(wildcard $(BUILD)/shaders/doom.metallib),)
APP_FLAGS += --resource $(BUILD)/shaders/doom.metallib --resource $(BUILD)/shaders/manifest.txt
IOS_APP_FLAGS += --resource $(BUILD)/shaders/doom.metallib --resource $(BUILD)/shaders/manifest.txt
endif
# (tools/archive.py: compiled for the iPhone's GPU)
ifneq ($(wildcard $(BUILD)/shaders/archive-g18p.metallib),)
IOS_APP_FLAGS += --resource $(BUILD)/shaders/archive-g18p.metallib
endif
# (tools/rays.py: the ray tracing kernel in pieces the phone compiles)
ifneq ($(wildcard $(BUILD)/shaders/rays.metallib),)
IOS_APP_FLAGS += --resource $(BUILD)/shaders/rays.metallib
endif
# (tools/norays.py: the surfaces for while RAYS is off)
ifneq ($(wildcard $(BUILD)/shaders/norays.metallib),)
IOS_APP_FLAGS += --resource $(BUILD)/shaders/norays.metallib
endif

# every Vulkan command the exe and NRI.dll can call (src/render/rn_vk_names.h): the traps are generated from it
GAME_DIR = $(shell dirname "$$(readlink $(GAME_EXE))")
VK_NAME_IMAGES = $(GAME_EXE) "$(GAME_DIR)/NRI.dll"
vk-names: $(GAME_EXE)
	python3 -I tools/vk_names.py src/render/rn_vk_names.h $(FW)/third_party/vulkan/include $(VK_NAME_IMAGES)
.PHONY: vk-names

# Translating another build with these addresses would replace the wrong instructions: refuse it.
gen: check-exe
check-exe:
	@sha=$$(shasum -a 256 "$(GAME_EXE)" 2>/dev/null | cut -d' ' -f1); [ "$$sha" = $(SHA_GOG) ] || { echo "error: $(GAME_EXE) is not the supported GOG release (SHA-256 $$sha)" >&2; exit 1; }
.PHONY: check-exe

build: $(BUILD)/boot
package: app
# PLATFORM=ios: the app as an .ipa, to be signed with your own tool
ipa: app
	bash ios/scripts/package-ipa.sh "$(BUILD)/$(APP_NAME).ipa" "$(BUILD)/$(APP_FILE).app"
.PHONY: build package ipa

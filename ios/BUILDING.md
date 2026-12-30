# Building Great Circle Recomp for iPhone (experimental)

You build the game from your own copy of Indiana Jones and the Great Circle (Windows, Steam or GOG). No game files are in this repository, and the
app you build contains code and shaders derived from your copy: keep it to yourself.

The steps follow the DOOM (2016) and Wolfenstein iOS ports. What is new: the game renders with the repository's native Metal
renderer (no Vulkan driver on the phone), so its shaders are converted on the Mac from a **capture build** that runs once on the
phone (steps 5 and 6). See [README.md](README.md) for how it fits together and what to expect.

## What you need
- A Mac with Xcode 26 (an Intel Mac works: nothing here runs the game on the Mac) and an Apple ID in Xcode > Settings > Accounts.
- An iPhone on iOS 26 or later with Developer Mode on, ideally with 12 GB of memory or more (see README, "Memory").
- From your Steam or GOG install of Indiana Jones and the Great Circle: `TheGreatCircle.exe`, `oo2core_9_win64.dll`, `bink2w64.dll`,
  `PartyWin.dll` on the Mac; the whole game folder (well over 50 GB) goes to the phone from any computer (step 7).
- Python 3, `xcodegen`, and SPIRV-Cross (`spirv-cross`, from the Vulkan SDK, Homebrew or MacPorts).
- About 15 GB free on the Mac.

## 1. Get the code
```bash
git clone --recursive https://github.com/NightSightProductions/GreatCircle-Recomp.git GreatCircle-Recomp
cd GreatCircle-Recomp
git checkout -b ios-port && git am <path>/greatcircle-ios-port.patch    # until the iOS port is on a branch
python3 -m venv .venv && .venv/bin/python -m pip install "capstone==5.0.6" "lief==0.16.6"   # the translator's modules (as scripts/build.sh)
```

## 2. Your game files
```bash
ln -sf ~/Downloads/TheGreatCircle.exe orig.exe
ln -sf ~/Downloads/oo2core_9_win64.dll orig_oodle.dll
ln -sf ~/Downloads/bink2w64.dll orig_bink.dll
ln -sf ~/Downloads/PartyWin.dll orig_party.dll
make check-exe          # must say "steam release" or "gog release"
```

## 3. Translate (the same as for macOS; long on a small Mac)
```bash
make gen gen-dll gen-bink gen-party
```
(`scripts/build.sh` does more, including running the game on the Mac, and refuses non-Apple-Silicon Macs; it isn't needed here.)

## 4. Signing
Set `DEVELOPMENT_TEAM` and `PRODUCT_BUNDLE_IDENTIFIER` in `ios/app/project.yml`, or later in Xcode's Signing & Capabilities tab.
Don't commit them.

## 5. The capture build
```bash
make -f ios/Makefile libs -j8        # says "no shaders yet: this is the capture build"
cd ios/app && xcodegen generate && cd ../..
xcodebuild -project ios/app/TheGreatCircle.xcodeproj -scheme TheGreatCircle -configuration Debug -destination 'generic/platform=iOS' -allowProvisioningUpdates build
```
Use **Debug** (or keep `DEAD_CODE_STRIPPING = NO`): a dead-stripped build drops functions the game finds at run time.

Install it, copy the game data (step 7), and open it. It says it is collecting shaders: tap Start. The screen stays black while the
engine creates its shaders, then the app closes by itself (up to a few minutes). The log says `capture:` lines with the count.

## 6. Shaders, then the playable build
Copy the app's `spirv` folder (Finder > iPhone > Files > Indiana Jones and the Great Circle > spirv) to `ios/spirv` in the repository, then:
```bash
make -f ios/Makefile shaders SPIRV_CROSS=$(which spirv-cross)     # ios/build/shaders/greatcircle.metallib + manifest.txt
make -f ios/Makefile libs -j8                                     # now says "playable build"
cd ios/app && xcodegen generate && cd ../..                       # picks up ios/build/shaders
xcodebuild ... (as in step 5)
```
Install over the capture build (the game data stays).

Shaders the engine only makes later (e.g. on entering a level) are not in the capture. The game then logs
`shaders: <hash> ... saved to Documents/shaders-late/<hash>.spv` and draws without that pass. Copy those `.spv` files to
`ios/shaders-late`, run `make -f ios/Makefile shaders-late`, and copy the `.metal` and `.manifest` files it makes back into the phone's
`shaders-late` folder: the app compiles them at the next launch (no rebuild). Or capture again (Settings > Indiana Jones and the Great Circle >
"Collect shaders again") after playing further.

## 7. Game data on the phone
Open the app once (it creates its folder). Copy the **contents** of your Indiana Jones and the Great Circle folder (`base`, the DLLs, ...) into the app's
**TheGreatCircle** folder: Finder > iPhone > Files > Indiana Jones and the Great Circle (macOS), the Apple Devices app > Files (Windows), or the Files app.
The phone needs the whole folder; the `.exe` there isn't used (the app carries the one the build translated).

Steam saves: the app keeps Steam Cloud files in its `SteamCloud` folder, the same layout as
`Steam\userdata\<your id>\<app id>\remote` on a PC (the GOG release keeps them under GOG Galaxy instead): copy that folder's contents there to continue a PC campaign (back it up first).

## 8. DUO and newer iPhones
If the phone runs the app in a small compatibility window ("not optimized for ..."), the SDK the app was built with predates the
phone: stamp a newer SDK version into the main binary as done for the DOOM and Wolfenstein IPAs, then re-sign.

## 9. Logs
`Documents/GreatCircle-recomp.log` (previous runs `.prev.log`, `.prev2.log`, `.prev3.log`). Useful lines: `[boot]`, `[app]`
(lifecycle), `[gpu]` (pause/resume), `[perf]` and `[vm]` / `[vmtags]` (memory: `footprint=`, `avail=`), renderer lines (`swap chain:`,
`shaders:`, `pipeline:`), `[steam] iOS:` (saves).
```bash
xcrun devicectl device copy from --device <UDID> --domain-type appDataContainer --domain-identifier <bundle id> \
  --source Documents/GreatCircle-recomp.log --destination ./greatcircle.log
```
About 1 launch in 3 may say "Couldn't reserve memory" (as in the DOOM port): quit and reopen.

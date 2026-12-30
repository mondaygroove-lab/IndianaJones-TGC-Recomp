# Indiana Jones and the Great Circle: GOG release, towards iPhone

A static recompilation of the GOG release to native arm64 on
[Recomp-Framework](https://github.com/NightSightProductions/Recomp-Framework), with a native Metal renderer. It is
yoshisuga's Mac port, [IndianaJones-TGC-Recomp](https://github.com/yoshisuga/IndianaJones-TGC-Recomp) (commit
de9b3aa, and the memory leak fixes of eb0c73f; Steam build 23432849), moved to the GOG exe and reused with the author's permission. Nothing from the game is
stored here: the app is built from your own copy.

**Status: plays on iPhone, work in progress.** Run on an iPhone Air and an iPhone Duo. About 30 fps while the phone is
cool (34 ms a frame at 1890x1330, global illumination Low, ray tracing off); once it is warm iOS moves the game off the
fast cores and it drops to about 16-20 fps. Some textures load late. The Mac build of this branch has not been run.
The iPhone build uses the framework's own iOS
support (`framework/docs/ios.md`) and this renderer (`src/render/rn_ios.m`). `ios/runtime`, `ios/app` and `ios/Makefile` are
still DOOM Eternal's iPhone layer (gyro, settings, TV output, its own touch controls) and are not part of that build.

## What differs from the Steam port

| | |
|---|---|
| `patches_gog.txt`, `not_functions_gog.txt` | The same patches at the GOG exe's addresses |
| `Makefile`, `src/game.c`, `scripts/build.sh` | The GOG exe, checked by SHA-256; no SteamStub step; Steam layer offline, saves in a local folder |
| `src/galaxy_steam.c`, `src/galaxy.c` | The GOG exe's `GalaxySteamWrapper64.dll` and `Galaxy64.dll` imports |
| `framework/` | yoshisuga's framework branch `win64/not-functions-list`, which the port needs |

## Build (Mac)

```
git submodule update --init
bash scripts/build.sh "/path/to/the GOG game folder"
```

The folder must hold `TheGreatCircle.exe` and its DLLs (`oo2core_9_win64.dll`, `bink2w64.dll` and `NRD.dll` are
translated too). The script needs an Apple Silicon Mac. On an Intel Mac, `make gen` translates; the app can't run there.

## Build (iPhone)

`orig.exe` must link to `TheGreatCircle.exe` in the full game folder (the three DLLs beside it are translated too), and
`.venv` needs `capstone==5.0.6` and `lief==0.16.6`. An Intel Mac with Xcode can do all of this.

```
make gen PYTHON=.venv/bin/python
make -j6 ipa PLATFORM=ios PYTHON=.venv/bin/python
```

The `.ipa` is unsigned. Sign it with the entitlements in `ios/app/TheGreatCircle.entitlements` (increased memory limit, extended virtual
addressing): an unsigned app cannot carry them itself.

1. The first `.ipa` has no shaders and only collects them. Sign and install it, copy the game folder into the app's folder
   (Files app or Finder) and open it. It draws nothing, says when it is done, and closes. The shaders are in its `spirv`
   folder, the log in `logs`.
2. Copy that `spirv` folder to `ios/spirv`, run `make shaders PLATFORM=ios`, then the `make ipa` line again. That `.ipa` is
   the one that plays.
3. Shaders met later are saved in the app's `shaders-late` folder. Copy it to `ios/shaders-late`, run
   `make shaders-late PLATFORM=ios`, and copy the `.metal` and `.manifest` files back.

## Notes

`docs/PORTING.md` holds the findings about the GOG exe. Its order of work was written before the Mac port was found.

# iOS Simulator builds in Jenkins

[FP_iOS_Simulator](http://10.4.2.6:8080/view/FP_iOS/job/FP_iOS_Simulator/) builds 29 simulator packages from 12 existing Git checkouts. It runs daily at **12:00 noon and 18:00 China Standard Time**. Each successful package is published to [SimulatorBuilds](smb://10.4.0.16/AIShareDataPub/SimulatorBuilds) as soon as it is ready.

## Run all apps or a subset

Open [Build with Parameters](http://10.4.2.6:8080/view/FP_iOS/job/FP_iOS_Simulator/build?delay=0sec). Keep the default `BUILD_PLAN` for a full run. For a partial build, keep only the requested apps and schemes. Use one line per checkout and preserve case and spaces. For example, this builds two FP regions, one PB region and EasyTiles.

```text
FP=fpus,fpuk
PB=WrendaCA
PT=easytiles
```

The default plan is also the list of supported schemes.

```text
FC=FreePrints Cards Release
Ink=Ink Release
GC=fpus
PA=paus
STI=SimplyToImpress
PT=fpus,easytiles
FPG=FPGifts
PC=PersonalCreations
GA=Gifts
PG=Postagram Release
FP=fpus,fpuk,fpca,fpde,fpes,fpfr,fpie,fpit,fpnl
PB=WrendaUS,WrendaUK,WrendaCA,WrendaDE,WrendaES,WrendaFR,WrendaIE,WrendaIT,WrendaNL
```

GA and PG each use one release scheme for all regions. The shared projects also contain other apps, extensions and a Postagram beta scheme.

## Job configuration

- [Configure the freestyle job](http://10.4.2.6:8080/view/FP_iOS/job/FP_iOS_Simulator/configure) using [config.xml](config.xml) as the reference. The job uses no Jenkins SCM checkout and allows one run at a time.
- The CI workspace is `/Volumes/ExDisk/Jenkins-workspace/FP_iOS_Simulator`. Put [build_simulator.py](build_simulator.py) at its root beside the twelve checkout directories. The CI account needs Git access, Git LFS, Xcode at `/Applications/Xcode.app`, Python 3, and write access to the mounted share.
- **Build periodically** uses the following two lines. Manual builds do not change this schedule.

```text
TZ=Asia/Shanghai
0 12,18 * * *
```

### Branches and SDK pins

Paths are relative to each checkout. Each run fetches the latest commit on the configured branch. New release branches require a profile update.

| Directory | Release branch | Xcode project | Submodule path → branch |
|---|---|---|---|
| FP | FP_4.53 | FreePrints/FullBellyIntl.xcodeproj | FreePrints/MyDealsSDK → MD_4.23.0 |
| PB | PB_3.22.0 | PhotoBooks/Wrenda.xcodeproj | PhotoBooks/MyDealsSDK → MD_4.22.2, PhotoBooks/PBSubmodule → MPB_3.22.0 |
| PT | PT_7.68 | PhotoTiles/FPTiles.xcodeproj | PhotoTiles/MyDealsSDK → MD_4.21.4 |
| GC | GC_1.16.0 | Calendar/FullBellyIntl.xcodeproj | Calendar/MyDealsSDK → MD_4.22.6 |
| PA | PA_2.14 | PhotoArts/PhotoArts.xcodeproj | PhotoArts/MyDealsSDK → MD_4.22.3 |
| GA | release/5.11_gift | Synergy.xcodeproj | GiftsEverywhereSDK → FG_8.15.12, MyDealsSDK → MD_4.23.12 |
| FC, Ink, PG | 70.20_cards | Synergy.xcodeproj | GiftsEverywhereSDK → FG_8.15.16, MyDealsSDK → MD_4.22.16 |
| FPG | release/72.26_gifts | Synergy.xcodeproj | GiftsEverywhereSDK → FG_8.15.8, MyDealsSDK → MD_4.23.8 |
| PC | release/10.26_pc | Synergy.xcodeproj | GiftsEverywhereSDK → FG_8.16.10, MyDealsSDK → MD_4.23.10 |
| STI | release/1.24_sti | Synergy.xcodeproj | GiftsEverywhereSDK → FG_8.15.14, MyDealsSDK → MD_4.23.14 |

## How the scripts work

1. The **Execute shell** command in `config.xml` validates the plan, checks for tracked changes, checks out the configured remote tip in detached HEAD mode, updates submodules, and pulls LFS files. The job reuses `$WORKSPACE/<app>`.
2. `build_simulator.py` verifies the app revision, shared schemes and every submodule. If an SDK branch tip differs from the app's pin, Jenkins logs a `WARNING` with both commits and builds with the pinned commit. A missing submodule or a checkout at the wrong commit still stops that app.
3. Xcode builds Debug for the generic iOS Simulator using the Mac's native architecture, default simulator signing and pinned Swift packages. The job retries a missing nested H3 checkout only after checking its pinned revision. It does not boot a simulator.
4. The helper checks the simulator product and executable, applies the build-number rules below, and packages the app with `ditto`. A single uploader publishes completed ZIPs while the next scheme builds.

After build-number edits, the helper re-signs extensions first and the app last with an ad hoc signature. Before packaging each scheme it verifies the signatures and checks the launcher's embedded application identifier, app Keychain group and shared `com.planetart.common` group. FreePrints Gifts also requires the UK group. Look for `OK simulator signing and Keychain entitlements` in the console. A failed check leaves that scheme's previous SMB package in place.

### Build numbers

For a release checkout, let `N` be `git rev-list --count HEAD` in the main app repository. The helper computes the number once per checkout. A shallow CI checkout or a nonpositive result stops that app. Jenkins run numbers are independent.

| Checkout | CFBundleVersion | Release reference |
|---|---|---|
| FP | N − 5200 | FreePrints/fastlane/Fastfile |
| PB | N − 14200 | PhotoBooks/fastlane/Fastfile |
| PT and EasyTiles | N − 24000 | PhotoTiles/fastlane/Fastfile |
| GC | N − 5200 | Calendar/fastlane/Fastfile |
| PA | N | PhotoArts/fastlane/Fastfile |
| FC, Ink, FPG, PC, STI, GA, PG | Keep the checked-in target values | Fastools 0.2.4 release lanes increment targets, commit and push. Simulator builds skip those release actions. |

For the count-based apps, the helper sets and reads back `CFBundleVersion` in the built app and its `PlugIns/*.appex` bundles before ZIP creation. The source plists and marketing version stay unchanged. Compare builds at the same commit. For example, [PB release #4](http://10.4.2.6:8080/view/PB_iOS/job/PB_3.22/4/) used 44,839 commits and produced 30,639. [FP 4.53](http://10.4.2.8:8080/view/FP_iOS/job/FP_4.53/) at `a7085674bb` used 52,022 commits and produced 46,822.

## Publishing, retention and recovery

- The uploader checks that `/Volumes/AIShareDataPub` is mounted from `10.4.0.16` over SMB. The destination directory `SimulatorBuilds` must already exist.
- Each app or region has a stable filename such as `FPUS-Simulator-arm64.zip`, `PBCA-Simulator-arm64.zip`, or `ET-Simulator-arm64.zip`. The uploader checks ZIP integrity and platform, verifies the temporary SMB copy by SHA-256, then replaces the package and its index in sequence.
- If SMB reports a busy ZIP or index, the uploader retries that rename every 10 seconds for up to two minutes. Close previews and extract a local copy to avoid holding the shared ZIP open.
- The share's `versions.json` records the app, scheme, branch, commit, version, build, bundle ID and SHA-256 per filename. Any local copy is a snapshot. Partial runs preserve other entries. An interrupted update between the two replacements can leave a mismatch. Rerun the affected scheme to repair it.
- Jenkins clears old workspace ZIPs at run start, DerivedData after each scheme, and SourcePackages after each app. It archives `build/simulator/*.app.zip` for successful jobs only and keeps up to five builds for five days with one artifact set. Local `build/` is ignored, disposable output. Keep the CI checkouts and helper outside that folder.
- Look for `FAILED checkout`, `FAILED build`, or `FAILED publish` in the console. Check tracked changes, full Git history, SDK pins, Xcode or the SMB mount as appropriate. Successful uploads can remain on SMB even if a later scheme fails. Retry only failed schemes.

## Updating the job

A device-only Codex automation, **Refresh iOS simulator releases and SDK mappings**, runs daily at 10:30 and 16:30 Shanghai time. It checks the release jobs on [CI 6](http://10.4.2.6:8080/) and [CI 8](http://10.4.2.8:8080/), Git branch tips, [MyDealsSDK mappings](https://planetart.atlassian.net/wiki/spaces/MAPPS/pages/1348698530/iOS+MydealsSDK+Branch+mapping) and [Gift SDK mappings](https://planetart.atlassian.net/wiki/spaces/MAPPS/pages/1813610638/iOS+Gift+SDK+Mapping). The Mac needs network access and signed-in sessions. The automation updates verified profiles in Jenkins, `config.xml` and this table. It defers changes when Jenkins is busy and flags ambiguous mappings. Jenkins schedules the builds independently.

Update the profiles, default plan and supported schemes together in `config.xml`. Check the release Fastfile before changing `BUILD_OFFSETS`. With the job idle, copy the verified helper into the CI workspace and apply the corresponding Jenkins settings and shell command. Editing local files alone does not deploy them. Run a subset, compare the console count with the packaged plists and SMB index, then confirm the saved default plan and timer.

To check an FP US package on a Mac with the share mounted, run the following commands and compare the outputs with its entry in `versions.json`.

```sh
cd /Volumes/AIShareDataPub/SimulatorBuilds
shasum -a 256 FPUS-Simulator-arm64.zip
unzip -p FPUS-Simulator-arm64.zip '*.app/Info.plist' | plutil -extract CFBundleVersion raw -o - -
```

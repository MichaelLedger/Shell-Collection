# iOS Simulator builds in Jenkins

[FP_iOS_Simulator](http://10.4.2.6:8080/view/FP_iOS/job/FP_iOS_Simulator/) checks **26 schemes from 10 Git checkouts** once daily between **00:00 and 00:59 Shanghai time**. Jenkins selects a stable minute based on the job name (currently **00:36**). It rebuilds changed or missing packages, publishes extracted `.app` bundles to [SimulatorBuilds](smb://10.4.0.16/AIShareDataPub/SimulatorBuilds) and updates the shared index once at the end.

## Run the default plan or a subset

Open [Build with Parameters](http://10.4.2.6:8080/view/FP_iOS/job/FP_iOS_Simulator/build?delay=0sec). Keep the default `BUILD_PLAN` to run the scheduled selection. For a partial build, keep only the requested apps and schemes. Use one line per checkout and preserve case and spaces. For example, this builds two FP regions, one PB region and PhotoTiles.

```text
FP=fpus,fpuk
PB=WrendaCA
PT=fpus
```

Jenkins processes the plan from top to bottom. The default puts frequently updated apps first. Manual runs follow the order you enter. All regions of each checkout stay together.

The release and SDK refresh task recalculates the default order from `~/Documents/Corporation/PlanetArt Mobile Master Roadmap.xlsx` on every run, even when branches and pins stay the same. It uses the latest calendar year with released iOS builds through today. It counts each iOS build number once per app across regions, maps FPA to PA, and combines PT and EasyTiles. Higher counts go first. Ties keep their current Jenkins order. If the roadmap is missing, outdated or unclear, the task keeps the existing order and continues checking branches and SDK mappings.

### Default BUILD_PLAN

```text
FP=fpus,fpuk,fpca,fpde,fpes,fpfr,fpie,fpit,fpnl
PB=WrendaUS,WrendaUK,WrendaCA,WrendaDE,WrendaES,WrendaFR,WrendaIE,WrendaIT,WrendaNL
PC=PersonalCreations
FC=FreePrints Cards Release
PT=fpus
FPG=FPGifts
STI=SimplyToImpress
PA=paus
Ink=Ink Release
GA=Gifts
```

### Sunset apps available for manual builds

Jenkins supports 29 schemes across 12 checkouts. The daily refresh keeps these three sunset apps out of the default plan while retaining their SDK checks and SMB index entries.

| Sunset app | Code | Manual BUILD_PLAN line |
|---|---|---|
| Postagram | PG | `PG=Postagram Release` |
| EasyTiles | ET | `PT=easytiles` |
| PhotoCalendars | CD | `GC=fpus` |

PhotoTiles stays in the default plan. To build it alongside EasyTiles, replace `PT=fpus` with `PT=fpus,easytiles`. Jenkins rejects duplicate checkout lines.

GA and PG each use one release scheme for all regions. The shared projects also contain other apps, extensions and a Postagram beta scheme.

## Job configuration

- [Configure the freestyle job](http://10.4.2.6:8080/view/FP_iOS/job/FP_iOS_Simulator/configure) using [config.xml](config.xml) as the reference. The job uses no Jenkins SCM checkout and allows one run at a time.
- The CI workspace is `/Volumes/ExDisk/Jenkins-workspace/FP_iOS_Simulator`. Put [build_simulator.py](build_simulator.py) and [publish_bundle.py](publish_bundle.py) at its root beside the twelve checkout directories. The CI account needs Git access, Git LFS, Xcode at `/Applications/Xcode.app`, Python 3, and write access to the mounted share.
- **Build periodically** uses the following two lines. Manual builds do not change this schedule.

```text
TZ=Asia/Shanghai
H 0 * * *
```

### Branches and SDK pins

Paths are relative to each checkout. Each run fetches the latest commit on the configured branch. New release branches require a profile update.

| Directory | Release branch | Xcode project | Submodule path → branch |
|---|---|---|---|
| FP | FP_4.53 | FreePrints/FullBellyIntl.xcodeproj | FreePrints/MyDealsSDK → MD_4.23.0 |
| PB | PB_3.23.0 | PhotoBooks/Wrenda.xcodeproj | PhotoBooks/MyDealsSDK → MD_4.23.2, PhotoBooks/PBSubmodule → MPB_3.23.0 |
| PT | PT_7.69 | PhotoTiles/FPTiles.xcodeproj | PhotoTiles/MyDealsSDK → MD_4.23.4 |
| GC | GC_1.16.0 | Calendar/FullBellyIntl.xcodeproj | Calendar/MyDealsSDK → MD_4.22.6 |
| PA | PA_2.15 | PhotoArts/PhotoArts.xcodeproj | PhotoArts/MyDealsSDK → MD_4.22.3 |
| GA | release/5.11_gift | Synergy.xcodeproj | GiftsEverywhereSDK → FG_8.15.12, MyDealsSDK → MD_4.23.12 |
| FC, Ink, PG | 70.20_cards | Synergy.xcodeproj | GiftsEverywhereSDK → FG_8.15.16, MyDealsSDK → MD_4.22.16 |
| FPG | release/72.27_gifts | Synergy.xcodeproj | GiftsEverywhereSDK → FG_8.16.8, MyDealsSDK → MD_4.25.8 |
| PC | release/10.26_pc | Synergy.xcodeproj | GiftsEverywhereSDK → FG_8.16.10, MyDealsSDK → MD_4.23.10 |
| STI | release/1.24_sti | Synergy.xcodeproj | GiftsEverywhereSDK → FG_8.15.14, MyDealsSDK → MD_4.23.14 |

## How the scripts work

1. The **Execute shell** command in `config.xml` validates the plan, checks for tracked changes, checks out the configured remote tip in detached HEAD mode, updates submodules, and pulls LFS files. The job reuses `$WORKSPACE/<app>`.
2. `build_simulator.py` verifies the app revision, shared schemes and every submodule. If an SDK branch tip differs from the app's pin, Jenkins logs a `WARNING` with both commits and builds with the pinned commit. A missing submodule or a checkout at the wrong commit still stops that app.
3. Before starting Xcode, Jenkins compares the published record in `versions.json`, including version and build number, with the cached fingerprint in `build/simulator-inputs.json`. For commit-count apps it also checks the calculated build number. If the inputs match, Jenkins checks that the SMB `.app` is a real directory and its registered ZIP is a regular file of the recorded size. A match logs `Skipping` and avoids reading the contents, compiling, packaging and uploading. A missing cache, directory or ZIP triggers a rebuild.
   This check trusts the index and cannot detect damage inside an existing directory. New uploads and local installs still verify the full contents. To force a repair, remove the affected filename's entry from the CI fingerprint cache while Jenkins is idle and rerun that scheme.
4. The cache binds each verified index entry to the release profile, calculated build number, Xcode version, architecture and helper contents. The Git commit covers the source, pinned submodules and tracked Swift package lockfile. A new commit can invalidate every selected region of that app. A moving SDK tip alone does not invalidate the cache.
5. Xcode builds Debug for the generic iOS Simulator using the Mac's native architecture, default simulator signing and pinned Swift packages. The job retries a missing nested H3 checkout only after checking its pinned revision. It does not boot a simulator.
6. Xcode produces a `.app` bundle. The helper checks the product and executable, applies the build-number rules below, verifies signing and creates the ZIP with `ditto`. Jenkins keeps ZIPs as local build artifacts. A single uploader copies each ZIP to `SimulatorBuilds/.upload-*/package.zip` while the next scheme builds.
7. The CI Mac reads the uploaded ZIP back once, verifies its SHA-256 against the original and extracts those verified bytes into the same staging directory on SMB. The Mac uses a temporary local file for the verified readback and closes it after extraction. This adds a ZIP upload and readback to the extracted file transfers. No service runs on the SMB server.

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
- Look for `SMB detected` at startup. If the mount check fails, `FAILED SMB` shows the expected and detected paths or the number of SMB volumes with no match. The job omits login details and reports directory errors separately. It never remounts the share.
- The share uses stable names such as `FPUS-Simulator-arm64.app`, `PBCA-Simulator-arm64.app` and `ET-Simulator-arm64.app`. Only the outer directory is renamed. The executable, bundle ID and signed contents retain their original names and values. Copy the app to your Mac before installing it in Simulator. No extraction is necessary.
- Keep [install.py](install.py) beside `versions.json` on the share. Run `python3 install.py` to list the package codes. With one simulator booted, `python3 install.py fpus pbus` copies both bundles to local temporary storage, validates their hashes and bundle IDs, installs them and cleans up the local copies. Use `--device UDID` to choose a simulator.
- The uploader checks the staged bundle against the archive contents and verifies signatures on the app and extensions. It renames the previous app to a hidden backup such as `.FPUS-Simulator-arm64.app.previous`, then moves the staged app into place. The app may briefly be absent between renames. If the move fails, the uploader attempts to restore the previous app.
- Jenkins moves the verified SMB ZIP into history before replacing the latest app. Only a successful replacement can register the ZIP in the shared index. The original CI ZIP remains available until the next run. A busy replacement keeps its previous index entry. The uploader retries pending work with each new package and every 10 seconds for up to 60 seconds after uploads finish. All pending apps share that final window.
- After all attempts, Jenkins saves the previous index, verified replacements and their original build fingerprints in `build/simulator-index-pending.json` on the CI Mac. Only confirmed replacements enter `versions.json`. Failed, skipped and unselected schemes keep their entries. Identical index contents need no rewrite. A busy index rename retries every 10 seconds for up to 20 seconds. Neither retry window interrupts a blocked SMB operation.
- Jenkins reads back the published index and local cache before removing the pending file and clearing the corresponding backups. If either write fails, the next run first verifies the affected SMB bundles against their saved hashes and retries the unfinished work before clearing ZIPs or building. A changed bundle, lost record or conflicting index entry stops recovery and preserves the pending file and archives for inspection. For `Errno 16`, check for programs holding `versions.json` open on the CI Mac and other SMB clients. Close the file and retry the job. Keep the pending file until recovery succeeds.
- Cleanup processes up to four backups at once and retries deletion after 2 and 5 seconds. A persistent error logs a warning. On a later run without pending recovery, Jenkins checks for leftover backups of supported, indexed apps even if no build is needed. Only apps with leftover backups need an extra checksum comparison. A missing, linked or mismatched replacement leaves the backup intact. An unresolved backup alongside a live app blocks another replacement of that app until cleanup succeeds.
- Index keys are the published filenames, such as `FPUS-Simulator-arm64.app`. The `app` field records the original filename, such as `FreePrints.app`. The `checkout` field identifies the source directory, such as `FP`. The `sha256` field hashes the compact JSON array of sorted pairs of NFC-normalized relative file paths and file SHA-256 values. Finder's `.DS_Store` and AppleDouble `._*` files are ignored. During a run, a newly published app can temporarily have an older index entry. Wait for `Saved versions.json` before comparing hashes.
- Jenkins clears old workspace ZIPs at run start, DerivedData after each scheme and SourcePackages after each app. Only newly built ZIPs are archived for successful jobs. An unchanged run can succeed with no artifacts. Jenkins retains up to five builds for five days with one artifact set. Preserve the small CI fingerprint file to avoid unnecessary rebuilds.
- Look for `FAILED checkout`, `FAILED build`, or `FAILED publish` in the console. Check tracked changes, full Git history, SDK pins, Xcode or the SMB mount as appropriate. Successful uploads can remain on SMB even if a later scheme fails. Retry only failed schemes.

## Simulator package API (1.0.0-draft)

The first run after migration rebuilds each selected scheme that lacks history. A manual plan can include all 29 schemes. History starts with the first successful publication for each region. Existing `.app` paths, the top-level index keys and the SMB installer continue to work.

The draft specifies downloads and disk filenames. Jenkins uses the existing SMB connection for uploads. This implementation stores each verified ZIP under `SimulatorBuilds/history/<app_name>/<version>/<app SHA-256>/<build>.app.zip`. The digest directory keeps a corrected package separate while readers still use the previous index. For example, the service presents `46830.app.zip` as `FPUS-Simulator-arm64-4.53.0-46830.zip`. Clients use the returned URL directly.

Each index entry keeps the latest app metadata and adds `app_name`, `code`, `package_type`, `filename`, `disk_filename`, `create_time`, `size_bytes`, `versions` and `retired`. The ZIP must be between 1 byte and 1 GiB and contain one signed simulator app with an arm64 executable. The size measures the ZIP. The SHA-256 covers the extracted app using the same rules as `install.py`.

Jenkins keeps the latest 20 distinct version and build pairs per regional app name, newest publication first. For the current pair, a changed app SHA-256 refreshes `create_time` in both the latest record and the first history row after a successful replacement. An identical upload preserves the time. Neither case adds a duplicate history row. Jenkins rejects promotion of a previous pair still in history. After verifying the index and fingerprint cache, Jenkins removes superseded ZIPs and those past the limit. Retired identifiers remain in the index for HTTP 410. Check `WARNING SMB history cleanup` if a lock leaves an unlisted ZIP behind.

For a pending replacement from the old publisher that reused the previous timestamp despite a changed hash, recovery accepts a manual correction to the replacement ZIP's SMB modification time in whole UTC seconds. Both timestamps must agree and all other fields must match the pending entry. Recovery still verifies the app and ZIP before saving the cache.

### Connecting the package service

[simulator_api.py](simulator_api.py) is a read-only WSGI adapter for the package service. Deploy it alongside `publish_bundle.py` on the service host with read access to the same share. The Jenkins job does not deploy this adapter. Instantiate `SimulatorAPI(root, "http://10.4.3.7:5002", catalog)` with the service host's path to `SimulatorBuilds` and a callable returning the existing simulator catalog entries, one per regional app. Keep the service's existing access controls and dispatch only the following requests to the adapter.

| Request | Behavior |
|---|---|
| `GET /api/simulators` | One latest entry per app. Legacy catalog entries remain visible during migration. |
| `POST /api/download-url` | One simulator app per request. Omit the selector or use `"version":"latest"` for the latest. Use `"limit":50` for up to 20 builds or `"version":"4.53.0(46830)"` for an exact match. |
| `GET /api/simulator-packages/{filename}` | Validate the registered ZIP, plist, executable and app digest, then stream the ZIP directly with its byte count. |

Keep batch, Android and physical-device requests on their existing handlers. Enable versioned queries once the required apps have a published ZIP. Missing and retired versions return 404 and 410 respectively. Neither falls back to the latest build. An unavailable index returns 503. Invalid selectors return 400 and a mismatched download returns 409.

For rollout verification, request `{"target":"simulator","app_names":["fp_us_ios"],"limit":50}`. Check that `results[0].versions[0]` equals `results[0].version`, that the returned URL downloads without redirects, and that the ZIP byte count and extracted app digest match the selected record.

## Updating the job

Each scheduled refresh first copies the published index from `/Volumes/AIShareDataPub/SimulatorBuilds/versions.json` to [versions.json](versions.json) when the contents differ. This one-way sync runs even when Jenkins is busy or release settings are unchanged. The task checks coverage for all configured schemes, replaces the local file atomically and verifies the copy. If the share is unavailable or the index is incomplete or changing, it retains the last good copy and retries at the next refresh. The local snapshot can lag between refreshes.

After verification, the task commits and pushes its changes to `origin/master` in `MichaelLedger/Shell-Collection`, including index-only updates. It limits commits to `versions.json`, `config.xml` and `README.md` in this directory. It skips empty commits, preserves unrelated edits and reports Git conflicts without force-pushing.

A device-only Codex automation, **Refresh iOS simulator releases and SDK mappings**, runs daily at 10:00 AM Shanghai time. It checks the release jobs on [CI 6](http://10.4.2.6:8080/) and [CI 8](http://10.4.2.8:8080/), Git branch tips, [MyDealsSDK mappings](https://planetart.atlassian.net/wiki/spaces/MAPPS/pages/1348698530/iOS+MydealsSDK+Branch+mapping) and [Gift SDK mappings](https://planetart.atlassian.net/wiki/spaces/MAPPS/pages/1813610638/iOS+Gift+SDK+Mapping). The Mac needs network access and signed-in sessions. The automation updates verified profiles in Jenkins, `config.xml` and this table. It defers changes when Jenkins is busy and flags ambiguous mappings. Jenkins schedules the builds independently.

Update the profiles, default plan and supported schemes together in `config.xml`. Check the release Fastfile before changing `BUILD_OFFSETS`. With the job idle, copy both verified Python helpers into the CI workspace and apply the corresponding Jenkins settings and shell command. Editing local files alone does not deploy them. Run a subset, compare the console count with the packaged plists and SMB index, then confirm the saved default plan and timer.

Run `python3 -B -m unittest -v test_incremental` to test the Jenkins script against temporary files and simulated locks without building apps or accessing SMB.

To compare the FP US app with the index from this directory, run the following with the share mounted.

```sh
python3 -B - <<'PY'
from pathlib import Path
import json
from publish_bundle import bundle_digest, verify_signature
share = Path("/Volumes/AIShareDataPub/SimulatorBuilds")
app = share / "FPUS-Simulator-arm64.app"
entry = json.loads((share / "versions.json").read_text())[app.name]
verify_signature(app)
assert bundle_digest(app) == entry["sha256"]
print(entry["version"], entry["build"])
PY
```

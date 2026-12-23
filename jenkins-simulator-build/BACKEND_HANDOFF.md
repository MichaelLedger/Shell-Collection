# iOS simulator downloads with version history

**Backend action required** — Update three routes on the [package service](http://10.4.3.7:5002/api/simulators) to follow `ios-simulator-builds.openapi.yaml` (1.0.0-draft). Start with FreePrints US (`fp_us_ios`, code `FPUS`).

**Highest priority** — An exact build request must never silently return the latest app. In the live check, both the published build `4.53.0(46909)` and the missing build `4.53.0(46907)` returned HTTP 200 with the same legacy URL. A client could install the wrong build.

## What Jenkins already publishes

[Jenkins #37](http://10.4.2.6:8080/view/FP_iOS/job/FP_iOS_Simulator/37/console) published FPUS 4.53.0 (46909). The ZIP on SMB matched the CI archive and passed integrity checks. Only FPUS had version history at the time of the check. The other 28 regional packages still used the legacy layout.

Use read-only access to `smb://10.4.0.16/AIShareDataPub/SimulatorBuilds/` on the service host. Jenkins owns uploads, retention and index updates. No upload endpoint is needed.

| Source | How to use it |
|---|---|
| `versions.json["FPUS-Simulator-arm64.app"]` | Match the regional catalog entry by `code` and `app_name`. Read the live SMB index for each lookup or invalidate the cache when Jenkins replaces it. |
| `record.versions` | Up to 20 published builds per region, newest first. The first entry is the latest build. Keep different builds of the same version separate. |
| `record.retired` | Previously published selectors such as `version(build)` that Jenkins has removed from history. |
| `history/<app_name>/<version>/<sha256>/<build>.app.zip` | Resolve the stored ZIP from the selected build's metadata. Only serve entries registered in the index. |

The storage path is the Jenkins implementation detail. Clients receive a public download URL. For `package_type: "app"`, `sha256` covers the extracted app contents and `size_bytes` measures the ZIP. See [publish_bundle.py](publish_bundle.py) for the exact digest algorithm.

## Changes to the three routes

### 1. GET `/api/simulators`

Keep one entry per regional app and retain the existing response envelope. The live catalog already reads the new data but puts the entire index record under `version`. For migrated apps, map the latest build as follows.

| Field | Observed FPUS value | Required FPUS value for #37 |
|---|---|---|
| `filename` | `FPUS-Simulator-arm64.zip` | `FPUS-Simulator-arm64-4.53.0-46909.zip` |
| `disk_filename` | `FPUS-Simulator-arm64.app` | `46909.app.zip` |
| `package_type` | `app` | `app` |
| `version` | Whole index record | Full Build object from `record.versions[0]` |

Set `file_exists` using the registered ZIP. Mark the app available only when it is enabled and the archive is present and valid. Keep history and retirement data out of the catalog response.

### 2. POST `/api/download-url`

Apply this contract to single-app simulator requests. Use the following body for the FPUS exact-build test.

```json
{"target":"simulator","app_names":["fp_us_ios"],"version":"4.53.0(46909)"}
```

| Selector | Expected behavior |
|---|---|
| Omitted or `"version":"latest"` | Select the newest published build. |
| `"limit":50` | Accept integers 1–50. Return up to 20 builds in `results[0].versions`, newest first. The first equals `results[0].version`. The live check found this list missing. |
| `"version":"4.53.0(46909)"` | Match app, marketing version and build exactly. Construct the filename and URL from that selected build. |
| Both `limit` and `version` | Reject with HTTP 400. |

On success return `target`, one item in `results`, `failed: []` and `message`. The item includes `app_name`, `target`, `code`, `filename`, `package_type: "app"`, `version` (the full selected Build), `url` and `note`. Include `versions` only for a limit query. The live response also omitted `package_type`.

### 3. GET `/api/simulator-packages/{filename}`

Resolve the public filename against the enabled app's registered builds. Stream the selected ZIP directly, without redirects or repackaging the current `.app`. Validate the archive size, app identity, version, build and app digest. Reject unregistered paths.

Expected URL for #37, pending live download verification

```text
http://10.4.3.7:5002/api/simulator-packages/FPUS-Simulator-arm64-4.53.0-46909.zip
```

## Acceptance checks

- [ ] The FPUS catalog entry matches the newest published ZIP. The latest and history requests agree on the first build.
- [ ] While #37 is retained, the exact request above returns its versioned URL. GET returns HTTP 200, `Content-Type: application/zip` and `Content-Length: 194848342`. The ZIP contains one root `FreePrints.app` with an arm64 simulator executable, bundle ID `com.novadevelopment.freeprints`, version `4.53.0` and build `46909`.
- [ ] With two builds published, selecting the older build still downloads that build. A missing selector returns 404 and a retired selector returns 410, even when a newer app exists.
- [ ] Error responses contain `detail.code` and a nonempty `detail.message`. Test 400 `INVALID_ARGUMENT`, 404 `APP_NOT_FOUND` or `BUILD_NOT_FOUND`, 409 `BUILD_MISMATCH`, 410 `BUILD_RETIRED` and 503 `STORAGE_UNAVAILABLE`.
- [ ] Preserve legacy latest downloads for regions awaiting migration. Keep existing access controls, batch requests, Android and physical-device iOS routes unchanged.

The [reference adapter](simulator_api.py) uses [publish_bundle.py](publish_bundle.py). Integrate its lookup and streaming logic into the existing service or mount the WSGI handler behind the existing access controls. Jenkins does not deploy the backend.

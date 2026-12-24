<!-- generated-by: module-cartographer | commit: 2a59489 | spec: v1 -->

# AOSUniverse — Deep Internal Reference (`internals.md`)

## 1. External Dependencies Diagram (`Module -> External Modules & System Frameworks`)

`AOSUniverse` has **zero dependencies on other `AOS*` packages** (`AOSConfig`, `AOSImage`, etc.). All external calls target `Swift*` packages, third-party SPM libraries (`Zip`, `ArgumentParser`), C `SQLite3`, and Apple system frameworks.

```mermaid
flowchart LR
    subgraph AOSUniverse["AOSUniverse Target"]
        Types["AOSUniverse+types / enums"]
        MediaDL["AOSUniverse.shared (Media & Cache IO)"]
        SatMgr["AOSEarthSatManager & Classifier"]
        SatProp["EarthSatelliteBatchPropagator"]
        SatRend["EarthSatelliteRenderer, Blueprints & VoxelAtlas"]
        SatDB["SatelliteReferenceSQLiteStore"]
    end

    subgraph ExternalPkgs["External Swift & Third-Party Packages"]
        Horizons["SwiftHorizons"]
        CelesTrak["SwiftCelesTrak"]
        SGP4Mod["SwiftSGP4 (C module SGP4)"]
        ZipPkg["Zip (marmelroy/Zip)"]
        ArgParser["ArgumentParser (swift-argument-parser)"]
    end

    subgraph AppleSys["Apple System Frameworks & C Libraries"]
        SceneKitFW["SceneKit"]
        MetalFW["Metal"]
        SQLiteLib["SQLite3 (libsqlite3)"]
        FoundationFW["Foundation / CoreGraphics / UIKit / AppKit"]
    end

    Types -->|"init(mb:targetProperties:) -> MB, TargetProperties"| Horizons
    Types -->|"ExpressibleByArgument conformance (4 enums)"| ArgParser
    Types -->|"SCNVector3: Codable, UIColor / NSColor"| SceneKitFW

    MediaDL -->|"Zip.unzipFile(_:destination:overwrite:password:)"| ZipPkg
    MediaDL -->|"SCNScene(url:options:), SCNScene(named:), SCNScene.write(to:)"| SceneKitFW
    MediaDL -->|"URLSession.download(from:), downloadTask, dataTask, FileManager"| FoundationFW

    SatMgr -->|"CelesTrakTarget.init(data: [String]) + 16 OMM fields"| CelesTrak
    SatMgr -->|"URLSession.data(for:) -> celestrak.org GP CSVs"| FoundationFW
    SatMgr -->|"SCNNode, SCNSphere, SCNCamera.projectionTransform, SCNLight"| SceneKitFW

    SatProp -->|"sgp4init(wgs72,...), sgp4(&elsetrec,...), gstime(jd) -> elsetrec"| SGP4Mod
    SatProp -->|"DispatchQueue.concurrentPerform"| FoundationFW

    SatRend -->|"MTLCreateSystemDefaultDevice(), makeBuffer(.storageModeShared), makeTexture(.r8Unorm)"| MetalFW
    SatRend -->|"SCNGeometry(sources:elements:), SCNGeometrySource(buffer:...), SCNMaterial.shaderModifiers, SCNTransaction"| SceneKitFW
    SatRend -->|"CGContext (4x4 white dummy CGImage), Data(base64Encoded:), NSLock"| FoundationFW

    SatDB -->|"sqlite3_open_v2, sqlite3_exec, sqlite3_prepare_v2, sqlite3_step, sqlite3_bind_*, sqlite3_column_*"| SQLiteLib
    SatDB -->|"URLSession.data(for:) -> satcat.csv & db.satnogs.org JSON"| FoundationFW
```

### Exact Cross-Boundary Calls & Leaked Types
- **`SwiftHorizons`:** `AOSBody` publicly imports and stores `TargetProperties?` and exposes `public init(mb: MB, targetProperties: TargetProperties)` and `public mutating func setTargetProperties(targetProperties: TargetProperties)`.
- **`SwiftCelesTrak`:** `CelesTrakFetchHelper` bypasses `SwiftCelesTrak` networking and calls `CelesTrakTarget(data: cols)` directly after splitting CelesTrak GP CSV rows. `CelesTrakTarget` crosses `AOSEarthSatManager`'s public API inbound (`cachedTargets: [CelesTrakTarget]`) and outbound (`AOSEarthSatLoadResult.refreshedTargets: [CelesTrakTarget]?`).
- **`SwiftSGP4` (`import SGP4`):** Internal-only consumption of C struct `elsetrec`, gravity constant `wgs72`, `sgp4init(...)`, `sgp4(...)`, and `gstime(_:)`. Zero `SGP4` types cross the public API.
- **`Zip`:** Internal-only call to `Zip.unzipFile(targetUrl, destination: targetpath, overwrite: true, password: nil)` inside `AOSUniverse.unpackScn(at:body:)`.
- **`ArgumentParser`:** `AOSUniverseCollection`, `AssetType`, `AOSLog`, and `AOSUniverseObject` (`AOSType`) publicly conform to `ExpressibleByArgument`.
- **`SQLite3`:** Internal-only C API usage inside `SatelliteReferenceSQLiteStore` with WAL journaling and `SQLITE_OPEN_FULLMUTEX`.

---

## 2. Internal Processing & Cadence Map

### Subsystem A: Scene Topology Discovery & Catalog Initialization (`AOSEarthSatManager.load`)
- **Cadence:** Once per activation (`@MainActor` entry, heavy work offloaded to `Task.detached(priority: .userInitiated)`).
- **Scene Auto-Discovery:**
  - Looks up `"SolarSystem"` under `scene.rootNode` (non-recursive). If present, selects `.temeZNorth` coordinate frame and fallback Earth radius `6.371`; otherwise selects `.ecefYNorth` and fallback Earth radius `2.0`.
  - Discovers `"Earth"` and `"Earth_geometry"` (`SCNSphere.radius` overrides fallback Earth radius) and `"Sun"` / `"sun"` / `"sunNode"` / `"SunLight"` / `"sunLight"` (or first directional/omni `SCNLight`).
  - Resolves or creates `"Earth_NEOs"` mount container under `"Earth"` (or uses caller-supplied `containerNode`, e.g. `Regulus` `NEOS`).
- **Catalog Fetch & TTL Gate (`CelesTrakFetchHelper.fetchCatalogTargets`):**
  - Reuses caller-supplied `cachedTargets` when `!forceRefresh`, `cachedTargets.count >= 10_000`, and `(nowJD - lastUpdatedJD) < orbitTTLHours / 24.0`.
  - Otherwise reads or fetches up to 3 CSV endpoints from `celestrak.org` into `Application Support/AOSUniverse/CelesTrakCache/`: `GROUP=active` (`gp_group_active.csv`), optional `GROUP=last-30-days` (`gp_group_last30days.csv`), and optional `NAME=R/B` (`gp_name_rocket_bodies.csv`), deduplicating by `NORAD_CAT_ID`.
- **SQLite Enrichment, Classification & SGP4 Init:**
  - `SatelliteReferenceSQLiteStore.loadSnapshot()` loads `satcat_meta` and alive `sat_transmitters` bitmasks from local SQLite (zero network).
  - `SatelliteClassifier.classify(target:satcat:verifiedBands:)` assigns `AOSEarthSatCategory` (with commercial CubeSat name-collision guards for `LEMUR`, `FLOCK`, `SUPERDOVE`, `KEPLER-`, `HUBBLE <n>`), `AOSEarthSatOrbitalRegime`, `SatCatObjectType`, and verified or category-inferred `AOSEarthSatBandMask`.
  - `EarthSatelliteBatchPropagator.init(satellites:)` parses ISO-8601 OMM epochs (`parseOMMEpochToJD`, zero heap allocations) and initializes `elsetrec` elements via `sgp4init(wgs72, ...)`, discarding records where `satrec.error != 0`.
- **64³ Blueprint Decode & Folded 2D Slice Atlas Upload (`VoxelSatelliteBlueprints` + `VoxelSatelliteAtlas`):**
  - `VoxelSatelliteBlueprints.decodeAllMasterVolumes()` Base64-decodes and RLE-expands `152,374` compressed bytes (`148.8 KB`) into `12,845,056` bytes (`49 × 64³`) in `< 2 ms`.
  - `VoxelSatelliteAtlas.buildRawAtlasBytes(for: tier)` cascades `64³ -> fineN³ -> coarseN³` via `downsampleVolume2x` (tie-breaking thin 1-voxel solar wings, gold mirrors, dishes, copper feeds, and trusses via `downsamplePriority`) and packs Z-slices into a zero-waste 2D `.r8Unorm` `MTLTexture` (`2304×6272` = `13.78 MB` raw / `14.78 MB` allocated at default `.tier64`), encoding each material ID `0...13` as `rawValue * 16`.

### Subsystem B: 3 Hz Multi-Core SGP4 Propagation & Double-Buffered Geometry Swap
- **Cadence:** Background `Task.detached(priority: .utility)` sleeping `333,333,333 ns` (**3 Hz**) in `AOSEarthSatManager.startBackgroundPropagationLoop()`.
- **Multi-Core Batch Compute (`EarthSatelliteBatchPropagator.propagateIntoBuffers`):**
  - Shards `count` satellites across `min(count, activeProcessorCount * 2)` chunks via `DispatchQueue.concurrentPerform`.
  - Evaluates `sgp4(&satrec, tsinceMinutes, &ro, &vo)`. Marks invalid or decayed states (`r < 6,390 km`, `r > 600,000 km`, or `satrec.error != 0`) with sentinel `positionAndSpeed.w = -1`.
  - Converts TEME km/km·s⁻¹ into SceneKit Earth-local coordinates (`.temeZNorth` direct scaling, or `.ecefYNorth` rotated by `gstime(currentJd)` with Earth angular velocity cross-term `ω = 7.2921151467e-5 rad/s`).
  - Writes 4 `SatelliteDynamicVertex` copies per billboard quad directly into the inactive back `MTLBuffer` (`dynamicBufferA` or `dynamicBufferB`) plus 1 entry per satellite into the back CPU compact arrays (`compactPositionsA/B`, `compactVelocitiesA/B`, `compactSpeedsA/B`).
- **Front/Back Swap (`EarthSatelliteRenderer.propagateBackBufferAndSwap`):**
  - Toggles `activeIsA` and records `activePropTimestamp = CFAbsoluteTimeGetCurrent()` under `EarthSatelliteRenderer.lock`.
  - Dispatches onto `DispatchQueue.main` to swap `cloudNode.geometry` between `geometryA` and `geometryB` inside an un-animated `SCNTransaction` while resetting `u_deltaTime = 0.0`.

### Subsystem C: 60 Hz Render Extrapolation, 64³ GPU Voxel Raymarching & Gimbal Anchor Update
- **Cadence:** Per-frame (**60 Hz / ProMotion 120 Hz**) via `AOSEarthSatManager.update(atTime:simulationDate:)`.
- **CPU Frame Work (`EarthSatelliteRenderer.updateFrameUniforms`):**
  - Computes `dt = clamp(now - activePropTimestamp, 0.0, 1.5)`, updates exponential moving-average FPS (`0.90 / 0.10`), normalizes the world Sun vector, and writes `u_deltaTime`, `u_animTime`, and `u_sunDirection` to `sharedMaterial`.
  - If a satellite is focused (`focusedIndex != nil`), extrapolates `pos + vel * dt` from the active CPU snapshot and updates `activeFocusAnchor.simdPosition`.
- **GPU Shader Pipeline (`SatelliteVoxelShaders`):**
  - **6-Channel Varying Trick:** `sharedMaterial` uses `.blinn` with `locksAmbientWithDiffuse = false` and binds a 4×4 white dummy `CGImage` to `diffuse`, `ambient`, `specular`, `emission`, `normal`, and `multiply` (`mappingChannel` `0..5`) so SceneKit keeps all 6 `_geometry.texcoords[0..5]` interpolants live between geometry and fragment stages.
  - **Geometry Modifier:** Culls filtered/invalid satellites to degenerate origin quads (`packedCode = -1`), extrapolates `r0 + v0 * u_deltaTime`, builds a camera-facing billboard basis and an orthonormal `SO(3)` LVLH attitude matrix (with dual-axis spin for `.rocketUpperStage` and `.debrisFragment`), applies sub-linear distance damping, computes cylindrical Earth shadow + earthshine, and octahedrally packs the voxel-space Sun vector.
  - **Fragment Modifier:** Unpacks ray origin/direction in `[-1, 1]³` voxel space, intersects the ray against `kTemplateHalfExtents[49]` (`tightHalfExtents` + 1-voxel padding) to clip empty vacuum in 0 steps, selects or smoothly blends fine (`8³`..`64³`, `u_fineGridSize`) vs. coarse (`4³`..`32³`) folded 2D Z-slices from `u_voxelAtlas` based on screen pixel footprint, runs Amanatides-Woo 3D DDA traversal (`maxIter = gridN * 3 - 1`, up to `191` steps at `64³`), shades 14 physical aerospace surface materials (in `.realistic` mode or `.category` / `.frequencyBand` / `.orbitalRegime` symbolic palettes) with anti-aliased voxel bevels and Blinn-Phong solar shimmer, and draws a pulsing `#FF6900` HDR ring around `u_selectedIndex`.

### Subsystem D: Analytical Cone/Ray Spatial Query (`AOSEarthSatManager.identifyBody`)
- **Cadence:** On-tap/click or 60 Hz AR bore-sight scan.
- **Execution:** Inverts `neosContainerNode.simdWorldTransform` once, tests ray-sphere intersection (`raySphereFirstHit`) against `0.995 * earthSceneRadius` when the Earth globe node is visible to reject occluded far-side satellites, and scans `renderer.withActiveSnapshot` under `EarthSatelliteRenderer.lock`. Replicates the shader's exact distance-damped voxel hull angular radius (`VoxelSatelliteTemplate.visualSizeScale` with gentle `log10(RCS)` modulation) plus additive `maxConeHalfAngleRadians` tolerance.

### Subsystem E: Legacy Remote Media & Manifest Downloader (`AOSUniverse.shared`)
- **Cadence:** On-demand network requests.
- **Execution:** `downloadAssetModel` (callback overload) chains `ModelDownloadOperation` instances serially on `DispatchQueue(label: "AOSUniverseDownloadQueue")`; the `async` overload awaits `URLSession.shared.download(from:)` sequentially and updates `progressLabel` via `MainActor.run`. `getRemoteResources` / `updateResource` chain `AOSDirectDownloadTask` instances serially on `DispatchQueue(label: "resourcesDownloadQueue")` and read/write `manifest.json` in `Documents`.

### Synchronization & Locking Mechanisms
| Lock / Queue | Owner | Protected State |
| :--- | :--- | :--- |
| `stateLock` (`NSLock`) | `AOSEarthSatManager` | `_renderConfig`, `_telemetry`, `renderer` / `propagator` references, `bodiesArray`, `bodiesByNorad`, `allowedNoradSet`, `focusedNoradID` / `focusedIndex`, `activeAnchorIsA`, `latestSimulationDate`. |
| `lock` (`NSLock`) | `EarthSatelliteRenderer` | `activeIsA`, `activePropTimestamp`, `isTornDown`, `resolutionTier`, `voxelAtlasTexture`, `MTLBuffer` references, CPU `UnsafeMutablePointer` compact buffers, `smoothedFPS`. |
| `com.aos.satelliteReferenceSQLite` (serial `DispatchQueue`) | `SatelliteReferenceSQLiteStore` | All SQLite schema init, `loadSnapshot()`, `transmitters(forNoradID:)`, and `BEGIN IMMEDIATE` batch upserts (backed by `SQLITE_OPEN_FULLMUTEX` + `PRAGMA journal_mode=WAL`). |
| `AOSUniverseDownloadQueue` / `resourcesDownloadQueue` (serial `DispatchQueue`s) | `AOSUniverse.shared` | Sequential ordering of `ModelDownloadOperation` and `AOSDirectDownloadTask` executions *(note: `AOSUniverse.shared.sysLog`, `progressLabel`, and `buffer` have no lock)*. |

---

## 3. Internal & Private Data Structures

| Type | Visibility & File | Storage Location | Inline Purpose |
| :--- | :--- | :--- | :--- |
| `VoxelSatelliteBlueprints` | `internal enum` (`VoxelSatelliteBlueprints.swift`) | **Binary CONST** (`148.8 KB` Base64 RLE) -> **RAM** (`12.85 MB` transient decode) | `[Used for: storing and RLE-decoding all 49 canonical 64x64x64 NASA & constellation spacecraft volumes plus tightHalfExtents bounding boxes]` |
| `VoxelSurfaceMaterial` | `internal enum` (`UInt8`, `VoxelSatelliteAtlas.swift`) | **RAM -> GPU / Metal** (`.r8Unorm` texels `rawValue * 16`) | `[Used for: encoding 14 aerospace materials (0..13): empty, pvSolarBlue, goldFoil, aluminumHull, mirrorDish, matteCarbon, weatheredDebris, whiteThermal, silverMLI, amberSolarBlanket, gaAsSolarDark, radiatorWhite, trueGoldMirror, copperTrim]` |
| `VoxelSatelliteAtlas` | `internal enum` (`VoxelSatelliteAtlas.swift`) | **RAM** (transient MIP builder) -> **GPU / Metal** (`MTLTexture` 27 KB / 220 KB / 1.76 MB / 13.78 MB raw) | `[Used for: cascading thin-feature-preserving 2x2x2 MIP downsamples from 64^3 and packing fine + coarse Z-slices into a 2D .r8Unorm Metal texture]` |
| `EarthCoordinateFrame` | `internal enum` (`EarthSatelliteBatchPropagator.swift`) | **RAM** | `[Used for: selecting Regulus inertial .temeZNorth vs. AOSPlanetViewer rotating .ecefYNorth coordinate conversion]` |
| `SatelliteDynamicVertex` | `internal struct` (32 B, `EarthSatelliteBatchPropagator.swift`) | **GPU / Metal** (`storageModeShared` `dynamicBufferA/B`) | `[Used for: storing per-vertex Earth-local position + speed km/s (SIMD4) and velocity + altitude km (SIMD4) across 4 quad corners]` |
| `EarthSatelliteBatchPropagator` | `internal final class` (`EarthSatelliteBatchPropagator.swift`) | **RAM** (~4.8 MB @ 19k sats) | `[Used for: holding contiguous SGP4 elsetrec state, epoch JDs, mean motions, CompactSatRecord array, and running multi-core SGP4 propagation]` |
| `EarthSatelliteRenderer` | `internal final class` (`EarthSatelliteRenderer.swift`) | **RAM** (~1.2 MB) + **GPU / Metal** (~21.9 MB @ 19k sats, `64³`) | `[Used for: managing cloudNode, double-buffered Metal quad geometries, 2D slice voxel atlas texture, CPU picking snapshots, and 60 Hz shader uniforms]` |
| `EarthSatelliteRenderer.StaticQuadVertex` | `private struct` (24 B, `EarthSatelliteRenderer.swift`) | **GPU / Metal** (`storageModeShared` `staticBuffer`) | `[Used for: packing half-float quad UV, voxel template ID (0..48), category/RF bitmasks, RCS size scale, phase angle, satellite index, and regime/tumble flag]` |
| `SatelliteVoxelShaders` | `internal enum` (`SatelliteVoxelShaders.swift`) | **RAM -> GPU / Metal** (SceneKit compiled `MTLRenderPipelineState`) | `[Used for: embedding Metal geometry billboard/LVLH/shadow shader modifier and fragment kTemplateHalfExtents[49] 3D DDA 14-material voxel raymarching shader modifier]` |
| `SatelliteOrbitLineBuilder` | `internal enum` (`SatelliteOrbitLineBuilder.swift`) | **RAM -> GPU / Metal** (`SCNGeometrySource` vertex/color/index buffers) | `[Used for: building 1-draw-call .line SCNNodes with gamma-linearized HDR directional RGBA gradients for inertial and ground-track orbits]` |
| `SatCatObjectType` | `internal enum` (`SatelliteClassifier.swift`) | **RAM** & **Disk / SQLite** (`satcat_meta.object_type`) | `[Used for: normalizing SATCAT PAY, R/B, DEB, and UNK object type codes]` |
| `FrequencySource` | `internal enum` (`UInt8`, `SatelliteClassifier.swift`) | **RAM** | `[Used for: tagging whether a satellite's RF band mask came from SatNOGS SQLite, mission-category inference, or passive/none]` |
| `SatCatMetadata` | `internal struct` (`SatelliteClassifier.swift`) | **RAM** (hydrated from **Disk / SQLite** `satcat_meta`) | `[Used for: holding normalized NORAD object type, operational status, owner/state, RCS m², apogee/perigee km, and launch date]` |
| `SatelliteTransmitter` | `internal struct` (`SatelliteClassifier.swift`) | **RAM** (queried on demand from **Disk / SQLite** `sat_transmitters`) | `[Used for: representing an individual SatNOGS radio transponder's UUID, uplink/downlink Hz ranges, modulation mode, baud, service, and band mask]` |
| `EnrichedSatellite` | `internal struct` (`SatelliteClassifier.swift`) | **RAM** (transient during `load()`) | `[Used for: pairing a raw CelesTrakTarget with classified category, regime, RF bands, and SATCAT metadata prior to SGP4 initialization]` |
| `CompactSatRecord` | `internal struct` (`SatelliteClassifier.swift`) | **RAM** (`ContiguousArray` inside `EarthSatelliteBatchPropagator`) | `[Used for: retaining ~64 B/sat runtime metadata, Keplerian summary fields, Regulus body name, and filter bitmasks while dropping raw OMM strings]` |
| `SatelliteClassifier` | `internal enum` (`SatelliteClassifier.swift`) | **RAM** (stateless) | `[Used for: heuristic + SATCAT spacecraft classification and constructing calibrated EarthSat AOSBody instances]` |
| `CelesTrakFetchHelper` | `internal enum` (`SatelliteClassifier.swift`) | **RAM** + **Disk** (`Application Support/AOSUniverse/CelesTrakCache/*.csv`) | `[Used for: quote-aware GP CSV parsing and TTL-gated HTTP caching of active, last-30-days, and rocket-body CelesTrak catalogs]` |
| `ReferenceSyncInfo` | `internal struct` (`SatelliteReferenceSQLiteStore.swift`) | **RAM** (read from **Disk / SQLite** `sat_reference_sync`) | `[Used for: reporting row counts and last-synced timestamps for satcat and satnogs SQLite tables]` |
| `ReferenceSnapshot` | `internal struct` (`SatelliteReferenceSQLiteStore.swift`) | **RAM** (transient during `load()`) | `[Used for: bulk-loading [Int: SatCatMetadata] and [Int: AOSEarthSatBandMask] lookup maps from SQLite in one pass]` |
| `SatNOGSRawTransmitter` | `private struct` (`SatelliteReferenceSQLiteStore.swift`) | **RAM** (transient during `syncReferenceDatabase()`) | `[Used for: JSON-decoding raw db.satnogs.org transmitter records before alive/frequency filtering and SQLite upsert]` |
| `SatelliteReferenceSQLiteStore` | `internal final class` (`SatelliteReferenceSQLiteStore.swift`) | **RAM** handle + **Disk / SQLite** (`Documents/satellites/earthSatReference.sqlite3`) | `[Used for: managing the local WAL-mode SQLite database storing satcat_meta, sat_transmitters, and sat_reference_sync]` |
| `ModelDownloadOperation` | `internal class` (`Download.swift`) | **RAM** (transient `Operation`) | `[Used for: KVO-compliant URLSessionDownloadTask Operation wrapper used by callback-based downloadAssetModel]` |
| `AOSDirectDownloadTask` | `internal class` (`AOSDirectDownloadTask.swift`) | **RAM** (transient `Operation`) | `[Used for: KVO-compliant URLSessionDownloadTask Operation wrapper taking a URLRequest for getRemoteResources]` |
| `AsteroidClass` | `internal enum` (`enums/AsteroidClass.swift`) | **RAM** (unreferenced) | `[Used for: mapping 17 JPL/MPC asteroid & comet orbital class codes (AST, AMO, APO, MBA, TNO, etc.) to human-readable descriptions]` |

---

## 4. Observed Hygiene Flags (Neutral Observations Only)

### Unreferenced Files, Types & Functions (0 Internal References)
- `Sources/notableStars.json`: Placed under `Sources/` outside target folder `Sources/AOSUniverse/`, omitted from `Package.swift` `resources:`, and has 0 references in Swift code.
- `Sources/AOSUniverse/enums/AsteroidClass.swift`: Declares `internal enum AsteroidClass` with 0 references in `AOSUniverse` (and non-`public`, so unreachable externally).
- `Tools/bake_satellite_voxels.py`: Offline Python generator used during development to bake `VoxelSatelliteBlueprints.swift`; excluded from SwiftPM target sources by design.
- `AOSEarthSatOrbitPaths` (`EarthSatelliteBatchPropagator.swift:38`): Marked `public struct`, but never accepted or returned by any `public` API (used only between internal `generateOrbitPaths` and internal `SatelliteOrbitLineBuilder`).
- `AOSPayload` (`public typealias Payload`) and `AOSAsset` (`structs.swift:37-129`): Declared `public struct` without `public init` or `Codable`, with `internal` stored properties (`assetType`, `assets`, `url`), and 0 active callers (`AOSAsset` is only referenced by `internal func saveScnFile`, which itself has 0 callers).
- `Manifest` and `ManifestEntry` (`structs.swift:144-151`): Declared `public struct` with `internal` properties and no `public init` (used only by internal `createManifest` / `getManifest`).
- `AOSGreek`, `Texture`, `AssetPayload` (`AOSUniverse+types.swift:348,376,389`) and `FilterCombinations` (`structs.swift:131`): Declared `public struct ... : Codable` with no `public init` and 0 internal references (`Texture` and `AssetPayload` have `internal` stored properties).
- Unreferenced `internal` / `private` methods and static properties:
  - `AOSUniverse.saveScnFile(for:at:)`, `saveScene(scene:assetType:type:name:)`, `clearTempDirectory(_:_:)`, `pathExists(_:)`, `getRemoteAssetUrl(_:_:_:)` (3-arg overload), `printLogs()` (`AOSUniverse.swift`)
  - `AOSUniverse.fetchLastModifiedDate(for:dateCompletion:)`, `getRemoteSource(url:completion:)` (`AOSUniverse+download.swift`)
  - `AOSUniverse.setLastModifiedDate(for:to:)` (`AOSUniverse+date.swift`)
  - `fileIsInCache(assetpath:type:text:)` (`AOSUniverse+IO.swift`)
  - `VoxelSatelliteAtlas.atlasWidth`, `atlasHeight`, `atlasByteSize` (`VoxelSatelliteAtlas.swift:415-417`)

### Potential Runtime Traps & Dead Paths in Legacy Media Layer
- `AOSUniverse.getBodyModel(body:progressLabel:completion:)` (`AOSUniverse.swift:157-161`) calls `completion(self.models.removeFirst())`, whereas `downloadAssetModel` passes `[SCNScene]` to its closure parameter without appending to `self.models`.
- `AOSUniverse.init()` (`AOSUniverse.swift:35-43`) checks `if FileManager.default.fileExists(atPath: object.directoryUrl(assetType).absoluteString)` (using `absoluteString` with `file://` scheme rather than `.path`, inverted boolean, and `AOSUniverseObject.directoryUrl` builds paths via `appendingPathExtension` instead of `appendingPathComponent`).
- `AOSUniverse: URLSessionDelegate` (`AOSUniverse.swift:165-180`) defines `URLSessionDataDelegate` methods without conforming to `URLSessionDataDelegate`, never invokes `completionHandler(.allow)`, and no `URLSession` assigns `AOSUniverse.shared` as its `delegate`.
- `ModelDownloadOperation` (`Download.swift:9`) and `AOSDirectDownloadTask` (`AOSDirectDownloadTask.swift:9`) duplicate the same `Operation` subclass pattern.

### External Type Leakage & Hardcoded UI / Visual Styles
- **External Type Leakage Across Public `AOSUniverse` Boundary:** `SwiftHorizons.MB`, `SwiftHorizons.TargetProperties`, `SwiftCelesTrak.CelesTrakTarget`, `ArgumentParser.ExpressibleByArgument`, and retroactive `extension SCNVector3: Codable`.
- **Hardcoded UI & Shader Palettes:**
  - `SelectorType.color` (`SelectorType.swift:62-84`): Hardcoded RGB `UIColor`/`NSColor` values for 12 reticle icons (including legacy `Regulus` cases `.confirmedExoPlanet` gold and `.ticCandidate` silver).
  - `SatelliteOrbitLineBuilder.buildOrbitOverlayNode` (`SatelliteOrbitLineBuilder.swift:28-46`): Hardcoded RGBA gradients for inertial orbit (`(0.961, 0.804, 0.278, 0.94)` -> `(0.812, 0.624, 0.008, 0.16)`, Regulus Amiga500 gold) and Earth-adjusted orbit (`(1.000, 0.412, 0.000, 0.92)` -> `(0.761, 0.318, 0.000, 0.14)`, AstreOS `#FF6900` HUD orange).
  - `SatelliteVoxelShaders.swift`: Hardcoded sRGB palettes for 11 categories, 9 RF bands, 4 orbital regimes, selection pulse ring orange `(1.0, 0.412, 0.0)`, and 14 physical aerospace surface material albedos.

<!-- generated-by: module-cartographer | commit: 2a59489 | spec: v1 -->
---
name: aos-universe
description: Consume AOSUniverse for celestial domain models (AOSBody, AOSStar, AOSType), remote 3D scene/resource caching from universe.oseyeris.com, unified analytical ray-cone spatial picking (AOSSpatialQueryable), and the single-draw-call 64x64x64 3D voxel Earth satellite SGP4 subsystem (AOSEarthSatManager & AOSVoxelSpacecraftTemplate).
---

# AOSUniverse — Module Consumer Guide

## 1. Module Purpose & User-Visible Capabilities
- **Shared Celestial Domain Models:** Defines canonical entity structs and enums (`AOSBody`, `AOSStar`, `AOSUniverseObject` / `AOSType`, `SpectralType`, `SelectorType`) representing planets, stars, constellations, black holes, and Earth-orbiting satellites across `AOS*` apps.
- **Remote 3D Model & Media Cache (`AOSUniverse.shared`):** Downloads zipped `.scn` / `.obj` 3D body models, manifest-versioned media assets, thumbnails, and raw binary data from `https://universe.oseyeris.com/serve/` into the user's `Documents` directory with bundled `.scn` fallback.
- **Single-Draw-Call `64×64×64` 3D Voxel Earth Satellite Subsystem (`AOSEarthSatManager`):** Fetches and caches 19,000+ active satellites, recent launches, and rocket bodies from CelesTrak, propagates orbits via SGP4 at 3 Hz in the background, and renders **49 real-life NASA & constellation spacecraft hull templates** (`8³`, `16³`, `32³`, or default `64³` GPU-raymarched voxels with 14 physical aerospace materials) in 1 draw call with instant category, RF-band, and NORAD subset filtering.
- **Lock-Free Analytical Picking & Gimbal Tracking (`AOSSpatialQueryable`):** Replaces `SCNView.hitTest` with `< 0.15 ms` analytical cone/ray picking (with Earth-globe occlusion), drives a live 60 Hz ping-pong `SCNNode` focus anchor for camera orbit parenting, and renders dual Inertial + Earth-Adjusted 3D orbit polylines.
- **Offline Spacecraft & RF Inspector (`SQLite3`):** Enriches selected satellites with operator, launch date, radar cross-section, voxel hull architecture label, orbital telemetry, and SatNOGS radio transponder frequencies without network calls during normal operation.

## 2. External Function Boundary (`Caller <-> Module`)

```mermaid
flowchart LR
    Caller["Host App (AI_Regulus / AOSPlanetViewer)"]

    subgraph MediaIO["AOSUniverse.shared & File Cache IO"]
        DLModel["downloadAssetModel / getBodyModel"]
        ManifestSync["updateResource / getResources / getRemoteResources / downloadAssetData"]
        CacheIO["getAssetUrl / getCachedFile / getCachedFileByType / fileIsCached / createAssetFolderByArray"]
    end

    subgraph EarthSat["AOSEarthSatManager, AOSSpatialQueryable & Templates"]
        Load["load(in:containerNode:cachedTargets:...)"]
        FrameTick["update(atTime:simulationDate:)"]
        Pick["identifyBody(along:excludingNoradID:)"]
        Focus["focusNode / toggleOrbitPaths / updateOrbitOverlay"]
        Filter["applyRenderConfig / setAllowedNoradIDs"]
        Query["body(forNoradID:) / searchBodies / inspectorDetail / properties / formattedProfileParagraphs"]
        Mission["AOSVoxelSpacecraftTemplate.resolveNamedMission(_:noradID:)"]
        Ephem["propagateTargetJulianDates / syncReferenceDatabase / referenceSyncSummary"]
        Unload["unload(purgeRAMCatalog:)"]
    end

    Caller -->|"AOSBody, AssetType, AOSType, path"| DLModel
    DLModel -->|"SCNScene"| Caller
    Caller -->|"assetPath, sources"| ManifestSync
    ManifestSync -->|"URL, Data"| Caller
    Caller -->|"AssetType, AOSType, path"| CacheIO
    CacheIO -->|"URL, Bool"| Caller

    Caller -->|"SCNScene, SCNNode?, [CelesTrakTarget]"| Load
    Load -->|"AOSEarthSatLoadResult"| Caller
    Caller -->|"TimeInterval, Date?"| FrameTick
    Caller -->|"AOSSpatialRay"| Pick
    Pick -->|"AOSSpatialHit?"| Caller
    Caller -->|"AOSBody?, orbit flags"| Focus
    Focus -->|"SCNNode? (60 Hz focus anchor)"| Caller
    Caller -->|"AOSEarthSatRenderConfig, Set of Int"| Filter
    Caller -->|"Int, String, AOSBody"| Query
    Query -->|"AOSBody?, AOSEarthSatInspectorDetail?, [AOSBodyProperty], [String]"| Caller
    Caller -->|"String, Int?"| Mission
    Mission -->|"AOSVoxelSpacecraftTemplate?"| Caller
    Caller -->|"[Double] JDs, NORAD ID"| Ephem
    Ephem -->|"[[Double]] TEME km, sync counts"| Caller
    Caller -->|"Bool"| Unload
```

| Public Entry Point | Cadence | Role |
| :--- | :--- | :--- |
| `AOSUniverse.shared.downloadAssetModel(bodies:progressLabel:) async -> [SCNScene]` | On-interaction | Downloads & unzips remote body `.scn`/`.obj` models into `Documents`, falling back to bundled `<type>.scn`. |
| `AOSUniverse.shared.downloadAssetModel(bodies:progressLabel:completion:)` | On-interaction | Callback-based serial model downloader using `ModelDownloadOperation`. |
| `AOSUniverse.shared.getBodyModel(body:progressLabel:completion:)` | On-interaction | Single-body wrapper around `downloadAssetModel` *(see Gotchas: broken `models` queue)*. |
| `AOSUniverse.shared.updateResource(assetPath:type:result:)` | Setup / Sync | Diffs local vs. remote `manifest.json` `lastModified` dates and downloads newer files. |
| `AOSUniverse.shared.getResources(assetPath:type:sources:preview:completion:)` | On-interaction | Downloads named remote files (or `thumb_` previews) into `Documents`. |
| `AOSUniverse.shared.getRemoteResources(assetpath:type:urls:completion:)` | On-interaction | Serially downloads explicit `URL`s to `Documents` via `AOSDirectDownloadTask`. |
| `AOSUniverse.shared.downloadAssetData(path:completion:)` | On-interaction | Fetches raw `Data` from `baseUrl/<path>` into RAM without disk caching. |
| `AOSUniverse.shared.getGmtDateFormatter()` / `getLastModifiedDate(...)` (×2) | Utility | Parses `"yyyy-MM-dd HH:mm:ss"` GMT timestamps or reads file modification `Date`. |
| `getAssetUrl` / `getCachedFile` / `getCachedFileByType` / `fileIsCached` (×2) / `createAssetFolderByArray` | Setup / IO | Top-level free functions resolving, checking, and creating `Documents` cache paths. |
| `AOSEarthSatManager.init(sqliteReferenceURL:initialConfig:)` | Setup | Opens local SQLite reference DB and creates dual ping-pong focus anchor nodes. |
| `AOSEarthSatManager.load(in:containerNode:cachedTargets:lastUpdatedJD:orbitTTLHours:forceRefresh:)` | Setup (`@MainActor`) | Discovers Earth/Sun topology, loads/fetches CelesTrak GP catalog, initializes SGP4 + 49-template Metal voxel atlas, mounts nodes, and starts 3 Hz background SGP4 loop. |
| `AOSEarthSatManager.update(atTime:simulationDate:)` | Per-frame (60 Hz) | Advances GPU velocity-extrapolation `u_deltaTime`, Sun vector, FPS counter, and active focus anchor `simdPosition`. |
| `AOSEarthSatManager.identifyBody(along:)` / `identifyBody(along:excludingNoradID:)` | Per-frame / Tap | Analytical ray/cone hit-test against visible satellites with Earth sphere occlusion. |
| `AOSEarthSatManager.focusNode(for:showOrbitPaths:showInertialOrbit:showEarthAdjustedOrbit:)` | On-interaction | Assigns & returns live 60 Hz `SCNNode` camera target anchor; toggles selection halo & orbit polylines. |
| `AOSEarthSatManager.toggleOrbitPaths(for:)` / `updateOrbitOverlay(for:showInertial:showEarthAdjusted:)` | On-interaction | Rebuilds or clears 1-draw-call Inertial and Earth-Adjusted 3D orbit polylines. |
| `AOSEarthSatManager.applyRenderConfig(_:)` | On-interaction | Updates visibility, 11-category bitmask, 9-band RF bitmask, voxel tier (`8³`..`64³`), color mode (`.realistic`..`.orbitalRegime`), scale, and lighting uniforms. |
| `AOSEarthSatManager.setAllowedNoradIDs(_:)` | On-interaction | Rewrites static Metal vertex masks in-place (`< 0.08 ms`) to restrict visible NORAD IDs. |
| `AOSEarthSatManager.body(forNoradID:)` / `searchBodies(matching:limit:)` | On-interaction | Looks up or filters active satellites by NORAD ID, name, or COSPAR designator. |
| `AOSEarthSatManager.inspectorDetail(for:)` / `properties(for:)` / `formattedProfileParagraphs(for:)` | On-interaction | Produces rich spacecraft telemetry, 64³ voxel hull label, and SatNOGS transponder metadata for HUDs and table views. |
| `AOSVoxelSpacecraftTemplate.resolveNamedMission(_:noradID:)` | On-interaction | Resolves named CelesTrak or JPL Horizons spacecraft (including deep-space probes) to their exact baked `64³` NASA voxel template. |
| `AOSEarthSatManager.propagateTargetJulianDates(_:noradID:)` | On-interaction | Batch-propagates raw TEME `[x_km, y_km, z_km]` coordinates across Julian Dates for sky-elevation plots. |
| `AOSEarthSatManager.syncReferenceDatabase()` / `referenceSyncSummary()` | Maintenance | Pulls CelesTrak `satcat.csv` + SatNOGS transmitters JSON into SQLite, or reads local sync counts. |
| `AOSEarthSatManager.unload(purgeRAMCatalog:)` | Teardown | Cancels 3 Hz task, detaches `SCNNode`s, frees Metal buffers/textures, and optionally purges RAM catalog. |

## 3. Public Data Structures (Inbound vs. Outbound)

### Inbound Structs & Enums (`Caller -> Module`)
- `AOSSpatialRay` `[Used for: analytical 3D world-space selection cone/ray built from AR camera bore-sight or 2D tap unprojection without C3DSceneLock]`
  - `worldOrigin` / `worldDirection` `[Used for: normalized world ray]`; `maxConeHalfAngleRadians` `[Used for: additive angular pick tolerance beyond voxel hull radius]`; `maxRangeSceneUnits` `[Used for: far clip cutoff]`.
- `AOSEarthSatRenderConfig` `[Used for: declarative GPU filtering, voxel resolution, palette, scale, and lighting state]` `[BIDIRECTIONAL - review candidate: passed inbound to init/applyRenderConfig and read back via manager.renderConfig]`
  - `isVisible` `[Used for: hiding/showing EarthSatelliteCloudNode]`; `categoryMask` `[Used for: 11-bit AOSEarthSatCategory GPU filter]`; `frequencyBandMask` `[Used for: 9-bit AOSEarthSatBandMask GPU filter]`; `voxelTier` `[Used for: selecting .tier8 (A), .tier16 (B), .tier32 (C), or .tier64 (D, default)]`; `colorMode` `[Used for: selecting .realistic (default), .category, .frequencyBand, or .orbitalRegime]`; `apparentScale` `[Used for: hull size multiplier around 0.0086 baseline]`; `includeRocketBoosters` / `includeRecentLaunches` `[Used for: CelesTrak CSV group toggles on load]`; `lighting` `[Used for: nested AOSEarthSatLightingConfig]`.
- `AOSEarthSatLightingConfig` `[Used for: configuring physical Sun-vector illumination, solar/Kapton shimmerIntensity, hdrSpecularBoost, Earth cylinder umbra/earthshine, and debris tumbling]`
- `AOSVoxelResolutionTier` `[Used for: selecting 49-template folded 2D slice atlas resolution: .tier8 (27 KB), .tier16 (220 KB), .tier32 (1,764 KB), or .tier64 (13.78 MB raw / 14.78 MB Metal VRAM, defaultTier)]`
- `AOSEarthSatColorMode` `[Used for: switching spacecraft palette between .realistic (14 physical NASA materials), .category, .frequencyBand, or .orbitalRegime]`
- `AssetType` `[Used for: mapping media categories (bin, model, image, fits, audio, video, stream) to Documents subfolders and file extensions]`
- `AOSUniverseObject` (`public typealias AOSType`) `[Used for: identifying 25 celestial object families (Planet, Star, EarthSat, Satellite, Gaia, MAST, etc.) and cache directory IDs]`

### Outbound Structs & Enums (`Module -> Caller`)
- `AOSEarthSatLoadResult` `[Used for: returning synthesized EarthSat AOSBody records plus newly downloaded CelesTrak GP records for caller persistence]`
  - `bodies` `[Used for: hydrated EarthSat AOSBody list]`; `refreshedTargets` `[Used for: optional newly downloaded [CelesTrakTarget] when cache expired]`; `refreshedJulianDate` `[Used for: Julian Date paired with refreshedTargets]`.
- `AOSVoxelSpacecraftTemplate` `[Used for: identifying all 49 canonical 64x64x64 spacecraft voxel templates (0..48), baseModelName, tier-aware displayLabel, orbital tumble behavior, and named NASA/Horizons mission lookup]`
- `AOSSpatialHit` `[Used for: reporting matched AOSBody, world/local position, scene range, altitudeKm, and continuous angularDistanceDegrees for reticle honing/haptics]`
- `AOSEarthSatInspectorDetail` `[Used for: full live telemetry, COSPAR ID, tier-aware voxelModelLabel, SATCAT operator/RCS/launch metadata, and up to 6 formatted SatNOGS transponder lines]`
- `AOSBodyProperty` `[Used for: sectioned (section, label, value) rows driving Regulus DescriptionsTableViewController]`
- `AOSEarthSatTelemetry` `[Used for: read-only diagnostics of loading status, loaded/visible counts, per-category breakdown, smoothedFPS, lastSGP4ComputeMs, voxelVRAMBytes, metalBufferBytes, and propagatorRAMBytes]`
- `AOSEarthSatOrbitPaths` `[Used for: holding 240-point inertialPoints and earthAdjustedPoints polylines; public struct currently only instantiated internally]`
- `AOSSysLog` & `AOSLog` `[Used for: timestamped network/interaction entries appended to AOSUniverse.shared.sysLog]`

### Bidirectional & Shared Domain Catalog Types
- `AOSBody` `[Used for: primary celestial body entity carrying ID/NORAD ID, AOSType, parent, ephemeris arrays, Keplerian orbit elements, framing radius, and optional SwiftHorizons TargetProperties]` `[BIDIRECTIONAL - review candidate: emitted by AOSEarthSatManager.load/search/hit-test and passed back into focusNode, orbit overlays, inspector queries, and downloadAssetModel]`
  - `earthSatId()` `[Used for: adding 1,000,000,000 (10e8) when type == .EarthSat to avoid Horizons ID collisions]`.
- `AOSEarthSatCategory` `[Used for: 11 mission classes (station..otherPayload) with 16-bit GPU bitMask]` & `AOSEarthSatOrbitalRegime` `[Used for: LEO/MEO/GEO/HEO shell classification]` & `AOSEarthSatBandMask` `[Used for: 9-bit ITU HF..Ka frequency OptionSet]`.
- **Passive Shared Catalog Types:** `AOSStar` & `SpectralType` `[Used for: Hipparcos/HD star metadata and spectral brightness]`, `AOSMb` `[Used for: major body distance/radius state]`, `AOSConstellation` `[Used for: constellation distance & line index]`, `AOSBlackHole` `[Used for: black hole distance/radius]`, `AOSBoundingBox` `[Used for: typed bounding marker]`, `AOSGreek` `[Used for: Greek letter mapping]`, `SelectorType` `[Used for: 12 HUD reticle styles and RGB colors]`, `AOSUniverseCollection` `[Used for: CLI collection argument enum]`, `FilterCombinations` `[Used for: telescope filter lists]`, `AssetPayload` / `Texture` / `AssetQuality` / `MaterialQuality` `[Used for: multi-resolution asset manifests]`, `AOSPayload` (`Payload`) / `AOSAsset` / `Manifest` / `ManifestEntry` `[Used for: download progress containers and manifest.json serialization]`.

## 4. SceneKit (`SCNNode`) & Logical Node Map

```mermaid
flowchart TD
    HostRoot["Host SCNScene.rootNode (or SolarSystem -> Earth)"]
    Container["NEOS / Earth_NEOs (Host-supplied containerNode, or auto-created under Earth)"]
    Cloud["EarthSatelliteCloudNode (1 draw-call Metal 64^3 voxel quad mesh, renderingOrder 20)"]
    AnchorA["AOSEarthSatFocusAnchorA (renamed to focused body.name; ping-pong gimbal anchor A)"]
    GeomA["<body.name>_geometry (invisible SCNSphere, opacity 0, camera framing radius)"]
    AnchorB["AOSEarthSatFocusAnchorB (renamed to focused body.name; ping-pong gimbal anchor B)"]
    GeomB["<body.name>_geometry (invisible SCNSphere, opacity 0, camera framing radius)"]
    Overlay["SelectedSatelliteOrbitOverlay (mounted only while orbit trails active)"]
    Inertial["InertialOrbitLine (240-pt ECI gold gradient .line mesh, renderingOrder 18)"]
    Adjusted["EarthAdjustedOrbitLine (240-pt ground-track orange gradient .line mesh, renderingOrder 18)"]

    HostRoot --> Container
    Container --> Cloud
    Container --> AnchorA
    AnchorA --> GeomA
    Container --> AnchorB
    AnchorB --> GeomB
    Container --> Overlay
    Overlay --> Inertial
    Overlay --> Adjusted
```

| Logical Entity | Physical `SCNNode` | Owner | Coordinate Space | Hit-Test Method | Camera Attachment Support |
| :--- | :--- | :--- | :--- | :--- | :--- |
| 19,000+ tracked Earth satellites (49 `64³` voxel templates) | `EarthSatelliteCloudNode` (1 shared node, double-buffered `SCNGeometry` A/B) | Module (`EarthSatelliteRenderer`), mounted in `load()`, removed in `unload()` | Parent-local (`NEOS` / `Earth_NEOs`: `.temeZNorth` if `"SolarSystem"` root exists, else `.ecefYNorth`) | `AOSEarthSatManager.identifyBody(along:)` analytical cone/ray (`SCNView.hitTest` unsupported on GPU-expanded billboards) | Not directly (represents entire catalog); call `focusNode(for:)` instead. |
| Currently focused satellite (plus previous hop anchor) | `AOSEarthSatFocusAnchorA` / `B` + child `<body.name>_geometry` | Module (`AOSEarthSatManager`), mounted in `load()`, updated at 60 Hz in `update(atTime:)` | Parent-local (`NEOS` / `Earth_NEOs`) | Excluded from `SCNView.hitTest` (`opacity = 0`); KVC-tagged with `"type"` & `"EarthSat"` | **Yes — primary camera gimbal parent.** Alternates A/B across target hops to preserve world-space transition continuity; child `_geometry` sphere provides framing radius. |
| Focused satellite orbital trajectories (ECI & ground-track) | `SelectedSatelliteOrbitOverlay` -> `InertialOrbitLine`, `EarthAdjustedOrbitLine` | Module (`AOSEarthSatManager`), rebuilt on focus/toggle, removed on unfocus/`unload()` | Parent-local (`NEOS` / `Earth_NEOs`) | None (visual overlay, `writesToDepthBuffer = false`) | No. |
| Unpacked 3D body models (`AOSUniverse.shared`) | Returned `[SCNScene]` root children | Caller (module returns detached `SCNScene`) | Caller-defined | Standard SceneKit `hitTest` once mounted | Direct `SCNNode` parenting by caller. |

## 5. Memory, Storage & Lifecycle Footprint
- **RAM (`AOSEarthSatManager` — ~7.8 MB steady for 19,000 satellites + 12.85 MB transient RLE decode):**
  - `VoxelSatelliteBlueprints`: `148.8 KB` Base64 RLE constant in binary; expands to a transient `12.85 MB` `[UInt8]` buffer (`49 × 64³`) for `< 2 ms` during `makeAtlasTexture` and is freed immediately after upload.
  - `EarthSatelliteBatchPropagator`: contiguous `elsetrec`, epoch JDs, mean motions, `[Int: Int]` NORAD map, and `CompactSatRecord` array (~4.8 MB; reported in `telemetry.propagatorRAMBytes`).
  - `EarthSatelliteRenderer` CPU compact buffers: double-buffered `UnsafeMutablePointer` arrays (`compactPositionsA/B`, `compactVelocitiesA/B`, `compactSpeedsA/B` — ~1.2 MB).
  - `[AOSBody]` & `[Int: AOSBody]` lookup cache on `AOSEarthSatManager` (~1.8 MB).
- **GPU / Metal (`storageModeShared` — ~21.9 MB for 19,000 satellites at default `64³`, or ~9.2 MB at `32³`):**
  - Folded 2D Slice Voxel Atlas `MTLTexture` (`.r8Unorm`, 49 templates + coarse MIP): **27 KB** (`.tier8`), **220 KB** (`.tier16`), **1,764 KB raw / ~2.08 MB allocated** (`.tier32`), or **13.78 MB raw / 14.78 MB allocated** (`.tier64`, default).
  - Double-buffered dynamic quad vertex buffers (`dynamicBufferA/B`, `4 × 32 B/sat × 2` ≈ 4.86 MB), static attribute buffer (`staticBuffer`, `4 × 24 B/sat` ≈ 1.82 MB), and `UInt32` index buffer (`6 × 4 B/sat` ≈ 0.46 MB).
- **Disk / SQLite:**
  - `Application Support/AOSUniverse/CelesTrakCache/`: `gp_group_active.csv`, `gp_group_last30days.csv`, `gp_name_rocket_bodies.csv` (TTL-cached GP catalogs).
  - `Documents/satellites/earthSatReference.sqlite3` (or custom `sqliteReferenceURL`): WAL-mode SQLite DB with `satcat_meta`, `sat_transmitters`, and `sat_reference_sync` tables.
  - `Documents/<type>/models/<id>/` & `Documents/<assetPath>/`: unzipped `.scn`/`.obj`/`.jpg` models and `manifest.json`-tracked media from `AOSUniverse.shared`.
- **Teardown (`unload(purgeRAMCatalog:)`):** Cancels the 3 Hz SGP4 `Task`, removes cloud/anchor/orbit `SCNNode`s, deallocates CPU compact pointers, and releases all `MTLBuffer`s and `MTLTexture`. Passing `purgeRAMCatalog: true` additionally frees `propagator` and `[AOSBody]` RAM caches.

## 6. Integration Gotchas
- **Required Call Order & Scene Lighting:** Mount `"SolarSystem"`, `"Earth"`, `"Earth_geometry"` (`SCNSphere`), and `"Sun"` (plus at least one directional/omni `SCNLight` and ambient `SCNLight` so SceneKit's `.blinn` shader compiler keeps all 6 UV varying channels active) **before** calling `await manager.load(in: scene)`. `load` inspects `"SolarSystem"` once to select `.temeZNorth` (`Regulus`, fallback `R = 6.371`) vs. `.ecefYNorth` (`AOSPlanetViewer`, fallback `R = 2.0`).
- **60 Hz Per-Frame Hook Required:** Call `manager.update(atTime: time, simulationDate: simDate)` inside `SCNSceneRendererDelegate.renderer(_:updateAtTime:)` so GPU velocity extrapolation and the focused camera anchor move smoothly between 3 Hz SGP4 ticks.
- **Threading & Actor Rules:** `load(in:...)` is `@MainActor`; all other `AOSEarthSatManager` methods are `nonisolated` and synchronized via `NSLock`.
- **External Type Leakage & Legacy `AOSUniverse.shared`:** `AOSBody` exposes `SwiftHorizons.MB` / `TargetProperties` and `load(...)` exposes `SwiftCelesTrak.CelesTrakTarget`. In `AOSUniverse.shared`, prefer `await downloadAssetModel(bodies:progressLabel:)` and do **not** call `getBodyModel(...)` (broken `self.models.removeFirst()` queue).

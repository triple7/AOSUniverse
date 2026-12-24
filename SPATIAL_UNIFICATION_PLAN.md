# Unified Spatial Picking & Tactile Target Architecture Plan

This document captures:
1. **Architectural Audit & Follow-Up Q&A Notes** from the `dev/earthSatVoxels` integration across `AOSUniverse` and `AI_Regulus` (`Astreos`).
2. **Phase 1 Engineering Plan — Unified Spatial Picking (`AOSSpatialCoordinator` / `AOSSpatialQueryable`)** across all celestial object types (Planets, Moons, Sun, Stars, Asteroids, Black Holes, Exoplanets, Constellations, GPU-voxel EarthSats, and future GPU-instanced catalogs such as Gaia and DESI octrees).
3. **Phase 2 Engineering Plan — Unified Tactile & Selection Target State (`AOSSpatialTargetID`)** eliminating the split between `SCNNode`-backed and GPU-buffer-backed celestial objects in `AI_Regulus`.

---

## Part I: Architectural Audit & Q&A Notes (`dev/earthSatVoxels`)

### 1. How `AOSSpatialRay` & `AOSSpatialQueryable` Work (and Current Scope)

Defined in `Sources/AOSUniverse/EarthSat/AOSSpatialQueryable.swift` and implemented by `AOSEarthSatManager` in `Sources/AOSUniverse/EarthSat/AOSEarthSatManager.swift`:

* **Why it was introduced:** Prior to `dev/earthSatVoxels`, `Regulus` created thousands of individual `SCNNode` instances with `SCNBox` collider geometries so `SCNView.hitTest` and `SCNNode.hitTestWithSegment` could intersect Earth satellites. The 32×32×32 voxel EarthSat subsystem renders all ~19,160 satellites in **1 GPU draw call** directly from Metal buffers, meaning zero per-satellite `SCNNode` colliders exist in SceneKit's scene graph.
* **How `AOSSpatialRay` constructs rays without `C3DSceneLock`:**
  * **Bore-sight mode (`AOSSpatialRay(boreSightOf:coneHalfAngleDegrees:)`):** Reads `cameraNode.simdWorldTransform` directly—extracting column 3 as `worldOrigin`, negated column 2 as `worldDirection` (local `-Z`), and computing `maxConeHalfAngleRadians` (~1.4°–3.2° scaled from `camera.fieldOfView`). Safe to call at 60–120 Hz inside `renderer(_:updateAtTime:)` without locking SceneKit.
  * **Screen-unprojection mode (`AOSSpatialRay(screenPoint:viewportSize:isViewFlipped:cameraNode:tapToleranceDegrees:)`):** Maps a 2D touch coordinate `(x, y)` to Normalized Device Coordinates `[-1, 1]`, divides by `m11` and `m22` of `camera.projectionTransform(withViewportSize:)`, and transforms into world space via `cameraNode.presentation.simdWorldTransform`—bypassing `SCNView.hitTest` and `SCNView.unprojectPoint`.
* **How `AOSEarthSatManager.identifyBody(along:)` resolves hits (`< 0.15 ms`):**
  1. Transforms the world ray into the `NEOS` container node's local space.
  2. Runs an analytical ray-sphere intersection (`raySphereFirstHit`) against Earth (`radius = earthSceneRadius * 0.995`) when the Earth globe is visible, rejecting any satellite behind Earth (`tAlong > earthHitT`).
  3. Scans the active Metal snapshot `(pos + vel * clampedDt)` across visible satellites (respecting category bitmasks, RF band masks, and `allowedNoradIDs`), computing angular offset `atan2(perpDist, tAlong)` against `hullAngularRad + maxConeHalfAngleRadians` (matching the exact apparent hull size in `SatelliteVoxelShaders.swift`) and returning an `AOSSpatialHit`.
* **Current limitation (EarthSat-only conformance):**
  * Although `AOSSpatialQueryable` was designed as a universal picking protocol, **`AOSEarthSatManager` is currently the only conforming provider**.
  * Planets, Moons (`NaturalSat`), Sun, Stars, Asteroids, Black Holes, Exoplanets, and Constellations in `AI_Regulus` still go through three separate legacy SceneKit paths:
    * **Bore-sight Major Body tracking:** `trackMBs()` (`ViewController.swift`) loops over `trackableMBs: [SCNNode]` using dot-product angles (`angle < FOV / 2`).
    * **Bore-sight Constellation tracking:** `identifyAOSBody()` (`view+Mb.swift`) calls `space.rootNode.hitTestWithSegment(...)` against `constellationBBitmask` and samples `assets.constellationImage` UV pixel indices.
    * **Screen tap, double-tap hop, and long-press tactile touch:** Queries `earthSatManager.identifyBody(along:)` first and separately queries `sceneView.hitTest(..., categoryBitMask: touchHapticBitmask)` (`control+camera.swift`, `HapticControls.swift`).

---

### 2. Why `skyObject` and `touchedEarthSatNoradID` Both Existed

* **Feature served — Long-Press Tactile Exploration (`haptic mode`):**
  * Triggered by a 0.75s single-finger long-press and drag (`longPress(_:)` in `control+interact.swift` -> `touchObject(_:isInitialPress:)` in `HapticControls.swift`).
  * While dragging across the sky, `UILongPressGestureRecognizer` fires `.changed` at 60–120 Hz:
    * **Continuous feedback** (CoreHaptics `intensity`/`sharpness` modulation and `spaceTouchImage` pixel brightness sonification) updates on every `.changed` tick.
    * **One-shot object entry announcement** (`announceTouchedObject`: HUD console queue readout, soft impact haptic, `"impacted3"` spatial interface cue, Leah TTS speech readout, and `UIAccessibility.post(notification: .announcement, ...)`) must fire **only once when the finger first enters a new object**.
* **Why two variables existed:**
  * `skyObject: SCNNode?` (`ViewController.swift`) existed prior to `dev/earthSatVoxels` to latch whichever `SCNNode` (Star, Planet, Moon, Black Hole) was under the user's finger.
  * Because GPU-voxel EarthSats no longer have individual `SCNNode`s, an `AOSSpatialHit` could not be stored in `skyObject: SCNNode?`. As a stopgap, `touchedEarthSatNoradID: Int?` was added alongside `skyObject`, requiring `HapticControls.swift` and `control+interact.swift` to manually clear one property whenever setting the other.
* **Architectural conclusion:**
  * Every celestial entity—whether backed by an `SCNNode` or by an index in a single-draw-call GPU buffer—should share **one unified target identity and hit representation**, removing all per-type state duplication.

---

### 3. Effects of `overlay.scene.isAccessibilityElement = false` (Status: Left As-Is For Now)

In `AI_Regulus`:
* `overlay.scene` is a full-screen SpriteKit `SKScene` mounted on `sceneView.overlaySKScene` (`ViewController.swift`).
* `setupAccessibility()` (`control+setup.swift`) configures `sceneView` as:
  ```swift
  sceneView.isAccessibilityElement = true
  sceneView.accessibilityTraits = .allowsDirectInteraction
  sceneView.accessibilityLabel = "viewPort"
  ```
* **Effects of changing `overlay.scene.isAccessibilityElement` from `true` to `false` (`Overlay.swift`):**
  1. **Unblocks VoiceOver direct-touch gesture pass-through:** When `overlay.scene.isAccessibilityElement` was `true`, the full-screen `SKScene` exposed itself to UIKit Accessibility as an opaque leaf element with **no `accessibilityLabel` and no `.allowsDirectInteraction` trait** (and was mounted during `viewDidLoad`, before `setupAccessibility()` runs after star/audio initialization). If VoiceOver hit-testing resolved to `overlay.scene`, VoiceOver intercepted touches instead of passing direct single-finger taps, swipes, and the 0.75s tactile `longPress` through to `sceneView`. Setting `overlay.scene.isAccessibilityElement = false` prevents `overlaySKScene` from shadowing `sceneView`'s `.allowsDirectInteraction` viewport.
  2. **Child `SKLabelNode` accessibility nuance (for future work):** Setting `isAccessibilityElement = true` on a parent `SKScene` hides all child `SKNode`s from Accessibility (nullifying `makeLabelAccessible(_:)` on HUD labels in `Overlay+labels.swift`). However, even with `overlay.scene.isAccessibilityElement = false`, because the host `sceneView.isAccessibilityElement` remains `true`, VoiceOver treats the entire `sceneView` as a single `"viewPort"` leaf—so HUD `SKLabelNode`s (`RA`, `DEC`, `ALT`, `AZ`, `console`) are still not individually swipe-focusable.
  3. **VoiceOver OFF:** No impact on rendering, SpriteKit pausing, or standard UIKit touch delivery.
  4. **Decision:** Keep `overlay.scene.isAccessibilityElement = false` and `sceneView` `.allowsDirectInteraction` unchanged for now; revisit container `accessibilityElements` only if separate VoiceOver swipe focus for HUD readout labels is desired later.

---

## Part II: Phase 1 Plan — Unified Spatial Picking (`AOSUniverse` + `AI_Regulus`)

### 1. Promote & Generalize Spatial Types in `AOSUniverse`

Move `Sources/AOSUniverse/EarthSat/AOSSpatialQueryable.swift` to `Sources/AOSUniverse/Spatial/` and expand the spatial model so every `AOSType` produces the same `AOSSpatialHit` structure:

```swift
// Sources/AOSUniverse/Spatial/AOSSpatialTarget.swift

import Foundation
import SceneKit
import simd

/// Universal value-typed identity for any celestial entity (SCNNode-backed or GPU-instanced).
public struct AOSSpatialTargetID: Hashable, Codable, Sendable {
    public let type: AOSType
    public let id: Int
    public let name: String

    public init(type: AOSType, id: Int, name: String) {
        self.type = type
        self.id = id
        self.name = name
    }
}

/// Strongly-typed domain payload attached to an `AOSSpatialHit`, eliminating untyped KVC `value(forKey:)` casts.
public enum AOSSpatialPayload: Sendable {
    case body(AOSBody)
    case majorBody(AOSMb, body: AOSBody?)
    case star(AOSStar, hasExoplanets: Bool)
    case constellation(AOSConstellation)
    case blackHole(AOSBlackHole)
    case exoplanet(name: String, hostStarID: Int?)
}
```

Update `AOSSpatialHit` (keeping backward-compatible `body: AOSBody?` convenience accessor so existing callers compile smoothly during migration):

```swift
// Sources/AOSUniverse/Spatial/AOSSpatialQueryable.swift

public struct AOSSpatialHit: Sendable {
    public let targetID: AOSSpatialTargetID
    public let payload: AOSSpatialPayload
    public let worldPosition: SIMD3<Float>
    public let localPosition: SIMD3<Float>
    public let angularDistanceDegrees: Float
    public let rangeSceneUnits: Float
    public let altitudeKm: Float

    /// Convenience accessor when payload carries an `AOSBody`.
    public var body: AOSBody? {
        switch payload {
        case .body(let b): return b
        case .majorBody(_, let b): return b
        default: return nil
        }
    }
}

public protocol AOSSpatialQueryable: Sendable {
    /// Analytical or hybrid ray-cone query returning the highest-priority / closest hit along `ray`.
    func identifyBody(
        along ray: AOSSpatialRay,
        excluding excludedTarget: AOSSpatialTargetID?
    ) -> AOSSpatialHit?

    /// Resolves (or materializes on demand) an `SCNNode` anchor suitable for camera orbit gimbals
    /// (`createSolarTargetOrbitSystem` / `changeTargetOrbit`).
    /// - For node-backed bodies (Planets, Moons, Stars), returns the persistent logical `SCNNode`.
    /// - For GPU-instanced bodies (`AOSEarthSatManager`, future Gaia/DESI clouds), positions and returns
    ///   the lightweight A/B gimbal anchor node.
    @MainActor
    func focusNode(for targetID: AOSSpatialTargetID) -> SCNNode?
}
```

### 2. Build `AOSSpatialCoordinator` (`Sources/AOSUniverse/Spatial/AOSSpatialCoordinator.swift`)

Create a thread-safe composite `AOSSpatialCoordinator: AOSSpatialQueryable` that queries all registered spatial providers for a given `AOSSpatialRay` and arbitrates hits deterministically:

1. **Registered Providers:**
   * **`AOSEarthSatManager`** — GPU 32³ voxel satellite provider (`< 0.15 ms` analytical snapshot scan with Earth-sphere occlusion).
   * **`AOSSceneCelestialSpatialProvider`** — Unified spatial provider for Solar System Major Bodies (`Planet`, `NaturalSat`, `Satellite`, `Asteroid`), `Star` billboards, `BlackHole`s, `Exoplanet`s, and (for bore-sight queries) `Constellation` sky-sphere lookup:
     * Maintains a lock-free or snapshot-synced registry of active scene body transforms, bounding radii, visibility flags (`objectVisibility`), and typed `AOSSpatialPayload` values—eliminating untyped `SCNNode.value(forKey:)` force-casts and avoiding `C3DSceneLock` stalls during 60 Hz bore-sight tracking.
     * For **Star billboards (`SCNPlane`)**: preserves the radial disc check (`plane.width * 0.35 > localHitOffset`) so transparent billboard corners never trigger false star hits during tactile exploration.
     * For **Constellations**: evaluates `skyMap` sphere intersection and UV lookup into the constellation index map only when no foreground body (`EarthSat`, `Planet`, `NaturalSat`, `Star`, `BlackHole`) is hit along the bore-sight cone.
   * **Future GPU Cloud Providers:** `AOSGaia` star fields and `AOSOctans` DESI extragalactic octrees register directly with `AOSSpatialCoordinator` without touching gesture or HUD controller files.

2. **Hit Arbitration & Occlusion Rules:**
   * Filter out hidden object categories via unified visibility mask (`allowedTypes: Set<AOSType>`).
   * When multiple providers return a hit within `ray.maxConeHalfAngleRadians`:
     * Foreground opaque spheres (Earth, Moon, Planets) occlude background hits whose `rangeSceneUnits` exceeds the foreground sphere intersection distance.
     * Among unoccluded hits, arbitrate by normalized angular proximity + depth tie-breaker (matching the existing tactile front-most rule `satHit.rangeSceneUnits <= scnDist`, generalized across all `AOSType`s).

---

## Part III: Phase 2 Plan — Unified Tactile & Selection Target State (`AI_Regulus`)

### 1. Replace `skyObject` & `touchedEarthSatNoradID` with Single Unified State

In `Regulus/Regulus/ViewController.swift`:
* **Remove:**
  * `internal var skyObject: SCNNode?`
  * `internal var touchedEarthSatNoradID: Int?`
* **Add:**
  * `internal lazy var spatialCoordinator = AOSSpatialCoordinator()`
  * `internal var latchedTactileTarget: AOSSpatialTargetID?`

### 2. Unify All Six Picking & Tactile Call Sites in `AI_Regulus`

| Interaction Path | Current Files | Unified Implementation |
| :--- | :--- | :--- |
| **1. 60 Hz Bore-Sight Reticle Tracking** | `ViewController.swift` (`trackMBs()`), `view+Mb.swift` (`identifyAOSBody()`) | Single `spatialCoordinator.identifyBody(along: AOSSpatialRay(boreSightOf: listener))` query per throttled tick; Major Body proximity scaling (`runScaleAnimation`) driven from the provider's SIMD transform snapshot while hit locking (`currentBody` / `currentConstellation`) comes from one unified `AOSSpatialHit`. |
| **2. Single-Tap Object Readout** | `control+camera.swift` (`selectTarget(_:)`) | Construct `AOSSpatialRay(screenPoint:...)`, call `spatialCoordinator.identifyBody(along: ray, excluding: activeTargetID)`, and dispatch unified HUD/audio readout from `hit.payload`. |
| **3. Double-Tap Focus & Target Hop** | `control+camera.swift` (`focusToTarget(_:)`) | Query `spatialCoordinator.identifyBody(along: ray, excluding: activeTargetID)` and resolve `nextAnchor = spatialCoordinator.focusNode(for: hit.targetID)` uniformly for Planets, Moons, and GPU-voxel EarthSats. |
| **4. Constellation-State Star Tap & Focus** | `control+camera.swift` (`selectStarTarget(_:)`, `focusToStarTouched(_:)`) | Query `spatialCoordinator` filtered to `[.Star, .Exoplanet]`, reading `.star(let starParams, _)` directly from `hit.payload` with zero `SCNNode` KVC casts. |
| **5. Long-Press Tactile Lifecycle** | `control+interact.swift` (`longPress(_:)`) | Reset only `latchedTactileTarget = nil` on `.began`, `.ended`, `.cancelled`, and `.failed`. |
| **6. Continuous Tactile Exploration** | `HapticControls.swift` (`touchObject(_:isInitialPress:)`) | Single `spatialCoordinator.identifyBody(along: ray)` call: if `hit.targetID != latchedTactileTarget`, update `latchedTactileTarget = hit.targetID` and fire `announceTouchedObject(...)` once; modulate CoreHaptics `(intensity, sharpness)` and `touchImage(magnitude:)` via a single `switch hit.payload`. |

### 3. Unified `touchObject` Flow (`HapticControls.swift`)

```swift
internal final func touchObject(_ gesture: UIGestureRecognizer, isInitialPress: Bool = false) {
    let touchPoint = gesture.location(in: sceneView)
    guard let pov = sceneView.pointOfView,
          let ray = AOSSpatialRay(
              screenPoint: touchPoint,
              viewportSize: sceneView.bounds.size,
              isViewFlipped: true,
              cameraNode: pov,
              tapToleranceDegrees: 2.1
          ),
          let hit = spatialCoordinator.identifyBody(along: ray, excluding: nil) else {
        latchedTactileTarget = nil
        pauseHapticVibration()
        return
    }

    if latchedTactileTarget != hit.targetID {
        latchedTactileTarget = hit.targetID
        let extraWords = hit.tactileAnnouncementExtras()
        if hit.hasExoplanets {
            loadInterface("exoExists")
        }
        announceTouchedObject(hit.spokenDisplayName, extraWords: extraWords, isInitialPress: isInitialPress)
        if hit.targetID.type == .Star {
            NotificationCenter.default.post(name: checkStarNotification, object: hit.targetID.name)
        }
    }

    let haptics = computeTactileHaptics(for: hit, atViewPoint: touchPoint)
    editHapticParameters(intensity: haptics.intensity, sharpness: haptics.sharpness)
    if let sonificationMagnitude = haptics.sonificationMagnitude {
        touchImage(magnitude: sonificationMagnitude)
    }
}
```

---

## Part IV: Verification Criteria for Implementation

1. **Unit Tests (`AOSUniverseTests`):**
   * Synthetic ray-picking tests covering `AOSSpatialCoordinator` arbitration across co-located `AOSEarthSatManager` satellites, planetary spheres (including Earth/Moon occlusion of background satellites and stars), star billboard radial bounds, and `excludedTarget` hop filtering.
   * Round-trip `Hashable` / `Codable` tests for `AOSSpatialTargetID`.
2. **Performance Budget:**
   * Bore-sight and touch `spatialCoordinator.identifyBody(along:)` queries complete in `< 0.25 ms` on A-series/M-series devices with 19,000+ active EarthSats, 88 constellations, Major Bodies, and stars loaded, with zero `C3DSceneLock` contention on the render thread.
3. **Interactive & VoiceOver Tactile Verification (`AI_Regulus`):**
   * Dragging a single finger in 0.75s tactile mode smoothly transitions across Stars, Planets, Moons, and GPU-voxel EarthSats—announcing each newly entered object exactly once via HUD console, Leah TTS, and VoiceOver `.announcement`, pausing vibration cleanly over empty sky, and supporting double-tap hops across targets.

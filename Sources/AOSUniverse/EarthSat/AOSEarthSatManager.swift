//
//  AOSEarthSatManager.swift
//  AOSUniverse
//

import Foundation
import Metal
import SceneKit
@preconcurrency import SwiftCelesTrak
import simd

/// Detailed snapshot for an inspected / focused Earth satellite (used by HUDs and `DescriptionsTableViewController`).
public struct AOSEarthSatInspectorDetail: Sendable, Equatable {
    public let body: AOSBody
    public let noradID: Int
    public let objectName: String
    public let internationalDesignator: String
    public let category: AOSEarthSatCategory
    public let orbitalRegime: AOSEarthSatOrbitalRegime
    public let objectTypeLabel: String
    public let voxelModelLabel: String
    public let owner: String
    public let launchDate: String
    public let altitudeKm: Float
    public let speedKmS: Float
    public let apogeeKm: Float
    public let perigeeKm: Float
    public let inclinationDeg: Float
    public let periodMinutes: Float
    public let rcsSquareMeters: Float
    public let frequencyBands: AOSEarthSatBandMask
    public let frequencySourceBadge: String
    public let transmitterSummaries: [String]
}

/// Unified single-draw-call `32x32x32` 3D voxel Earth satellite subsystem for `Regulus` (`AI_Regulus`) and `AOSPlanetViewer`.
///
/// - Renders 19,000+ satellites (including Starlink, OneWeb, rocket bodies, stations, GNSS, weather, CubeSats) in 1 draw call.
/// - Conforms to `AOSSpatialQueryable` for zero-collider-node analytical ray/cone picking (`< 0.15 ms`).
/// - Provides a dedicated `focusAnchorNode` updated at 60 Hz so `Regulus` camera orbit gimbals parent directly onto a live `SCNNode`.
public final class AOSEarthSatManager: AOSSpatialQueryable, @unchecked Sendable {

    private let stateLock = NSLock()
    private let sqliteStore: SatelliteReferenceSQLiteStore

    private var renderer: EarthSatelliteRenderer?
    private var propagator: EarthSatelliteBatchPropagator?
    private var propagationTask: Task<Void, Never>?

    private weak var hostScene: SCNScene?
    private weak var earthNode: SCNNode?
    private weak var earthGeometryNode: SCNNode?
    private weak var sunNode: SCNNode?
    private weak var neosContainerNode: SCNNode?

    private let focusAnchorNodeA: SCNNode
    private let focusAnchorNodeB: SCNNode
    private var activeAnchorIsA: Bool = true
    private var activeFocusAnchor: SCNNode { activeAnchorIsA ? focusAnchorNodeA : focusAnchorNodeB }
    private var orbitOverlayNode: SCNNode?

    private var earthSceneRadius: Float = 2.0
    private var coordinateFrame: EarthCoordinateFrame = .ecefYNorth
    private var bodiesArray: [AOSBody] = []
    private var bodiesByNorad: [Int: AOSBody] = [:]
    private var allowedNoradSet: Set<Int>?

    private var focusedNoradID: Int?
    private var focusedIndex: Int?
    private var isOrbitVisibleForFocused: Bool = false
    private var showInertialOrbitFlag: Bool = true
    private var showEarthAdjustedOrbitFlag: Bool = true
    private var latestSimulationDate: Date?

    private var _renderConfig: AOSEarthSatRenderConfig
    private var _telemetry: AOSEarthSatTelemetry = AOSEarthSatTelemetry()

    /// Optional explicit world-space Sun direction vector override (when `nil`, auto-discovered from scene `"Sun"` / light nodes).
    public var sunDirectionOverride: SIMD3<Float>?

    public var renderConfig: AOSEarthSatRenderConfig {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _renderConfig
    }

    public var telemetry: AOSEarthSatTelemetry {
        stateLock.lock()
        var snap = _telemetry
        let rend = renderer
        let prop = propagator
        stateLock.unlock()

        if let rend {
            snap.smoothedFPS = rend.currentSmoothedFPS()
            snap.voxelVRAMBytes = rend.voxelAtlasAllocatedBytes
            snap.metalBufferBytes = rend.metalVertexAndIndexBufferBytes + rend.cpuCompactBufferBytes
        }
        if let prop {
            snap.propagatorRAMBytes = prop.estimatedMemoryBytes
        }
        return snap
    }

    public var loadedBodies: [AOSBody] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return bodiesArray
    }

    public var isLoaded: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return renderer != nil && propagator != nil && !bodiesArray.isEmpty
    }

    public init(
        sqliteReferenceURL: URL? = nil,
        initialConfig: AOSEarthSatRenderConfig = AOSEarthSatRenderConfig()
    ) {
        self.sqliteStore = SatelliteReferenceSQLiteStore(databaseURL: sqliteReferenceURL)
        self._renderConfig = initialConfig

        let anchorA = SCNNode()
        anchorA.name = "AOSEarthSatFocusAnchorA"
        let anchorB = SCNNode()
        anchorB.name = "AOSEarthSatFocusAnchorB"
        self.focusAnchorNodeA = anchorA
        self.focusAnchorNodeB = anchorB
    }

    deinit {
        propagationTask?.cancel()
        renderer?.teardownAllResources()
    }

    // MARK: - Scene Discovery & Async Catalog Load

    @MainActor
    @discardableResult
    public func load(
        in scene: SCNScene,
        containerNode: SCNNode? = nil,
        cachedTargets: [CelesTrakTarget] = [],
        lastUpdatedJD: Double = 0.0,
        orbitTTLHours: Double = 2.0,
        forceRefresh: Bool = false
    ) async throws -> AOSEarthSatLoadResult {
        unload(purgeRAMCatalog: false)

        updateTelemetry {
            $0.isLoading = true
            $0.statusMessage = "Loading CelesTrak orbital catalog..."
        }

        // 1. Auto-discover host scene topology, Earth radius, Sun node, and coordinate frame
        let solarSystemRoot = scene.rootNode.childNode(withName: "SolarSystem", recursively: false)
        let discoveredEarth = scene.rootNode.childNode(withName: "Earth", recursively: true)
        let discoveredEarthGeom = discoveredEarth?.childNode(withName: "Earth_geometry", recursively: true)
            ?? scene.rootNode.childNode(withName: "Earth_geometry", recursively: true)
        let discoveredSun = Self.discoverSunOrLightNode(in: scene)

        let detectedRadius: Float = {
            if let sphere = discoveredEarthGeom?.geometry as? SCNSphere {
                return Float(sphere.radius)
            }
            if let sphere = discoveredEarth?.geometry as? SCNSphere {
                return Float(sphere.radius)
            }
            return (solarSystemRoot != nil) ? 6.371 : 2.0
        }()

        let detectedFrame: EarthCoordinateFrame = (solarSystemRoot != nil) ? .temeZNorth : .ecefYNorth

        let mountContainer: SCNNode = {
            if let explicit = containerNode {
                return explicit
            }
            let parent = discoveredEarth ?? scene.rootNode
            if let existing = parent.childNode(withName: "Earth_NEOs", recursively: false) {
                return existing
            }
            let created = SCNNode()
            created.name = "Earth_NEOs"
            parent.addChildNode(created)
            return created
        }()

        // 2. Determine whether caller's cached targets are fresh or fetch CelesTrak GP CSVs
        let nowDate = Date()
        let nowJD = EarthSatelliteBatchPropagator.dateToJulianDate(nowDate)
        let ttlDays = max(0.05, orbitTTLHours) / 24.0
        let callerCacheFresh = !forceRefresh
            && cachedTargets.count >= 10_000
            && lastUpdatedJD > 0.0
            && (nowJD - lastUpdatedJD) < ttlDays

        let currentCfg = renderConfig
        let targets: [CelesTrakTarget]
        let usedCache: Bool
        let refreshedOut: [CelesTrakTarget]?
        let refreshedJDOut: Double?

        if callerCacheFresh {
            targets = cachedTargets
            usedCache = true
            refreshedOut = nil
            refreshedJDOut = nil
        } else {
            let fetched = try await CelesTrakFetchHelper.fetchCatalogTargets(
                includeRecentLaunches: currentCfg.includeRecentLaunches,
                includeRocketBoosters: currentCfg.includeRocketBoosters,
                orbitTTLSeconds: max(300.0, orbitTTLHours * 3_600.0),
                forceRefresh: forceRefresh
            )
            targets = fetched.targets
            usedCache = fetched.usedDiskCache
            refreshedOut = fetched.usedDiskCache ? nil : fetched.targets
            refreshedJDOut = fetched.usedDiskCache ? nil : nowJD
        }

        updateTelemetry {
            $0.statusMessage = "Initializing SGP4 & \(currentCfg.voxelTier.dimensionsLabel) voxel atlas (\(targets.count) objects)..."
        }

        // 3. Classify & initialize SGP4 off the main actor
        let store = self.sqliteStore
        let built = await Task.detached(priority: .userInitiated) { () -> (
            propagator: EarthSatelliteBatchPropagator,
            bodies: [AOSBody],
            bodyMap: [Int: AOSBody],
            catCounts: [AOSEarthSatCategory: Int]
        ) in
            let refSnap = store.loadSnapshot()
            var enriched: [EnrichedSatellite] = []
            enriched.reserveCapacity(targets.count)
            for t in targets {
                let satcat = refSnap.satcatByNorad[t.NORAD_CAT_ID]
                let bands = refSnap.verifiedBandsByNorad[t.NORAD_CAT_ID]
                enriched.append(SatelliteClassifier.classify(target: t, satcat: satcat, verifiedBands: bands))
            }

            let prop = EarthSatelliteBatchPropagator(satellites: enriched)
            var bodies: [AOSBody] = []
            bodies.reserveCapacity(prop.count)
            var bMap: [Int: AOSBody] = [:]
            bMap.reserveCapacity(prop.count)
            var counts: [AOSEarthSatCategory: Int] = [:]

            for rec in prop.records {
                let b = SatelliteClassifier.makeAOSBody(from: rec, earthSceneRadius: detectedRadius)
                bodies.append(b)
                bMap[rec.noradID] = b
                counts[rec.category, default: 0] += 1
            }
            return (prop, bodies, bMap, counts)
        }.value

        guard let mtlDevice = MTLCreateSystemDefaultDevice() else {
            updateTelemetry {
                $0.isLoading = false
                $0.statusMessage = "Metal GPU unavailable"
            }
            return AOSEarthSatLoadResult(bodies: [])
        }

        // 4. Build GPU single-draw-call voxel renderer & run initial synchronous SGP4 pass
        let newRenderer = EarthSatelliteRenderer(
            device: mtlDevice,
            earthRadius: detectedRadius,
            resolutionTier: currentCfg.voxelTier
        )

        let allowedSnapshot: Set<Int>? = stateLock.withLock { allowedNoradSet }

        newRenderer.configureCatalog(
            records: built.propagator.records,
            earthRadius: detectedRadius,
            allowedNoradIDs: allowedSnapshot
        )
        newRenderer.applyConfig(currentCfg)

        let initialComputeMs = newRenderer.propagateBackBufferAndSwap(
            propagator: built.propagator,
            at: Date(),
            earthSceneRadius: detectedRadius,
            coordinateFrame: detectedFrame,
            commitSceneOnMain: false
        )

        mountContainer.addChildNode(newRenderer.cloudNode)
        for anchor in [focusAnchorNodeA, focusAnchorNodeB] where anchor.parent !== mountContainer {
            anchor.removeFromParentNode()
            mountContainer.addChildNode(anchor)
        }

        let visibleTotal = Self.computeVisibleCount(
            records: built.propagator.records,
            config: currentCfg,
            allowedNoradIDs: allowedSnapshot
        )

        stateLock.withLock {
            self.hostScene = scene
            self.earthNode = discoveredEarth
            self.earthGeometryNode = discoveredEarthGeom
            self.sunNode = discoveredSun
            self.neosContainerNode = mountContainer
            self.earthSceneRadius = detectedRadius
            self.coordinateFrame = detectedFrame
            self.propagator = built.propagator
            self.renderer = newRenderer
            self.bodiesArray = built.bodies
            self.bodiesByNorad = built.bodyMap
            self._telemetry = AOSEarthSatTelemetry(
                isLoading: false,
                statusMessage: "\(built.propagator.count) satellites active (\(currentCfg.voxelTier.dimensionsLabel))",
                loadedCount: built.propagator.count,
                visibleCount: visibleTotal,
                categoryCounts: built.catCounts,
                smoothedFPS: 60.0,
                lastSGP4ComputeMs: initialComputeMs,
                voxelVRAMBytes: newRenderer.voxelAtlasAllocatedBytes,
                metalBufferBytes: newRenderer.metalVertexAndIndexBufferBytes + newRenderer.cpuCompactBufferBytes,
                propagatorRAMBytes: built.propagator.estimatedMemoryBytes,
                usedCachedOrbits: usedCache
            )
        }

        startBackgroundPropagationLoop()

        return AOSEarthSatLoadResult(
            bodies: built.bodies,
            refreshedTargets: refreshedOut,
            refreshedJulianDate: refreshedJDOut
        )
    }

    // MARK: - 3 Hz Background SGP4 Propagation Loop

    private func startBackgroundPropagationLoop() {
        propagationTask?.cancel()
        propagationTask = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 333_333_333) // 3 Hz SGP4 batch tick
                guard !Task.isCancelled, let self = self else { break }

                let (rend, prop, radius, frame, simDate) = self.stateLock.withLock {
                    (self.renderer, self.propagator, self.earthSceneRadius, self.coordinateFrame, self.latestSimulationDate)
                }

                guard let rend, let prop else { break }
                let targetDate = simDate ?? Date()
                let ms = rend.propagateBackBufferAndSwap(
                    propagator: prop,
                    at: targetDate,
                    earthSceneRadius: radius,
                    coordinateFrame: frame,
                    commitSceneOnMain: true
                )

                self.stateLock.withLock {
                    self._telemetry.lastSGP4ComputeMs = ms
                }
            }
        }
    }

    // MARK: - 60 Hz Render Loop Hook (`SCNSceneRendererDelegate.renderer(_:updateAtTime:)`)

    public func update(atTime sceneTime: TimeInterval, simulationDate: Date? = nil) {
        stateLock.lock()
        let rend = renderer
        let focIdx = focusedIndex
        let earthRef = earthNode
        let sunRef = sunNode
        let sunOverride = sunDirectionOverride
        if let simulationDate {
            latestSimulationDate = simulationDate
        }
        stateLock.unlock()

        guard let rend else { return }

        let sunDir: SIMD3<Float> = {
            if let explicit = sunOverride {
                return explicit
            }
            if let sNode = sunRef {
                if let light = sNode.light, light.type == .directional {
                    let wt = sNode.simdWorldTransform
                    // SceneKit directional light shines along local -Z, so vector TOWARDS Sun is +Z
                    return simd_normalize(SIMD3<Float>(wt.columns.2.x, wt.columns.2.y, wt.columns.2.z))
                }
                let sunWorld = sNode.simdWorldPosition
                let earthWorld = earthRef?.simdWorldPosition ?? .zero
                let delta = sunWorld - earthWorld
                if simd_length_squared(delta) > 1e-6 {
                    return simd_normalize(delta)
                }
            }
            return SIMD3<Float>(0.6667, 0.3333, 0.6667)
        }()

        rend.updateFrameUniforms(sceneTime: sceneTime, sunDirection: sunDir)

        if let focIdx, let state = rend.extrapolatedLocalState(at: focIdx) {
            let anchor = stateLock.withLock { self.activeFocusAnchor }
            anchor.simdPosition = state.position
        }
    }

    // MARK: - Unified Analytical Spatial Query (`AOSSpatialQueryable`)

    public func identifyBody(along ray: AOSSpatialRay) -> AOSSpatialHit? {
        identifyBody(along: ray, excludingNoradID: nil)
    }

    public func identifyBody(along ray: AOSSpatialRay, excludingNoradID: Int?) -> AOSSpatialHit? {
        stateLock.lock()
        let cfg = _renderConfig
        let rend = renderer
        let prop = propagator
        let container = neosContainerNode
        let earthRef = earthNode
        let earthGeom = earthGeometryNode
        let earthR = earthSceneRadius
        let allowedSet = allowedNoradSet
        let bodyLookup = bodiesByNorad
        let curFocusedIdx = focusedIndex
        stateLock.unlock()

        guard cfg.isVisible,
              let rend,
              let prop,
              let container,
              !container.isHidden else {
            return nil
        }

        let containerWorld = container.simdWorldTransform
        let worldToLocal = simd_inverse(containerWorld)

        let p0World = SIMD4<Float>(ray.worldOrigin.x, ray.worldOrigin.y, ray.worldOrigin.z, 1.0)
        let p1WorldPt = ray.worldOrigin + ray.worldDirection * ray.maxRangeSceneUnits
        let p1World = SIMD4<Float>(p1WorldPt.x, p1WorldPt.y, p1WorldPt.z, 1.0)

        let p0Local4 = worldToLocal * p0World
        let p1Local4 = worldToLocal * p1World
        let originLocal = SIMD3<Float>(p0Local4.x, p0Local4.y, p0Local4.z)
        let targetLocal = SIMD3<Float>(p1Local4.x, p1Local4.y, p1Local4.z)

        let seg = targetLocal - originLocal
        let segLen = simd_length(seg)
        guard segLen > 1e-5 else { return nil }
        let dirLocal = seg / segLen

        let unitScale = max(0.1, earthR * 0.5)
        let isEarthGlobeVisible: Bool = {
            if let g = earthGeom {
                return !g.isHidden && !(g.parent?.isHidden ?? false) && g.opacity > 0.01
            }
            if let e = earthRef {
                return !e.isHidden && e.opacity > 0.01
            }
            return true
        }()
        let earthHitT: Float = isEarthGlobeVisible
            ? (Self.raySphereFirstHit(origin: originLocal, dir: dirLocal, radius: earthR * 0.995) ?? segLen)
            : segLen
        let allBandsMask = AOSEarthSatBandMask.allBands.rawValue
        let catMask = cfg.categoryMask
        let bandMask = cfg.frequencyBandMask
        let maxTolRad = max(0.008, ray.maxConeHalfAngleRadians)
        let records = prop.records

        let pickMatch: (index: Int, noradID: Int, posLocal: SIMD3<Float>, altKm: Float, angularRad: Float)? = rend.withActiveSnapshot { posPtr, velPtr, dt, count in
            let safeCount = min(count, records.count)
            let clampedDt = max(0.0, min(dt, 1.5))

            var bestScore: Float = .greatestFiniteMagnitude
            var bestHit: (Int, Int, SIMD3<Float>, Float, Float)?

            for i in 0..<safeCount {
                let sat = records[i]
                if let excludingNoradID, sat.noradID == excludingNoradID { continue }
                if (sat.category.bitMask & catMask) == 0 { continue }
                if bandMask != allBandsMask && (sat.frequencyBands.rawValue & bandMask) == 0 { continue }
                if let allowedSet, !allowedSet.contains(sat.noradID) { continue }

                let raw = posPtr[i]
                guard raw.w >= 0 else { continue }
                let pos = SIMD3<Float>(raw.x, raw.y, raw.z) + velPtr[i] * clampedDt

                let toSat = pos - originLocal
                let tAlong = simd_dot(toSat, dirLocal)
                if tAlong <= 0.001 || tAlong > earthHitT { continue }

                let rawDist = simd_length(toSat)
                guard rawDist > 1e-4 else { continue }

                let closestPt = originLocal + dirLocal * tAlong
                let perpDist = simd_distance(pos, closestPt)
                let angularErr = atan2(perpDist, tAlong)

                // Match exact rendered 3D voxel hull half-angle from SatelliteVoxelShaders.swift
                let normDist = rawDist / unitScale
                let ratio = normDist / 1.05
                let dampedDist = (0.11 + (0.74 * normDist) * pow(1.0 + ratio * ratio, -0.35)) * unitScale
                let focusBoost: Float = (curFocusedIdx == i) ? 1.55 : 1.0
                let satSizeScale: Float = {
                    switch sat.category {
                    case .station:        return 2.40
                    case .science:        return 1.48
                    case .geoComm:        return 1.38
                    case .gnss, .weather: return 1.28
                    case .rocketBody:     return 1.32
                    case .starlink:       return 0.92
                    case .debris:         return 0.72
                    default:              return 1.05
                    }
                }()
                let hullWorldRadius = dampedDist * (0.0086 * cfg.apparentScale) * satSizeScale * focusBoost * 1.45
                let hullAngularRad = atan2(hullWorldRadius, rawDist)

                // Additive finger tolerance around actual rendered voxel hull (never multiplicative!)
                let dynamicTol = hullAngularRad + maxTolRad

                if angularErr < dynamicTol {
                    let score = (angularErr / max(0.005, maxTolRad)) + (min(10.0, rawDist / unitScale) * 0.015)
                    if score < bestScore {
                        bestScore = score
                        bestHit = (i, sat.noradID, pos, raw.w, angularErr)
                    }
                }
            }
            return bestHit
        } ?? nil

        guard let match = pickMatch,
              let matchedBody = bodyLookup[match.noradID] else {
            return nil
        }

        let worldPos4 = containerWorld * SIMD4<Float>(match.posLocal.x, match.posLocal.y, match.posLocal.z, 1.0)
        let worldPos = SIMD3<Float>(worldPos4.x, worldPos4.y, worldPos4.z)
        let worldRange = simd_distance(ray.worldOrigin, worldPos)

        return AOSSpatialHit(
            body: matchedBody,
            worldPosition: worldPos,
            localPosition: match.posLocal,
            angularDistanceDegrees: match.angularRad * (180.0 / .pi),
            rangeSceneUnits: worldRange,
            altitudeKm: match.altKm
        )
    }

    // MARK: - Node-Attached Focus Gimbal Anchor & Single-Draw-Call Orbit Trails

    @discardableResult
    public func focusNode(
        for body: AOSBody?,
        showOrbitPaths: Bool = false,
        showInertialOrbit: Bool = true,
        showEarthAdjustedOrbit: Bool = true
    ) -> SCNNode? {
        guard let body else {
            stateLock.lock()
            let rend = renderer
            focusedNoradID = nil
            focusedIndex = nil
            isOrbitVisibleForFocused = false
            stateLock.unlock()

            rend?.setSelectedIndex(nil)
            clearOrbitOverlayNode()
            return nil
        }

        stateLock.lock()
        let prop = propagator
        let rend = renderer
        let container = neosContainerNode
        let earthR = earthSceneRadius
        stateLock.unlock()

        guard let prop, let rend, let idx = prop.noradToIndex[body.id] else {
            return nil
        }

        // Alternate between A and B when hopping from one focused satellite to a different satellite
        // so `Regulus` `changeTargetOrbit` preserves `targetOrbit.worldPosition` continuously during reparenting!
        stateLock.lock()
        if let prevNorad = focusedNoradID, prevNorad != body.id {
            activeAnchorIsA.toggle()
        }
        let targetAnchor = activeFocusAnchor
        stateLock.unlock()

        if let container, targetAnchor.parent !== container {
            targetAnchor.removeFromParentNode()
            container.addChildNode(targetAnchor)
        }

        targetAnchor.name = body.name
        targetAnchor.setValue(AOSType.EarthSat, forKey: "type")
        targetAnchor.setValue(body, forKey: AOSType.EarthSat.id)

        // Ensure `<body.name>_geometry` child exists with calibrated framing radius for `Regulus` `createSolarTargetOrbitSystem`
        let frameRadius = CGFloat(max(0.006, body.radiusOfGeometry > 0 ? body.radiusOfGeometry : (earthR * 0.004)))
        let existingGeom = targetAnchor.childNodes.first(where: { ($0.name ?? "").hasSuffix("_geometry") })
        if let existingGeom {
            existingGeom.name = "\(body.name)_geometry"
            if let sph = existingGeom.geometry as? SCNSphere {
                sph.radius = frameRadius
            }
        } else {
            let sph = SCNSphere(radius: frameRadius)
            sph.segmentCount = 8
            let gNode = SCNNode(geometry: sph)
            gNode.name = "\(body.name)_geometry"
            gNode.opacity = 0.0
            gNode.castsShadow = false
            targetAnchor.addChildNode(gNode)
        }

        if let state = rend.extrapolatedLocalState(at: idx) {
            targetAnchor.simdPosition = state.position
        }

        stateLock.lock()
        focusedNoradID = body.id
        focusedIndex = idx
        isOrbitVisibleForFocused = showOrbitPaths && (showInertialOrbit || showEarthAdjustedOrbit)
        showInertialOrbitFlag = showInertialOrbit
        showEarthAdjustedOrbitFlag = showEarthAdjustedOrbit
        stateLock.unlock()

        rend.setSelectedIndex(idx)

        if showOrbitPaths && (showInertialOrbit || showEarthAdjustedOrbit) {
            rebuildOrbitOverlay(forNoradID: body.id, showInertial: showInertialOrbit, showEarthAdjusted: showEarthAdjustedOrbit)
        } else {
            clearOrbitOverlayNode()
        }

        return targetAnchor
    }

    @discardableResult
    public func toggleOrbitPaths(for body: AOSBody) -> Bool {
        stateLock.lock()
        let currentlyShowing = isOrbitVisibleForFocused && (focusedNoradID == body.id)
        stateLock.unlock()

        let nextShow = !currentlyShowing
        if nextShow {
            stateLock.lock()
            focusedNoradID = body.id
            if let idx = propagator?.noradToIndex[body.id] {
                focusedIndex = idx
                renderer?.setSelectedIndex(idx)
            }
            isOrbitVisibleForFocused = true
            showInertialOrbitFlag = true
            showEarthAdjustedOrbitFlag = true
            stateLock.unlock()

            rebuildOrbitOverlay(forNoradID: body.id, showInertial: true, showEarthAdjusted: true)
        } else {
            stateLock.lock()
            isOrbitVisibleForFocused = false
            stateLock.unlock()
            clearOrbitOverlayNode()
        }
        return nextShow
    }

    public func updateOrbitOverlay(for body: AOSBody?, showInertial: Bool, showEarthAdjusted: Bool) {
        guard let body, (showInertial || showEarthAdjusted) else {
            stateLock.lock()
            isOrbitVisibleForFocused = false
            showInertialOrbitFlag = showInertial
            showEarthAdjustedOrbitFlag = showEarthAdjusted
            stateLock.unlock()
            clearOrbitOverlayNode()
            return
        }

        stateLock.lock()
        isOrbitVisibleForFocused = true
        showInertialOrbitFlag = showInertial
        showEarthAdjustedOrbitFlag = showEarthAdjusted
        stateLock.unlock()

        rebuildOrbitOverlay(forNoradID: body.id, showInertial: showInertial, showEarthAdjusted: showEarthAdjusted)
    }

    private func rebuildOrbitOverlay(forNoradID noradID: Int, showInertial: Bool, showEarthAdjusted: Bool) {
        clearOrbitOverlayNode()

        stateLock.lock()
        let prop = propagator
        let container = neosContainerNode
        let earthR = earthSceneRadius
        let frame = coordinateFrame
        let refDate = latestSimulationDate ?? Date()
        stateLock.unlock()

        guard let prop,
              let container,
              let paths = prop.generateOrbitPaths(
                noradID: noradID,
                referenceDate: refDate,
                earthSceneRadius: earthR,
                coordinateFrame: frame
              ) else {
            return
        }

        let overlay = SatelliteOrbitLineBuilder.buildOrbitOverlayNode(
            paths: paths,
            showInertial: showInertial,
            showEarthAdjusted: showEarthAdjusted
        )
        container.addChildNode(overlay)
        orbitOverlayNode = overlay
    }

    private func clearOrbitOverlayNode() {
        orbitOverlayNode?.removeFromParentNode()
        orbitOverlayNode?.geometry = nil
        orbitOverlayNode = nil
    }

    // MARK: - Live Filtering, Config & Search

    public func applyRenderConfig(_ config: AOSEarthSatRenderConfig) {
        stateLock.lock()
        _renderConfig = config
        let rend = renderer
        let prop = propagator
        let allowed = allowedNoradSet
        if let prop {
            _telemetry.visibleCount = Self.computeVisibleCount(
                records: prop.records,
                config: config,
                allowedNoradIDs: allowed
            )
            _telemetry.statusMessage = "\(prop.count) satellites active (\(config.voxelTier.dimensionsLabel))"
        }
        stateLock.unlock()

        rend?.applyConfig(config)
    }

    public func setAllowedNoradIDs(_ ids: Set<Int>?) {
        stateLock.lock()
        allowedNoradSet = ids
        let rend = renderer
        let prop = propagator
        let cfg = _renderConfig
        if let prop {
            _telemetry.visibleCount = Self.computeVisibleCount(
                records: prop.records,
                config: cfg,
                allowedNoradIDs: ids
            )
        }
        stateLock.unlock()

        if let rend, let prop {
            rend.updateAllowedNoradFilter(records: prop.records, allowedNoradIDs: ids)
        }
    }

    public func body(forNoradID noradID: Int) -> AOSBody? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return bodiesByNorad[noradID]
    }

    public func searchBodies(matching query: String, limit: Int = 25) -> [AOSBody] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !trimmed.isEmpty else { return [] }

        stateLock.lock()
        let prop = propagator
        let cfg = _renderConfig
        let allowed = allowedNoradSet
        let bMap = bodiesByNorad
        stateLock.unlock()

        guard let prop else { return [] }
        let allBands = AOSEarthSatBandMask.allBands.rawValue
        var matches: [AOSBody] = []
        matches.reserveCapacity(min(limit, 32))

        for sat in prop.records {
            if (sat.category.bitMask & cfg.categoryMask) == 0 { continue }
            if cfg.frequencyBandMask != allBands && (sat.frequencyBands.rawValue & cfg.frequencyBandMask) == 0 { continue }
            if let allowed, !allowed.contains(sat.noradID) { continue }

            if sat.name.uppercased().contains(trimmed)
                || String(sat.noradID).contains(trimmed)
                || sat.objectID.uppercased().contains(trimmed) {
                if let b = bMap[sat.noradID] {
                    matches.append(b)
                    if matches.count >= limit { break }
                }
            }
        }
        return matches
    }

    // MARK: - Rich Profile & SQLite Properties (`DescriptionsTableViewController` & HUD)

    public func inspectorDetail(for body: AOSBody) -> AOSEarthSatInspectorDetail? {
        stateLock.lock()
        let prop = propagator
        let rend = renderer
        let tier = _renderConfig.voxelTier
        stateLock.unlock()

        guard let prop, let idx = prop.noradToIndex[body.id] else { return nil }
        let rec = prop.records[idx]
        let live = rend?.extrapolatedLocalState(at: idx)
        let altKm = live?.altitudeKm ?? (0.5 * (rec.apogeeKm + rec.perigeeKm))
        let spdKmS = live?.speedKmS ?? 7.5
        let template = VoxelSatelliteTemplate.resolve(for: rec)

        let txs = sqliteStore.transmitters(forNoradID: rec.noradID)
        let txStrings: [String] = txs.prefix(6).map { tx in
            let dl = tx.formattedDownlink ?? "—"
            let ul = tx.formattedUplink.map { " | UL \($0)" } ?? ""
            return "\(tx.description) (\(tx.mode)): DL \(dl)\(ul)"
        }

        return AOSEarthSatInspectorDetail(
            body: body,
            noradID: rec.noradID,
            objectName: rec.name,
            internationalDesignator: rec.objectID,
            category: rec.category,
            orbitalRegime: rec.regime,
            objectTypeLabel: rec.objectType.displayName,
            voxelModelLabel: template.displayLabel(for: tier),
            owner: rec.owner.isEmpty ? "—" : rec.owner,
            launchDate: rec.launchDate.isEmpty ? "—" : rec.launchDate,
            altitudeKm: altKm,
            speedKmS: spdKmS,
            apogeeKm: rec.apogeeKm,
            perigeeKm: rec.perigeeKm,
            inclinationDeg: rec.inclinationDeg,
            periodMinutes: rec.periodMinutes,
            rcsSquareMeters: rec.rcs,
            frequencyBands: rec.frequencyBands,
            frequencySourceBadge: rec.frequencySource.badgeText,
            transmitterSummaries: txStrings
        )
    }

    public func properties(for body: AOSBody) -> [AOSBodyProperty] {
        guard let detail = inspectorDetail(for: body) else { return [] }
        var rows: [AOSBodyProperty] = [
            AOSBodyProperty(section: "Identification", label: "Spacecraft", value: detail.objectName),
            AOSBodyProperty(section: "Identification", label: "NORAD Catalog ID", value: "\(detail.noradID)"),
            AOSBodyProperty(section: "Identification", label: "COSPAR Designator", value: detail.internationalDesignator),
            AOSBodyProperty(section: "Identification", label: "Mission Category", value: detail.category.displayName),
            AOSBodyProperty(section: "Identification", label: "Object Type", value: detail.objectTypeLabel),
            AOSBodyProperty(section: "Identification", label: "3D Voxel Hull", value: detail.voxelModelLabel)
        ]
        if detail.owner != "—" {
            rows.append(AOSBodyProperty(section: "Identification", label: "Operator / State", value: detail.owner))
        }
        if detail.launchDate != "—" {
            rows.append(AOSBodyProperty(section: "Identification", label: "Launch Date", value: detail.launchDate))
        }

        rows.append(contentsOf: [
            AOSBodyProperty(section: "Orbital Telemetry", label: "Orbital Regime", value: detail.orbitalRegime.displayName),
            AOSBodyProperty(section: "Orbital Telemetry", label: "Instantaneous Altitude", value: String(format: "%.1f km", detail.altitudeKm)),
            AOSBodyProperty(section: "Orbital Telemetry", label: "Orbital Velocity", value: String(format: "%.2f km/s", detail.speedKmS)),
            AOSBodyProperty(section: "Orbital Telemetry", label: "Apogee / Perigee", value: String(format: "%.0f km × %.0f km", detail.apogeeKm, detail.perigeeKm)),
            AOSBodyProperty(section: "Orbital Telemetry", label: "Inclination", value: String(format: "%.2f°", detail.inclinationDeg)),
            AOSBodyProperty(section: "Orbital Telemetry", label: "Orbital Period", value: String(format: "%.1f min", detail.periodMinutes))
        ])

        let bandList = detail.frequencyBands.activeBandNames
        rows.append(
            AOSBodyProperty(
                section: "RF Spectrum",
                label: "Active Bands",
                value: bandList.isEmpty ? "Passive / Non-Emitting" : bandList.joined(separator: ", ")
            )
        )
        rows.append(
            AOSBodyProperty(
                section: "RF Spectrum",
                label: "Allocation Source",
                value: detail.frequencySourceBadge
            )
        )
        for (idx, txLine) in detail.transmitterSummaries.enumerated() {
            rows.append(
                AOSBodyProperty(
                    section: "RF Spectrum",
                    label: "Transponder \(idx + 1)",
                    value: txLine
                )
            )
        }
        return rows
    }

    /// Formats `properties(for:)` into `Regulus`-ready narrative paragraphs for `DescriptionsTableViewController`.
    public func formattedProfileParagraphs(for body: AOSBody) -> [String] {
        guard let detail = inspectorDetail(for: body) else {
            return ["\(body.name) (NORAD \(body.id)) — Active Earth-orbiting object tracked via SGP4 general perturbations."]
        }

        var paragraphs: [String] = []
        var ident = "\(detail.objectName) (NORAD \(detail.noradID), COSPAR \(detail.internationalDesignator)) is classified under \(detail.category.displayName) (\(detail.objectTypeLabel)), rendered using the \(detail.voxelModelLabel) spacecraft hull."
        if detail.owner != "—" || detail.launchDate != "—" {
            ident += " Operator: \(detail.owner). Launch date: \(detail.launchDate)."
        }
        paragraphs.append(ident)

        let orbit = String(
            format: "Orbital Regime: %@ | Altitude: %.1f km (Apogee %.0f km × Perigee %.0f km) | Speed: %.2f km/s | Inclination: %.2f° | Period: %.1f min.",
            detail.orbitalRegime.displayName,
            detail.altitudeKm,
            detail.apogeeKm,
            detail.perigeeKm,
            detail.speedKmS,
            detail.inclinationDeg,
            detail.periodMinutes
        )
        paragraphs.append(orbit)

        let bands = detail.frequencyBands.activeBandNames
        if bands.isEmpty {
            paragraphs.append("RF Spectrum: Passive / non-emitting orbital object.")
        } else {
            var rf = "RF Spectrum (\(detail.frequencySourceBadge)): \(bands.joined(separator: ", ")) bands."
            if !detail.transmitterSummaries.isEmpty {
                rf += " Transponders: " + detail.transmitterSummaries.joined(separator: " • ")
            }
            paragraphs.append(rf)
        }

        return paragraphs
    }

    // MARK: - Ephemeris & SQLite Reference Helpers

    public func propagateTargetJulianDates(_ targetJds: [Double], noradID: Int) -> [[Double]] {
        stateLock.lock()
        let prop = propagator
        stateLock.unlock()
        return prop?.propagateTargetJulianDates(targetJds, noradID: noradID) ?? Array(repeating: [0.0, 0.0, 0.0], count: targetJds.count)
    }

    public func syncReferenceDatabase() async throws -> (satcatRowCount: Int, transmitterRowCount: Int) {
        let info = try await sqliteStore.syncFromRemote()
        return (info.satcatRowCount, info.transmitterRowCount)
    }

    public func referenceSyncSummary() -> (satcatRowCount: Int, transmitterRowCount: Int, lastSyncDate: Date?) {
        let info = sqliteStore.getSyncInfo()
        let latest = [info.lastSatcatSync, info.lastTransmitterSync].compactMap { $0 }.max()
        return (info.satcatRowCount, info.transmitterRowCount, latest)
    }

    // MARK: - Deterministic Teardown (`unload`)

    public func unload(purgeRAMCatalog: Bool = false) {
        propagationTask?.cancel()
        propagationTask = nil

        clearOrbitOverlayNode()
        focusAnchorNodeA.removeFromParentNode()
        focusAnchorNodeB.removeFromParentNode()

        stateLock.lock()
        let oldRenderer = renderer
        renderer = nil
        focusedNoradID = nil
        focusedIndex = nil
        isOrbitVisibleForFocused = false
        if purgeRAMCatalog {
            propagator = nil
            bodiesArray.removeAll(keepingCapacity: false)
            bodiesByNorad.removeAll(keepingCapacity: false)
        }
        _telemetry = AOSEarthSatTelemetry(
            isLoading: false,
            statusMessage: "Unloaded",
            loadedCount: purgeRAMCatalog ? 0 : bodiesArray.count
        )
        stateLock.unlock()

        oldRenderer?.teardownAllResources()
    }

    // MARK: - Private Utilities

    private func updateTelemetry(_ mutate: (inout AOSEarthSatTelemetry) -> Void) {
        stateLock.lock()
        mutate(&_telemetry)
        stateLock.unlock()
    }

    private static func computeVisibleCount(
        records: ContiguousArray<CompactSatRecord>,
        config: AOSEarthSatRenderConfig,
        allowedNoradIDs: Set<Int>?
    ) -> Int {
        guard config.isVisible else { return 0 }
        let allBands = AOSEarthSatBandMask.allBands.rawValue
        var total = 0
        for rec in records {
            if (rec.category.bitMask & config.categoryMask) == 0 { continue }
            if config.frequencyBandMask != allBands && (rec.frequencyBands.rawValue & config.frequencyBandMask) == 0 { continue }
            if let allowedNoradIDs, !allowedNoradIDs.contains(rec.noradID) { continue }
            total += 1
        }
        return total
    }

    private static func discoverSunOrLightNode(in scene: SCNScene) -> SCNNode? {
        for candidateName in ["Sun", "sun", "sunNode", "SunLight", "sunLight"] {
            if let found = scene.rootNode.childNode(withName: candidateName, recursively: true) {
                return found
            }
        }
        var fallbackLight: SCNNode?
        scene.rootNode.enumerateChildNodes { node, stop in
            if let light = node.light, (light.type == .directional || light.type == .omni) {
                fallbackLight = node
                stop.pointee = true
            }
        }
        return fallbackLight
    }

    private static func raySphereFirstHit(origin: SIMD3<Float>, dir: SIMD3<Float>, radius: Float) -> Float? {
        let b = simd_dot(origin, dir)
        let c = simd_dot(origin, origin) - radius * radius
        let disc = b * b - c
        guard disc >= 0 else { return nil }
        let sqrtDisc = sqrt(disc)
        let t1 = -b - sqrtDisc
        if t1 > 0 { return t1 }
        let t2 = -b + sqrtDisc
        return t2 > 0 ? t2 : nil
    }
}

//
//  EarthSatelliteRenderer.swift
//  AOSUniverse
//

import CoreGraphics
import Foundation
import Metal
import SceneKit
import simd

/// Converts a 32-bit IEEE-754 `Float` to 16-bit IEEE-754 half-precision bit pattern (`UInt16`)
/// without requiring `Float16` (preserving universal x86_64 + arm64 iOS Simulator compatibility).
@inline(__always)
internal func floatToHalfBits(_ value: Float) -> UInt16 {
    let fbits = value.bitPattern
    let sign = UInt16((fbits >> 16) & 0x8000)
    let exp = Int((fbits >> 23) & 0xFF) - 127 + 15
    var mantissa = fbits & 0x007F_FFFF

    if exp <= 0 {
        if exp < -10 { return sign }
        mantissa = (mantissa | 0x0080_0000) >> UInt32(1 - exp)
        if (mantissa & 0x0000_1000) != 0 { mantissa += 0x0000_2000 }
        return sign | UInt16(mantissa >> 13)
    } else if exp == (0xFF - 127 + 15) {
        if mantissa == 0 {
            return sign | 0x7C00
        } else {
            mantissa >>= 13
            return sign | 0x7C00 | UInt16(mantissa) | (mantissa == 0 ? 1 : 0)
        }
    } else {
        if (mantissa & 0x0000_1000) != 0 {
            mantissa += 0x0000_2000
            if (mantissa & 0x0080_0000) != 0 {
                mantissa = 0
                let overflowExp = exp + 1
                if overflowExp > 30 { return sign | 0x7C00 }
                return sign | (UInt16(overflowExp) << 10)
            }
        }
        if exp > 30 { return sign | 0x7C00 }
        return sign | (UInt16(exp) << 10) | UInt16(mantissa >> 13)
    }
}

@inline(__always)
internal func makePlatformSCNVector3(_ x: Float, _ y: Float, _ z: Float) -> SCNVector3 {
    #if os(macOS)
    return SCNVector3(CGFloat(x), CGFloat(y), CGFloat(z))
    #else
    return SCNVector3(x, y, z)
    #endif
}

/// High-throughput single-draw-call 3D Voxel renderer for 19,000+ satellites across A (8^3), B (16^3), and C (32^3).
internal final class EarthSatelliteRenderer: @unchecked Sendable {
    // 24-byte tightly packed static quad vertex (4 vertices per satellite = 96 bytes/sat)
    private struct StaticQuadVertex {
        var quadUV: SIMD2<UInt16>             // offset 0  (4 B, .half2)  -> u, v in {0, 1}
        var templateAndCatBand: SIMD2<UInt16> // offset 4  (4 B, .half2)  -> (voxelTemplate 0..15, catIdx*16 + domBand 0..169)
        var masks: SIMD2<UInt16>              // offset 8  (4 B, .half2)  -> (categoryBitMask 0..1024, bandBitMask 0..511)
        var sizeAndPhase: SIMD2<UInt16>       // offset 12 (4 B, .half2)  -> (sizeScale, phaseRadians)
        var satIndexAndRegime: SIMD2<Float>   // offset 16 (8 B, .float2) -> (exact satIndex, regimeIdx + tumbleFlag*8)
    }

    let cloudNode: SCNNode
    private let device: MTLDevice
    private let lock = NSLock()

    private(set) var resolutionTier: AOSVoxelResolutionTier
    private(set) var satelliteCount: Int = 0
    private(set) var isTornDown: Bool = false

    private var dynamicBufferA: MTLBuffer?
    private var dynamicBufferB: MTLBuffer?
    private var staticBuffer: MTLBuffer?
    private var indexBuffer: MTLBuffer?
    private var voxelAtlasTexture: MTLTexture?

    private var compactPositionsA: UnsafeMutablePointer<SIMD4<Float>>?
    private var compactPositionsB: UnsafeMutablePointer<SIMD4<Float>>?
    private var compactVelocitiesA: UnsafeMutablePointer<SIMD3<Float>>?
    private var compactVelocitiesB: UnsafeMutablePointer<SIMD3<Float>>?
    private var compactSpeedsA: UnsafeMutablePointer<Float>?
    private var compactSpeedsB: UnsafeMutablePointer<Float>?

    private var geometryA: SCNGeometry?
    private var geometryB: SCNGeometry?
    private let sharedMaterial: SCNMaterial

    private var activeIsA: Bool = true
    private var activePropTimestamp: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    private let startMediaTime: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()

    private var lastRenderTime: TimeInterval = 0
    private var smoothedFPS: Double = 60.0

    var voxelAtlasAllocatedBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        guard let tex = voxelAtlasTexture else { return 0 }
        return max(tex.allocatedSize, resolutionTier.atlasByteSize)
    }

    var metalVertexAndIndexBufferBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        return (dynamicBufferA?.length ?? 0)
            + (dynamicBufferB?.length ?? 0)
            + (staticBuffer?.length ?? 0)
            + (indexBuffer?.length ?? 0)
    }

    var cpuCompactBufferBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        guard compactPositionsA != nil else { return 0 }
        return satelliteCount * (
            MemoryLayout<SIMD4<Float>>.stride * 2 +
            MemoryLayout<SIMD3<Float>>.stride * 2 +
            MemoryLayout<Float>.stride * 2
        )
    }

    init(device: MTLDevice, earthRadius: Float = 2.0, resolutionTier: AOSVoxelResolutionTier = .defaultTier) {
        self.device = device
        self.resolutionTier = resolutionTier
        self.cloudNode = SCNNode()
        self.cloudNode.name = "EarthSatelliteCloudNode"
        self.cloudNode.castsShadow = false
        self.cloudNode.categoryBitMask = 1 << 8
        self.cloudNode.renderingOrder = 20

        let mat = SCNMaterial()
        // .blinn + locksAmbientWithDiffuse = false forces SceneKit to bind all 6 distinct
        // varying channels (_geometry.texcoords[0..5] -> diffuse/ambient/specular/emission/normal/multiply).
        mat.lightingModel = .blinn
        mat.locksAmbientWithDiffuse = false
        mat.blendMode = .alpha
        mat.writesToDepthBuffer = true
        mat.readsFromDepthBuffer = true
        mat.isDoubleSided = true

        if let dummy = Self.makeDummyWhiteCGImage() {
            mat.diffuse.contents = dummy;  mat.diffuse.mappingChannel = 0
            mat.ambient.contents = dummy;  mat.ambient.mappingChannel = 1
            mat.specular.contents = dummy; mat.specular.mappingChannel = 2
            mat.emission.contents = dummy; mat.emission.mappingChannel = 3
            mat.normal.contents = dummy;   mat.normal.mappingChannel = 4
            mat.multiply.contents = dummy; mat.multiply.mappingChannel = 5
        }

        let atlasTex = VoxelSatelliteAtlas.makeAtlasTexture(device: device, tier: resolutionTier)
        self.voxelAtlasTexture = atlasTex
        if let atlasTex {
            let atlasProp = Self.makeAtlasMaterialProperty(texture: atlasTex)
            mat.setValue(atlasProp, forKey: "u_voxelAtlas")
        }

        mat.shaderModifiers = [
            .geometry: SatelliteVoxelShaders.geometryModifier,
            .fragment: SatelliteVoxelShaders.fragmentModifier
        ]

        mat.setValue(NSNumber(value: max(0.2, earthRadius)), forKey: "u_earthRadius")
        mat.setValue(NSNumber(value: Float(resolutionTier.fineGridSize)), forKey: "u_fineGridSize")
        mat.setValue(NSNumber(value: Float(0.0)), forKey: "u_deltaTime")
        mat.setValue(NSNumber(value: Float(0.0086)), forKey: "u_glyphScale")
        mat.setValue(NSNumber(value: Float(2.10)), forKey: "u_hdrBoost")
        mat.setValue(NSNumber(value: Float(1.00)), forKey: "u_shimmerIntensity")
        mat.setValue(NSNumber(value: Float(0.0)), forKey: "u_lightingEnabled")
        mat.setValue(NSNumber(value: Float(1.0)), forKey: "u_earthUmbraEnabled")
        mat.setValue(NSNumber(value: Float(1.0)), forKey: "u_debrisTumbleEnabled")
        mat.setValue(NSNumber(value: Float(AOSEarthSatCategory.allBitMask)), forKey: "u_categoryMask")
        mat.setValue(NSNumber(value: Float(0x01FF)), forKey: "u_bandMask")
        mat.setValue(NSNumber(value: Float(0.0)), forKey: "u_colorMode")
        mat.setValue(NSNumber(value: Float(-1.0)), forKey: "u_selectedIndex")
        mat.setValue(NSNumber(value: Float(0.0)), forKey: "u_animTime")
        mat.setValue(NSValue(scnVector3: makePlatformSCNVector3(0.6667, 0.3333, 0.6667)), forKey: "u_sunDirection")

        self.sharedMaterial = mat
    }

    deinit {
        lock.lock()
        freeCompactBuffersLocked()
        lock.unlock()
    }

    private static func makeAtlasMaterialProperty(texture: MTLTexture) -> SCNMaterialProperty {
        let atlasProp = SCNMaterialProperty(contents: texture)
        atlasProp.minificationFilter = .nearest
        atlasProp.magnificationFilter = .nearest
        atlasProp.mipFilter = .none
        atlasProp.wrapS = .clamp
        atlasProp.wrapT = .clamp
        return atlasProp
    }

    private func freeCompactBuffersLocked() {
        if let pA = compactPositionsA { pA.deallocate(); compactPositionsA = nil }
        if let pB = compactPositionsB { pB.deallocate(); compactPositionsB = nil }
        if let vA = compactVelocitiesA { vA.deallocate(); compactVelocitiesA = nil }
        if let vB = compactVelocitiesB { vB.deallocate(); compactVelocitiesB = nil }
        if let sA = compactSpeedsA { sA.deallocate(); compactSpeedsA = nil }
        if let sB = compactSpeedsB { sB.deallocate(); compactSpeedsB = nil }
    }

    func teardownAllResources() {
        var oldGeomA: SCNGeometry?
        var oldGeomB: SCNGeometry?

        lock.lock()
        isTornDown = true
        satelliteCount = 0
        freeCompactBuffersLocked()
        dynamicBufferA = nil
        dynamicBufferB = nil
        staticBuffer = nil
        indexBuffer = nil
        voxelAtlasTexture = nil
        oldGeomA = geometryA
        oldGeomB = geometryB
        geometryA = nil
        geometryB = nil
        lock.unlock()

        oldGeomA?.materials = []
        oldGeomB?.materials = []
        cloudNode.geometry = nil
        cloudNode.removeFromParentNode()
        sharedMaterial.setValue(nil, forKey: "u_voxelAtlas")
        sharedMaterial.diffuse.contents = nil
        sharedMaterial.ambient.contents = nil
        sharedMaterial.specular.contents = nil
        sharedMaterial.emission.contents = nil
        sharedMaterial.normal.contents = nil
        sharedMaterial.multiply.contents = nil
        sharedMaterial.shaderModifiers = nil
    }

    func setEarthRadius(_ radius: Float) {
        sharedMaterial.setValue(NSNumber(value: max(0.2, radius)), forKey: "u_earthRadius")
    }

    func setResolutionTier(_ newTier: AOSVoxelResolutionTier) {
        lock.lock()
        guard !isTornDown else {
            lock.unlock()
            return
        }
        if resolutionTier == newTier, voxelAtlasTexture != nil {
            lock.unlock()
            return
        }
        let newTex = VoxelSatelliteAtlas.makeAtlasTexture(device: device, tier: newTier)
        resolutionTier = newTier
        voxelAtlasTexture = newTex
        lock.unlock()

        if let newTex {
            let prop = Self.makeAtlasMaterialProperty(texture: newTex)
            sharedMaterial.setValue(prop, forKey: "u_voxelAtlas")
        }
        sharedMaterial.setValue(NSNumber(value: Float(newTier.fineGridSize)), forKey: "u_fineGridSize")
    }

    func configureCatalog(
        records: ContiguousArray<CompactSatRecord>,
        earthRadius: Float,
        allowedNoradIDs: Set<Int>? = nil
    ) {
        var geomToAssign: SCNGeometry?

        lock.lock()
        guard !isTornDown else {
            lock.unlock()
            return
        }

        freeCompactBuffersLocked()
        let count = records.count
        self.satelliteCount = count
        guard count > 0 else {
            lock.unlock()
            cloudNode.geometry = nil
            return
        }

        let totalVertices = count * 4
        let totalIndices = count * 6
        let dynByteLength = totalVertices * MemoryLayout<SatelliteDynamicVertex>.stride
        let staticByteLength = totalVertices * MemoryLayout<StaticQuadVertex>.stride
        let indexByteLength = totalIndices * MemoryLayout<UInt32>.stride

        guard let dynA = device.makeBuffer(length: dynByteLength, options: .storageModeShared),
              let dynB = device.makeBuffer(length: dynByteLength, options: .storageModeShared),
              let statBuf = device.makeBuffer(length: staticByteLength, options: .storageModeShared),
              let idxBuf = device.makeBuffer(length: indexByteLength, options: .storageModeShared) else {
            lock.unlock()
            return
        }

        memset(dynA.contents(), 0, dynByteLength)
        memset(dynB.contents(), 0, dynByteLength)

        let posA = UnsafeMutablePointer<SIMD4<Float>>.allocate(capacity: count)
        let posB = UnsafeMutablePointer<SIMD4<Float>>.allocate(capacity: count)
        let velA = UnsafeMutablePointer<SIMD3<Float>>.allocate(capacity: count)
        let velB = UnsafeMutablePointer<SIMD3<Float>>.allocate(capacity: count)
        let spdA = UnsafeMutablePointer<Float>.allocate(capacity: count)
        let spdB = UnsafeMutablePointer<Float>.allocate(capacity: count)
        posA.initialize(repeating: SIMD4<Float>(0, 0, 0, -1), count: count)
        posB.initialize(repeating: SIMD4<Float>(0, 0, 0, -1), count: count)
        velA.initialize(repeating: .zero, count: count)
        velB.initialize(repeating: .zero, count: count)
        spdA.initialize(repeating: 0, count: count)
        spdB.initialize(repeating: 0, count: count)

        let statPtr = statBuf.contents().assumingMemoryBound(to: StaticQuadVertex.self)
        let idxPtr = idxBuf.contents().assumingMemoryBound(to: UInt32.self)
        let zeroH = floatToHalfBits(0.0)
        let oneH = floatToHalfBits(1.0)
        let corners: [SIMD2<UInt16>] = [
            SIMD2<UInt16>(zeroH, zeroH),
            SIMD2<UInt16>(oneH, zeroH),
            SIMD2<UInt16>(zeroH, oneH),
            SIMD2<UInt16>(oneH, oneH)
        ]

        for i in 0..<count {
            let sat = records[i]
            let template = VoxelSatelliteTemplate.resolve(for: sat)
            let catBandPacked = UInt16(sat.category.rawValue) * 16 + UInt16(sat.frequencyBands.dominantBandIndex)
            let isAllowed = allowedNoradIDs?.contains(sat.noradID) ?? true
            let catMask: UInt16 = isAllowed ? sat.category.bitMask : 0
            let bandMask = sat.frequencyBands.rawValue
            let regimeVal = Float(sat.regime.rawValue) + (template.tumblesInOrbit ? 8.0 : 0.0)

            let sizeScale: Float = {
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
            let phaseRad = (Float(sat.noradID % 997) / 997.0) * 6.2831853

            let templateVec = SIMD2<UInt16>(
                floatToHalfBits(Float(template.rawValue)),
                floatToHalfBits(Float(catBandPacked))
            )
            let maskVec = SIMD2<UInt16>(
                floatToHalfBits(Float(catMask)),
                floatToHalfBits(Float(bandMask))
            )
            let sizePhaseVec = SIMD2<UInt16>(
                floatToHalfBits(sizeScale),
                floatToHalfBits(phaseRad)
            )
            let indexRegimeVec = SIMD2<Float>(Float(i), regimeVal)

            let vBase = i * 4
            for c in 0..<4 {
                statPtr[vBase + c] = StaticQuadVertex(
                    quadUV: corners[c],
                    templateAndCatBand: templateVec,
                    masks: maskVec,
                    sizeAndPhase: sizePhaseVec,
                    satIndexAndRegime: indexRegimeVec
                )
            }

            let iBase = i * 6
            let uBase = UInt32(vBase)
            idxPtr[iBase]     = uBase
            idxPtr[iBase + 1] = uBase + 1
            idxPtr[iBase + 2] = uBase + 2
            idxPtr[iBase + 3] = uBase + 1
            idxPtr[iBase + 4] = uBase + 3
            idxPtr[iBase + 5] = uBase + 2
        }

        let indexData = Data(bytesNoCopy: idxBuf.contents(), count: indexByteLength, deallocator: .none)
        let element = SCNGeometryElement(
            data: indexData,
            primitiveType: .triangles,
            primitiveCount: count * 2,
            bytesPerIndex: MemoryLayout<UInt32>.size
        )

        let boundExtent = max(180.0, earthRadius * 95.0)
        let geomA = Self.buildGeometry(
            dynamicBuffer: dynA,
            staticBuffer: statBuf,
            element: element,
            totalVertices: totalVertices,
            material: sharedMaterial,
            boundExtent: boundExtent
        )
        let geomB = Self.buildGeometry(
            dynamicBuffer: dynB,
            staticBuffer: statBuf,
            element: element,
            totalVertices: totalVertices,
            material: sharedMaterial,
            boundExtent: boundExtent
        )

        self.dynamicBufferA = dynA
        self.dynamicBufferB = dynB
        self.staticBuffer = statBuf
        self.indexBuffer = idxBuf
        self.compactPositionsA = posA
        self.compactPositionsB = posB
        self.compactVelocitiesA = velA
        self.compactVelocitiesB = velB
        self.compactSpeedsA = spdA
        self.compactSpeedsB = spdB
        self.geometryA = geomA
        self.geometryB = geomB
        self.activeIsA = true
        geomToAssign = geomA
        lock.unlock()

        setEarthRadius(earthRadius)
        self.cloudNode.geometry = geomToAssign
    }

    /// Updates per-satellite visibility filter in-place (< 0.08 ms) when `Regulus` `BodySelectionViewController`
    /// applies an explicit subset of allowed NORAD IDs.
    func updateAllowedNoradFilter(records: ContiguousArray<CompactSatRecord>, allowedNoradIDs: Set<Int>?) {
        lock.lock()
        defer { lock.unlock() }
        guard !isTornDown, let statBuf = staticBuffer, satelliteCount == records.count else { return }
        let statPtr = statBuf.contents().assumingMemoryBound(to: StaticQuadVertex.self)
        let zeroBits = floatToHalfBits(0.0)

        for i in 0..<satelliteCount {
            let sat = records[i]
            let allowed = allowedNoradIDs?.contains(sat.noradID) ?? true
            let catBits = allowed ? floatToHalfBits(Float(sat.category.bitMask)) : zeroBits
            let vBase = i * 4
            statPtr[vBase].masks.x = catBits
            statPtr[vBase + 1].masks.x = catBits
            statPtr[vBase + 2].masks.x = catBits
            statPtr[vBase + 3].masks.x = catBits
        }
    }

    private static func buildGeometry(
        dynamicBuffer: MTLBuffer,
        staticBuffer: MTLBuffer,
        element: SCNGeometryElement,
        totalVertices: Int,
        material: SCNMaterial,
        boundExtent: Float
    ) -> SCNGeometry {
        let dynStride = MemoryLayout<SatelliteDynamicVertex>.stride
        let statStride = MemoryLayout<StaticQuadVertex>.stride

        let vertexSource = SCNGeometrySource(
            buffer: dynamicBuffer,
            vertexFormat: .float3,
            semantic: .vertex,
            vertexCount: totalVertices,
            dataOffset: 0,
            dataStride: dynStride
        )
        let normalSource = SCNGeometrySource(
            buffer: dynamicBuffer,
            vertexFormat: .float3,
            semantic: .normal,
            vertexCount: totalVertices,
            dataOffset: 16,
            dataStride: dynStride
        )
        let uv0Source = SCNGeometrySource(
            buffer: staticBuffer,
            vertexFormat: .half2,
            semantic: .texcoord,
            vertexCount: totalVertices,
            dataOffset: 0,
            dataStride: statStride
        )
        let uv1Source = SCNGeometrySource(
            buffer: staticBuffer,
            vertexFormat: .half2,
            semantic: .texcoord,
            vertexCount: totalVertices,
            dataOffset: 4,
            dataStride: statStride
        )
        let uv2Source = SCNGeometrySource(
            buffer: staticBuffer,
            vertexFormat: .half2,
            semantic: .texcoord,
            vertexCount: totalVertices,
            dataOffset: 8,
            dataStride: statStride
        )
        let uv3Source = SCNGeometrySource(
            buffer: staticBuffer,
            vertexFormat: .half2,
            semantic: .texcoord,
            vertexCount: totalVertices,
            dataOffset: 12,
            dataStride: statStride
        )
        let uv4Source = SCNGeometrySource(
            buffer: staticBuffer,
            vertexFormat: .float2,
            semantic: .texcoord,
            vertexCount: totalVertices,
            dataOffset: 16,
            dataStride: statStride
        )
        let uv5Source = SCNGeometrySource(
            buffer: staticBuffer,
            vertexFormat: .half2,
            semantic: .texcoord,
            vertexCount: totalVertices,
            dataOffset: 0,
            dataStride: statStride
        )

        let geometry = SCNGeometry(
            sources: [vertexSource, normalSource, uv0Source, uv1Source, uv2Source, uv3Source, uv4Source, uv5Source],
            elements: [element]
        )
        geometry.materials = [material]
        geometry.boundingBox = (
            min: makePlatformSCNVector3(-boundExtent, -boundExtent, -boundExtent),
            max: makePlatformSCNVector3(boundExtent, boundExtent, boundExtent)
        )
        return geometry
    }

    func propagateBackBufferAndSwap(
        propagator: EarthSatelliteBatchPropagator,
        at date: Date,
        earthSceneRadius: Float,
        coordinateFrame: EarthCoordinateFrame,
        commitSceneOnMain: Bool = true
    ) -> Double {
        lock.lock()
        guard !isTornDown else {
            lock.unlock()
            return 0.0
        }
        let writeToB = activeIsA
        let targetMTL = writeToB ? dynamicBufferB : dynamicBufferA
        let targetPos = writeToB ? compactPositionsB : compactPositionsA
        let targetVel = writeToB ? compactVelocitiesB : compactVelocitiesA
        let targetSpd = writeToB ? compactSpeedsB : compactSpeedsA
        let nextGeom = writeToB ? geometryB : geometryA
        let count = satelliteCount
        lock.unlock()

        guard let mtlBuf = targetMTL,
              let posBuf = targetPos,
              let velBuf = targetVel,
              let spdBuf = targetSpd,
              let geom = nextGeom else {
            return 0.0
        }

        let quadPtr = mtlBuf.contents().assumingMemoryBound(to: SatelliteDynamicVertex.self)
        let propTimestamp = CFAbsoluteTimeGetCurrent()
        let elapsedMs = propagator.propagateIntoBuffers(
            at: date,
            earthSceneRadius: earthSceneRadius,
            coordinateFrame: coordinateFrame,
            quadVertexOut: quadPtr,
            compactPositionOut: posBuf,
            compactVelocityOut: velBuf
        )
        for i in 0..<count {
            spdBuf[i] = max(0.0, quadPtr[i * 4].positionAndSpeed.w)
        }

        lock.lock()
        guard !isTornDown else {
            lock.unlock()
            return elapsedMs
        }
        activeIsA = !writeToB
        activePropTimestamp = propTimestamp
        lock.unlock()

        let applyGeometry = { [weak self] in
            guard let self = self else { return }
            self.lock.lock()
            let tornDown = self.isTornDown
            self.lock.unlock()
            guard !tornDown else { return }

            SCNTransaction.begin()
            SCNTransaction.disableActions = true
            self.cloudNode.geometry = geom
            self.sharedMaterial.setValue(NSNumber(value: Float(0.0)), forKey: "u_deltaTime")
            SCNTransaction.commit()
        }

        if commitSceneOnMain && !Thread.isMainThread {
            DispatchQueue.main.async(execute: applyGeometry)
        } else {
            applyGeometry()
        }

        return elapsedMs
    }

    func updateFrameUniforms(sceneTime: TimeInterval, sunDirection: SIMD3<Float>) {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        if isTornDown {
            lock.unlock()
            return
        }
        let dt = Float(max(0.0, min(now - activePropTimestamp, 1.5)))
        let animT = Float(now - startMediaTime)
        if lastRenderTime > 0 {
            let frameDelta = sceneTime - lastRenderTime
            if frameDelta > 0.001 && frameDelta < 0.5 {
                let instFPS = 1.0 / frameDelta
                smoothedFPS = smoothedFPS * 0.90 + instFPS * 0.10
            }
        }
        lastRenderTime = sceneTime
        lock.unlock()

        let sLen = simd_length(sunDirection)
        let norm = sLen > 1e-4 ? (sunDirection / sLen) : SIMD3<Float>(0.6667, 0.3333, 0.6667)

        sharedMaterial.setValue(NSNumber(value: dt), forKey: "u_deltaTime")
        sharedMaterial.setValue(NSNumber(value: animT), forKey: "u_animTime")
        sharedMaterial.setValue(NSValue(scnVector3: makePlatformSCNVector3(norm.x, norm.y, norm.z)), forKey: "u_sunDirection")
    }

    func currentSmoothedFPS() -> Double {
        lock.lock()
        defer { lock.unlock() }
        return smoothedFPS
    }

    func extrapolatedLocalState(at index: Int) -> (position: SIMD3<Float>, altitudeKm: Float, speedKmS: Float)? {
        lock.lock()
        defer { lock.unlock() }
        guard !isTornDown else { return nil }
        let pos = activeIsA ? compactPositionsA : compactPositionsB
        let vel = activeIsA ? compactVelocitiesA : compactVelocitiesB
        let spd = activeIsA ? compactSpeedsA : compactSpeedsB
        guard let p = pos, let v = vel, let s = spd, index >= 0, index < satelliteCount else { return nil }
        let raw = p[index]
        guard raw.w >= 0 else { return nil }
        let dt = Float(max(0.0, min(CFAbsoluteTimeGetCurrent() - activePropTimestamp, 1.5)))
        let extrap = SIMD3<Float>(raw.x, raw.y, raw.z) + v[index] * dt
        return (extrap, raw.w, s[index])
    }

    func withActiveSnapshot<R>(
        _ body: (_ positions: UnsafePointer<SIMD4<Float>>, _ velocities: UnsafePointer<SIMD3<Float>>, _ dt: Float, _ count: Int) -> R
    ) -> R? {
        lock.lock()
        defer { lock.unlock() }
        guard !isTornDown else { return nil }
        let pos = activeIsA ? compactPositionsA : compactPositionsB
        let vel = activeIsA ? compactVelocitiesA : compactVelocitiesB
        guard let p = pos, let v = vel, satelliteCount > 0 else { return nil }
        let dt = Float(max(0.0, min(CFAbsoluteTimeGetCurrent() - activePropTimestamp, 1.5)))
        return body(UnsafePointer(p), UnsafePointer(v), dt, satelliteCount)
    }

    func applyConfig(_ config: AOSEarthSatRenderConfig) {
        cloudNode.isHidden = !config.isVisible
        setResolutionTier(config.voxelTier)
        sharedMaterial.setValue(NSNumber(value: Float(config.categoryMask)), forKey: "u_categoryMask")
        sharedMaterial.setValue(NSNumber(value: Float(config.frequencyBandMask)), forKey: "u_bandMask")
        sharedMaterial.setValue(NSNumber(value: Float(config.colorMode.rawValue)), forKey: "u_colorMode")
        // Map friendly 0.4..2.2 apparentScale multiplier around calibrated 0.0086 baseline
        let baseGlyph: Float = 0.0086 * max(0.25, min(config.apparentScale, 3.5))
        sharedMaterial.setValue(NSNumber(value: baseGlyph), forKey: "u_glyphScale")
        sharedMaterial.setValue(NSNumber(value: config.lighting.hdrSpecularBoost), forKey: "u_hdrBoost")
        sharedMaterial.setValue(NSNumber(value: config.lighting.shimmerIntensity), forKey: "u_shimmerIntensity")
        sharedMaterial.setValue(NSNumber(value: Float(config.lighting.isEnabled ? 1.0 : 0.0)), forKey: "u_lightingEnabled")
        sharedMaterial.setValue(NSNumber(value: Float(config.lighting.earthUmbraAndEarthshineEnabled ? 1.0 : 0.0)), forKey: "u_earthUmbraEnabled")
        sharedMaterial.setValue(NSNumber(value: Float(config.lighting.debrisTumbleEnabled ? 1.0 : 0.0)), forKey: "u_debrisTumbleEnabled")
    }

    func setSelectedIndex(_ index: Int?) {
        sharedMaterial.setValue(NSNumber(value: Float(index ?? -1)), forKey: "u_selectedIndex")
    }

    private static func makeDummyWhiteCGImage() -> CGImage? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        var pixels = [UInt8](repeating: 255, count: 4 * 4 * 4)
        return pixels.withUnsafeMutableBytes { rawPtr -> CGImage? in
            guard let base = rawPtr.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: 4,
                    height: 4,
                    bitsPerComponent: 8,
                    bytesPerRow: 16,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else {
                return nil
            }
            return ctx.makeImage()
        }
    }
}

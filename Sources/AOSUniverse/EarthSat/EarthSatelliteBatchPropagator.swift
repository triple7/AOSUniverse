//
//  EarthSatelliteBatchPropagator.swift
//  AOSUniverse
//

import Foundation
import SGP4
@preconcurrency import SwiftCelesTrak
import simd

/// Coordinate frame convention of the host scene's Earth container node.
internal enum EarthCoordinateFrame: Sendable {
    /// `Regulus` (`AI_Regulus`): outer `"Earth"` node is inertial TEME (`+Z` North, `+X` Vernal Equinox, `+Y` 90°),
    /// while inner `"Earth_geometry"` rotates by `sidereelQuat(around +Z) * geoToEuclid`.
    case temeZNorth

    /// `AOSPlanetViewer`: `"Earth_geometry"` is an unrotated `SCNSphere` whose texture North Pole is `+Y`
    /// (`+Y` North, `+Z` Prime Meridian, `+X` 90°E).
    case ecefYNorth
}

/// 32-byte tightly packed dynamic vertex written directly into shared Metal buffers (4 vertices per billboard quad).
internal struct SatelliteDynamicVertex: Sendable {
    var positionAndSpeed: SIMD4<Float>    // xyz: SceneKit Earth-local pos, w: speed (km/s) or -1 if invalid
    var velocityAndAltitude: SIMD4<Float> // xyz: SceneKit Earth-local vel (units/s), w: altitude (km)

    @inlinable
    init(
        positionAndSpeed: SIMD4<Float> = .zero,
        velocityAndAltitude: SIMD4<Float> = .zero
    ) {
        self.positionAndSpeed = positionAndSpeed
        self.velocityAndAltitude = velocityAndAltitude
    }
}

/// Dual single-draw-call 3D orbit polylines in the host scene's Earth-local coordinate frame.
public struct AOSEarthSatOrbitPaths: Sendable {
    public let noradID: Int
    public let orbitalPeriodMinutes: Double
    public let inertialPoints: [SIMD3<Float>]
    public let earthAdjustedPoints: [SIMD3<Float>]
}

/// Thread-safe, zero-heap-allocation batch SGP4 propagator writing directly into GPU/CPU buffers.
/// Uses `SwiftSGP4`'s C `SGP4` module directly without modifying `SwiftSGP4`.
internal final class EarthSatelliteBatchPropagator: @unchecked Sendable {
    static let earthEquatorialRadiusKm: Double = 6_378.137
    private static let earthRotationRadPerSec: Double = 7.2921151467e-5
    private static let jd1950: Double = 2_433_281.5

    let records: ContiguousArray<CompactSatRecord>
    let count: Int
    let noradToIndex: [Int: Int]

    private let satRecs: ContiguousArray<elsetrec>
    private let jdEpochs: ContiguousArray<Double>
    private let meanMotions: ContiguousArray<Double>

    var estimatedMemoryBytes: Int {
        count * (
            MemoryLayout<elsetrec>.stride +
            MemoryLayout<Double>.stride * 2 +
            MemoryLayout<CompactSatRecord>.stride +
            24
        )
    }

    init(satellites: [EnrichedSatellite]) {
        let piVal = 3.14159265358979323846
        let deg2rad = piVal / 180.0
        let minPDay = 1_440.0
        let xpdotp = minPDay / (2.0 * piVal)
        let xpdotInv = xpdotp * minPDay
        let xpdotInv2 = xpdotp * minPDay * minPDay
        let opsMode = CChar(UInt8(ascii: "a"))

        var compactRecords = ContiguousArray<CompactSatRecord>()
        compactRecords.reserveCapacity(satellites.count)
        var recs = ContiguousArray<elsetrec>()
        recs.reserveCapacity(satellites.count)
        var epochs = ContiguousArray<Double>()
        epochs.reserveCapacity(satellites.count)
        var motions = ContiguousArray<Double>()
        motions.reserveCapacity(satellites.count)
        var lookup: [Int: Int] = [:]
        lookup.reserveCapacity(satellites.count)

        var genSatNum: (CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar) = (77, 77, 77, 77, 77, 77, 0, 0, 0)

        for sat in satellites {
            let target = sat.target
            guard let jdEpoch = Self.parseOMMEpochToJD(target.EPOCH) else { continue }

            var satrec = elsetrec()
            satrec.noradID = Int32(clamping: target.NORAD_CAT_ID)
            satrec.elnum = target.ELEMENT_SET_NO
            satrec.revnum = target.REV_AT_EPOCH
            satrec.classification = target.CLASSIFICATION_TYPE.utf8.first.map { CChar(bitPattern: $0) } ?? CChar(UInt8(ascii: "U"))
            satrec.ephtype = 0

            withUnsafeMutableBytes(of: &genSatNum) { rawSatNum in
                let satNumPtr = rawSatNum.baseAddress!.assumingMemoryBound(to: CChar.self)
                _ = sgp4init(
                    wgs72,
                    opsMode,
                    satNumPtr,
                    jdEpoch - Self.jd1950,
                    target.BSTAR,
                    target.MEAN_MOTION_DOT / xpdotInv,
                    target.MEAN_MOTION_DDOT / xpdotInv2,
                    target.ECCENTRICITY,
                    target.ARG_OF_PERICENTER * deg2rad,
                    target.INCLINATION * deg2rad,
                    target.MEAN_ANOMALY * deg2rad,
                    target.MEAN_MOTION / xpdotp,
                    target.RA_OF_ASC_NODE * deg2rad,
                    &satrec
                )
            }

            guard satrec.error == 0 else { continue }
            let idx = recs.count
            recs.append(satrec)
            epochs.append(jdEpoch)
            motions.append(target.MEAN_MOTION)
            compactRecords.append(CompactSatRecord(from: sat))
            lookup[target.NORAD_CAT_ID] = idx
        }

        self.records = compactRecords
        self.satRecs = recs
        self.jdEpochs = epochs
        self.meanMotions = motions
        self.noradToIndex = lookup
        self.count = recs.count
    }

    @inline(__always)
    static func dateToJulianDate(_ date: Date) -> Double {
        (date.timeIntervalSince1970 / 86_400.0) + 2_440_587.5
    }

    /// Fast zero-allocation ISO-8601 OMM epoch string (`"yyyy-MM-dd'T'HH:mm:ss.SSSSSS"`) -> Julian Date converter.
    static func parseOMMEpochToJD(_ epoch: String) -> Double? {
        let utf8 = Array(epoch.utf8)
        guard utf8.count >= 19 else { return nil }

        @inline(__always)
        func parseInt(_ start: Int, _ len: Int) -> Int? {
            var val = 0
            for i in start..<(start + len) {
                let b = utf8[i]
                guard b >= 48 && b <= 57 else { return nil }
                val = val * 10 + Int(b - 48)
            }
            return val
        }

        guard let year = parseInt(0, 4),
              let month = parseInt(5, 2),
              let day = parseInt(8, 2),
              let hour = parseInt(11, 2),
              let minute = parseInt(14, 2),
              let secInt = parseInt(17, 2) else {
            return nil
        }

        var fracSec = 0.0
        if utf8.count > 20 && utf8[19] == 46 { // '.'
            var scale = 0.1
            for i in 20..<utf8.count {
                let b = utf8[i]
                guard b >= 48 && b <= 57 else { break }
                fracSec += Double(b - 48) * scale
                scale *= 0.1
            }
        }
        let sec = Double(secInt) + fracSec

        let a = 367.0 * Double(year)
        let b = floor((7.0 * (Double(year) + floor(Double(month + 9) / 12.0))) * 0.25)
        let c = floor(275.0 * Double(month) / 9.0)
        let d = Double(day) + 1_721_013.5
        let dayFraction = ((sec / 60.0 + Double(minute)) / 60.0 + Double(hour)) / 24.0
        return a - b + c + d + dayFraction
    }

    @discardableResult
    func propagateIntoBuffers(
        at date: Date,
        earthSceneRadius: Float,
        coordinateFrame: EarthCoordinateFrame,
        quadVertexOut: UnsafeMutablePointer<SatelliteDynamicVertex>,
        compactPositionOut: UnsafeMutablePointer<SIMD4<Float>>?,
        compactVelocityOut: UnsafeMutablePointer<SIMD3<Float>>? = nil
    ) -> Double {
        guard count > 0 else { return 0.0 }
        let startTime = CFAbsoluteTimeGetCurrent()

        let currentJd = Self.dateToJulianDate(date)
        let gmst = gstime(currentJd)
        let cosG = cos(gmst)
        let sinG = sin(gmst)
        let kmToScene = Double(earthSceneRadius) / Self.earthEquatorialRadiusKm
        let omega = Self.earthRotationRadPerSec
        let earthR = Self.earthEquatorialRadiusKm

        let quadAddr = Int(bitPattern: quadVertexOut)
        let posAddr = compactPositionOut.map { Int(bitPattern: $0) }
        let velAddr = compactVelocityOut.map { Int(bitPattern: $0) }

        let processorCount = max(2, ProcessInfo.processInfo.activeProcessorCount)
        let chunkCount = min(count, processorCount * 2)
        let chunkSize = (count + chunkCount - 1) / chunkCount

        DispatchQueue.concurrentPerform(iterations: chunkCount) { chunkIndex in
            let start = chunkIndex * chunkSize
            let end = min(start + chunkSize, self.count)
            guard start < end else { return }

            let qPtr = UnsafeMutablePointer<SatelliteDynamicVertex>(bitPattern: quadAddr)!
            let pPtr = posAddr.flatMap { UnsafeMutablePointer<SIMD4<Float>>(bitPattern: $0) }
            let vPtrOut = velAddr.flatMap { UnsafeMutablePointer<SIMD3<Float>>(bitPattern: $0) }

            for i in start..<end {
                var satrec = self.satRecs[i]
                let tsinceMinutes = (currentJd - self.jdEpochs[i]) * 1_440.0

                var ro: (Double, Double, Double) = (0, 0, 0)
                var vo: (Double, Double, Double) = (0, 0, 0)
                let ok = withUnsafeMutableBytes(of: &ro) { rRaw in
                    withUnsafeMutableBytes(of: &vo) { vRaw in
                        sgp4(
                            &satrec,
                            tsinceMinutes,
                            rRaw.baseAddress!.assumingMemoryBound(to: Double.self),
                            vRaw.baseAddress!.assumingMemoryBound(to: Double.self)
                        )
                    }
                }

                let rMagSq = ro.0 * ro.0 + ro.1 * ro.1 + ro.2 * ro.2
                if !ok || satrec.error != 0 || !rMagSq.isFinite || rMagSq < (6_390.0 * 6_390.0) || rMagSq > (600_000.0 * 600_000.0) {
                    let dead = SatelliteDynamicVertex(
                        positionAndSpeed: SIMD4<Float>(0, 0, 0, -1),
                        velocityAndAltitude: .zero
                    )
                    let base4 = i * 4
                    qPtr[base4] = dead
                    qPtr[base4 + 1] = dead
                    qPtr[base4 + 2] = dead
                    qPtr[base4 + 3] = dead
                    pPtr?[i] = SIMD4<Float>(0, 0, 0, -1)
                    vPtrOut?[i] = .zero
                    continue
                }

                let rKm = sqrt(rMagSq)
                let altKm = Float(rKm - earthR)
                let speedKmS = Float(sqrt(vo.0 * vo.0 + vo.1 * vo.1 + vo.2 * vo.2))

                let posScn: SIMD3<Float>
                let velScn: SIMD3<Float>

                switch coordinateFrame {
                case .temeZNorth:
                    posScn = SIMD3<Float>(
                        Float(ro.0 * kmToScene),
                        Float(ro.1 * kmToScene),
                        Float(ro.2 * kmToScene)
                    )
                    velScn = SIMD3<Float>(
                        Float(vo.0 * kmToScene),
                        Float(vo.1 * kmToScene),
                        Float(vo.2 * kmToScene)
                    )

                case .ecefYNorth:
                    let xEcef = cosG * ro.0 + sinG * ro.1
                    let yEcef = -sinG * ro.0 + cosG * ro.1
                    let zEcef = ro.2

                    let vxEcef = (cosG * vo.0 + sinG * vo.1) + omega * yEcef
                    let vyEcef = (-sinG * vo.0 + cosG * vo.1) - omega * xEcef
                    let vzEcef = vo.2

                    posScn = SIMD3<Float>(
                        Float(yEcef * kmToScene),
                        Float(zEcef * kmToScene),
                        Float(xEcef * kmToScene)
                    )
                    velScn = SIMD3<Float>(
                        Float(vyEcef * kmToScene),
                        Float(vzEcef * kmToScene),
                        Float(vxEcef * kmToScene)
                    )
                }

                let dyn = SatelliteDynamicVertex(
                    positionAndSpeed: SIMD4<Float>(posScn.x, posScn.y, posScn.z, speedKmS),
                    velocityAndAltitude: SIMD4<Float>(velScn.x, velScn.y, velScn.z, altKm)
                )

                let base4 = i * 4
                qPtr[base4] = dyn
                qPtr[base4 + 1] = dyn
                qPtr[base4 + 2] = dyn
                qPtr[base4 + 3] = dyn
                pPtr?[i] = SIMD4<Float>(posScn.x, posScn.y, posScn.z, altKm)
                vPtrOut?[i] = velScn
            }
        }

        return (CFAbsoluteTimeGetCurrent() - startTime) * 1_000.0
    }

    /// Generates both Inertial (ECI) and Earth-Adjusted (rotating ground-track) 3D orbit polylines
    /// in the host scene's Earth-local coordinate frame, guaranteed to intersect the satellite at `t = referenceDate`.
    func generateOrbitPaths(
        noradID: Int,
        referenceDate: Date,
        earthSceneRadius: Float,
        coordinateFrame: EarthCoordinateFrame,
        sampleCount: Int = 240,
        orbitsToProject: Double = 1.02
    ) -> AOSEarthSatOrbitPaths? {
        guard let idx = noradToIndex[noradID], sampleCount >= 16 else { return nil }
        let meanMotion = max(0.2, meanMotions[idx])
        let periodMinutes = 1_440.0 / meanMotion
        let totalMinutes = min(max(periodMinutes * orbitsToProject, 92.0), 1_500.0)
        let stepMinutes = totalMinutes / Double(sampleCount - 1)

        let refJd = Self.dateToJulianDate(referenceDate)
        let epochJd = jdEpochs[idx]
        let gmst0 = gstime(refJd)
        let cosG0 = cos(gmst0)
        let sinG0 = sin(gmst0)
        let kmToScene = Double(earthSceneRadius) / Self.earthEquatorialRadiusKm

        var inertialPts: [SIMD3<Float>] = []
        var adjustedPts: [SIMD3<Float>] = []
        inertialPts.reserveCapacity(sampleCount)
        adjustedPts.reserveCapacity(sampleCount)

        for step in 0..<sampleCount {
            let dtMinutes = Double(step) * stepMinutes
            let sampleJd = refJd + (dtMinutes / 1_440.0)
            let tsince = (sampleJd - epochJd) * 1_440.0

            var satrec = satRecs[idx]
            var ro: (Double, Double, Double) = (0, 0, 0)
            var vo: (Double, Double, Double) = (0, 0, 0)
            let ok = withUnsafeMutableBytes(of: &ro) { rRaw in
                withUnsafeMutableBytes(of: &vo) { vRaw in
                    sgp4(
                        &satrec,
                        tsince,
                        rRaw.baseAddress!.assumingMemoryBound(to: Double.self),
                        vRaw.baseAddress!.assumingMemoryBound(to: Double.self)
                    )
                }
            }
            guard ok, satrec.error == 0, ro.0.isFinite, ro.1.isFinite, ro.2.isFinite else { continue }

            let gmstT = gstime(sampleJd)

            switch coordinateFrame {
            case .temeZNorth:
                inertialPts.append(
                    SIMD3<Float>(
                        Float(ro.0 * kmToScene),
                        Float(ro.1 * kmToScene),
                        Float(ro.2 * kmToScene)
                    )
                )
                let dG = gmstT - gmst0
                let cD = cos(dG)
                let sD = sin(dG)
                let xAdj = cD * ro.0 + sD * ro.1
                let yAdj = -sD * ro.0 + cD * ro.1
                let zAdj = ro.2
                adjustedPts.append(
                    SIMD3<Float>(
                        Float(xAdj * kmToScene),
                        Float(yAdj * kmToScene),
                        Float(zAdj * kmToScene)
                    )
                )

            case .ecefYNorth:
                let xInert = cosG0 * ro.0 + sinG0 * ro.1
                let yInert = -sinG0 * ro.0 + cosG0 * ro.1
                let zInert = ro.2
                inertialPts.append(
                    SIMD3<Float>(
                        Float(yInert * kmToScene),
                        Float(zInert * kmToScene),
                        Float(xInert * kmToScene)
                    )
                )
                let cosGT = cos(gmstT)
                let sinGT = sin(gmstT)
                let xAdj = cosGT * ro.0 + sinGT * ro.1
                let yAdj = -sinGT * ro.0 + cosGT * ro.1
                let zAdj = ro.2
                adjustedPts.append(
                    SIMD3<Float>(
                        Float(yAdj * kmToScene),
                        Float(zAdj * kmToScene),
                        Float(xAdj * kmToScene)
                    )
                )
            }
        }

        return AOSEarthSatOrbitPaths(
            noradID: noradID,
            orbitalPeriodMinutes: periodMinutes,
            inertialPoints: inertialPts,
            earthAdjustedPoints: adjustedPts
        )
    }

    /// Propagates raw TEME `[x_km, y_km, z_km]` positions for an array of target Julian Dates
    /// (used by `Regulus` `CelestialUtilities.swift` for 10-day sky-elevation plots).
    func propagateTargetJulianDates(_ targetJds: [Double], noradID: Int) -> [[Double]] {
        guard let idx = noradToIndex[noradID], !targetJds.isEmpty else {
            return Array(repeating: [0.0, 0.0, 0.0], count: targetJds.count)
        }
        let epochJd = jdEpochs[idx]
        var output: [[Double]] = Array(repeating: [0.0, 0.0, 0.0], count: targetJds.count)
        for (i, targetJd) in targetJds.enumerated() {
            var satrec = satRecs[idx]
            let tsince = (targetJd - epochJd) * 1_440.0
            var ro: (Double, Double, Double) = (0, 0, 0)
            var vo: (Double, Double, Double) = (0, 0, 0)
            let ok = withUnsafeMutableBytes(of: &ro) { rRaw in
                withUnsafeMutableBytes(of: &vo) { vRaw in
                    sgp4(
                        &satrec,
                        tsince,
                        rRaw.baseAddress!.assumingMemoryBound(to: Double.self),
                        vRaw.baseAddress!.assumingMemoryBound(to: Double.self)
                    )
                }
            }
            if ok && satrec.error == 0 {
                output[i] = [ro.0, ro.1, ro.2]
            } else {
                output[i] = [0.0, 0.0, 0.0]
            }
        }
        return output
    }
}

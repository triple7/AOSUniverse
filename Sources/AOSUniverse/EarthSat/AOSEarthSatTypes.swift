//
//  AOSEarthSatTypes.swift
//  AOSUniverse
//

import Foundation
@preconcurrency import SwiftCelesTrak

extension AOSBody: @unchecked Sendable {}

/// Shared 3D GPU voxel atlas resolution tiers (49 real-life NASA & constellation templates, zero-waste 2D slice-folded layout):
/// - `.tier8`:  8×8×8 fine + 4×4×4 coarse MIP     (   27 KB VRAM)
/// - `.tier16`: 16×16×16 fine + 8×8×8 coarse      (  220 KB VRAM)
/// - `.tier32`: 32×32×32 fine + 16×16×16 coarse   (1,764 KB VRAM)
/// - `.tier64`: 64×64×64 fine + 32×32×32 coarse   (13.78 MB VRAM) [Canonical Master Basis & Default]
public enum AOSVoxelResolutionTier: String, Codable, CaseIterable, Identifiable, Sendable {
    case tier8 = "A"
    case tier16 = "B"
    case tier32 = "C"
    case tier64 = "D"

    public static let defaultTier: AOSVoxelResolutionTier = .tier64
    public static let templateCount: Int = 49

    public var id: String { rawValue }

    public var fineGridSize: Int {
        switch self {
        case .tier8:  return 8
        case .tier16: return 16
        case .tier32: return 32
        case .tier64: return 64
        }
    }

    public var coarseGridSize: Int { fineGridSize / 2 }
    internal var fineZCols: Int { fineGridSize / 2 }
    internal var fineZRows: Int { 2 }
    internal var templateStripHeight: Int { fineGridSize * fineZRows }
    internal var coarseZRows: Int { 4 }
    internal var coarseZCols: Int { max(1, coarseGridSize / 4) }
    internal var fineAtlasWidth: Int { fineZCols * fineGridSize }
    internal var coarseAtlasWidth: Int { coarseZCols * coarseGridSize }
    public var atlasWidth: Int { fineAtlasWidth + coarseAtlasWidth }
    public var atlasHeight: Int { Self.templateCount * templateStripHeight }
    public var atlasByteSize: Int { atlasWidth * atlasHeight }
    public var atlasKilobytes: Int { atlasByteSize / 1024 }
    public var maxDDAStepsFine: Int { fineGridSize * 3 - 1 }
    public var maxDDAStepsCoarse: Int { coarseGridSize * 3 - 1 }
    public var compactLabel: String { "\(fineGridSize)³" }
    public var hudSegmentLabel: String { "\(rawValue):\(fineGridSize)³" }
    public var dimensionsLabel: String { "\(fineGridSize)×\(fineGridSize)×\(fineGridSize)" }
}

/// GPU spacecraft base-body color scheme (`realistic` uses full NASA physical aerospace material colors).
public enum AOSEarthSatColorMode: Int, Codable, CaseIterable, Identifiable, Sendable {
    case realistic = 3
    case category = 0
    case frequencyBand = 1
    case orbitalRegime = 2

    public var id: Int { rawValue }

    public var title: String {
        switch self {
        case .realistic:     return "REALISTIC"
        case .category:      return "CATEGORY"
        case .frequencyBand: return "RF BAND"
        case .orbitalRegime: return "ORBIT SHELL"
        }
    }
}

/// Orbital altitude/period shell classification.
public enum AOSEarthSatOrbitalRegime: UInt8, Codable, CaseIterable, Identifiable, Sendable {
    case leo = 0
    case meo = 1
    case geo = 2
    case heo = 3

    public var id: UInt8 { rawValue }

    public var shortCode: String {
        switch self {
        case .leo: return "LEO"
        case .meo: return "MEO"
        case .geo: return "GEO"
        case .heo: return "HEO"
        }
    }

    public var displayName: String {
        switch self {
        case .leo: return "LEO (<2,000 km)"
        case .meo: return "MEO (2,000–35,000 km)"
        case .geo: return "GEO (~35,786 km)"
        case .heo: return "HEO (Elliptical)"
        }
    }

    public static func classify(meanMotionRevPerDay: Double, eccentricity: Double) -> AOSEarthSatOrbitalRegime {
        if eccentricity >= 0.25 { return .heo }
        if meanMotionRevPerDay >= 11.25 { return .leo }
        if meanMotionRevPerDay >= 0.90 && meanMotionRevPerDay <= 1.12 { return .geo }
        if meanMotionRevPerDay > 1.12 { return .meo }
        return .heo
    }
}

/// ITU radio-frequency band bitmask (9 bits: HF .. Ka) for instant GPU uniform filtering.
public struct AOSEarthSatBandMask: OptionSet, Codable, Hashable, Sendable {
    public let rawValue: UInt16
    public init(rawValue: UInt16) { self.rawValue = rawValue }

    public static let hf     = AOSEarthSatBandMask(rawValue: 1 << 0) // 3 - 30 MHz
    public static let vhf    = AOSEarthSatBandMask(rawValue: 1 << 1) // 30 - 300 MHz
    public static let uhf    = AOSEarthSatBandMask(rawValue: 1 << 2) // 300 MHz - 1 GHz
    public static let lBand  = AOSEarthSatBandMask(rawValue: 1 << 3) // 1 - 2 GHz
    public static let sBand  = AOSEarthSatBandMask(rawValue: 1 << 4) // 2 - 4 GHz
    public static let cBand  = AOSEarthSatBandMask(rawValue: 1 << 5) // 4 - 8 GHz
    public static let xBand  = AOSEarthSatBandMask(rawValue: 1 << 6) // 8 - 12 GHz
    public static let kuBand = AOSEarthSatBandMask(rawValue: 1 << 7) // 12 - 18 GHz
    public static let kaBand = AOSEarthSatBandMask(rawValue: 1 << 8) // 18 - 40+ GHz

    public static let allBands = AOSEarthSatBandMask(rawValue: 0x01FF)

    public static func fromFrequencyHz(_ hz: Double) -> AOSEarthSatBandMask {
        guard hz > 0 else { return [] }
        let mhz = hz / 1_000_000.0
        switch mhz {
        case ..<30.0:          return .hf
        case 30.0..<300.0:     return .vhf
        case 300.0..<1_000.0:  return .uhf
        case 1_000.0..<2_000.0: return .lBand
        case 2_000.0..<4_000.0: return .sBand
        case 4_000.0..<8_000.0: return .cBand
        case 8_000.0..<12_000.0: return .xBand
        case 12_000.0..<18_000.0: return .kuBand
        default:               return .kaBand
        }
    }

    public var dominantBandIndex: UInt8 {
        if contains(.kaBand) { return 9 }
        if contains(.kuBand) { return 8 }
        if contains(.xBand)  { return 7 }
        if contains(.cBand)  { return 6 }
        if contains(.sBand)  { return 5 }
        if contains(.lBand)  { return 4 }
        if contains(.uhf)    { return 3 }
        if contains(.vhf)    { return 2 }
        if contains(.hf)     { return 1 }
        return 0
    }

    public var activeBandNames: [String] {
        var out: [String] = []
        if contains(.hf)     { out.append("HF") }
        if contains(.vhf)    { out.append("VHF") }
        if contains(.uhf)    { out.append("UHF") }
        if contains(.lBand)  { out.append("L") }
        if contains(.sBand)  { out.append("S") }
        if contains(.cBand)  { out.append("C") }
        if contains(.xBand)  { out.append("X") }
        if contains(.kuBand) { out.append("Ku") }
        if contains(.kaBand) { out.append("K/Ka") }
        return out
    }
}

/// Primary spacecraft mission / object category (11 categories mapped to 16-bit GPU filter mask).
public enum AOSEarthSatCategory: UInt8, Codable, CaseIterable, Identifiable, Sendable {
    case station        = 0
    case starlink       = 1
    case oneweb         = 2
    case gnss           = 3
    case weather        = 4
    case science        = 5
    case amateurCubeSat = 6
    case geoComm        = 7
    case rocketBody     = 8
    case debris         = 9
    case otherPayload   = 10

    public var id: UInt8 { rawValue }
    public var bitMask: UInt16 { UInt16(1) << UInt16(rawValue) }
    public static let allBitMask: UInt16 = 0x07FF

    public var displayName: String {
        switch self {
        case .station:        return "Space Stations"
        case .starlink:       return "Starlink"
        case .oneweb:         return "OneWeb"
        case .gnss:           return "GNSS / Navigation"
        case .weather:        return "Weather & Earth Obs"
        case .science:        return "Science & Deep Space"
        case .amateurCubeSat: return "Amateur & CubeSats"
        case .geoComm:        return "GEO Comms & Broadcast"
        case .rocketBody:     return "Rocket Boosters (R/B)"
        case .debris:         return "Debris & Fragments"
        case .otherPayload:   return "Comms & Other Payloads"
        }
    }
}

/// Future-ready per-material physical sunlight & solar shimmering configuration.
public struct AOSEarthSatLightingConfig: Codable, Equatable, Sendable {
    public var isEnabled: Bool
    public var shimmerIntensity: Float
    public var hdrSpecularBoost: Float
    public var earthUmbraAndEarthshineEnabled: Bool
    public var debrisTumbleEnabled: Bool

    public init(
        isEnabled: Bool = false,
        shimmerIntensity: Float = 1.0,
        hdrSpecularBoost: Float = 2.1,
        earthUmbraAndEarthshineEnabled: Bool = true,
        debrisTumbleEnabled: Bool = true
    ) {
        self.isEnabled = isEnabled
        self.shimmerIntensity = shimmerIntensity
        self.hdrSpecularBoost = hdrSpecularBoost
        self.earthUmbraAndEarthshineEnabled = earthUmbraAndEarthshineEnabled
        self.debrisTumbleEnabled = debrisTumbleEnabled
    }
}

/// Declarative runtime render configuration applied to `AOSEarthSatManager`.
public struct AOSEarthSatRenderConfig: Codable, Equatable, Sendable {
    public var isVisible: Bool
    public var categoryMask: UInt16
    public var frequencyBandMask: UInt16
    public var voxelTier: AOSVoxelResolutionTier
    public var colorMode: AOSEarthSatColorMode
    public var apparentScale: Float
    public var includeRocketBoosters: Bool
    public var includeRecentLaunches: Bool
    public var lighting: AOSEarthSatLightingConfig

    public init(
        isVisible: Bool = true,
        categoryMask: UInt16 = AOSEarthSatCategory.allBitMask,
        frequencyBandMask: UInt16 = AOSEarthSatBandMask.allBands.rawValue,
        voxelTier: AOSVoxelResolutionTier = .defaultTier,
        colorMode: AOSEarthSatColorMode = .realistic,
        apparentScale: Float = 1.0,
        includeRocketBoosters: Bool = true,
        includeRecentLaunches: Bool = true,
        lighting: AOSEarthSatLightingConfig = AOSEarthSatLightingConfig()
    ) {
        self.isVisible = isVisible
        self.categoryMask = categoryMask
        self.frequencyBandMask = frequencyBandMask
        self.voxelTier = voxelTier
        self.colorMode = colorMode
        self.apparentScale = apparentScale
        self.includeRocketBoosters = includeRocketBoosters
        self.includeRecentLaunches = includeRecentLaunches
        self.lighting = lighting
    }
}

/// Formatted property row returned by `AOSEarthSatManager.properties(for:)` for `Regulus` `DescriptionsTableViewController`.
public struct AOSBodyProperty: Equatable, Sendable {
    public let section: String
    public let label: String
    public let value: String

    public init(section: String, label: String, value: String) {
        self.section = section
        self.label = label
        self.value = value
    }
}

/// Read-only diagnostics and memory telemetry for the EarthSat voxel subsystem.
public struct AOSEarthSatTelemetry: Equatable, Sendable {
    public var isLoading: Bool
    public var statusMessage: String
    public var loadedCount: Int
    public var visibleCount: Int
    public var categoryCounts: [AOSEarthSatCategory: Int]
    public var smoothedFPS: Double
    public var lastSGP4ComputeMs: Double
    public var voxelVRAMBytes: Int
    public var metalBufferBytes: Int
    public var propagatorRAMBytes: Int
    public var usedCachedOrbits: Bool

    public init(
        isLoading: Bool = false,
        statusMessage: String = "Idle",
        loadedCount: Int = 0,
        visibleCount: Int = 0,
        categoryCounts: [AOSEarthSatCategory: Int] = [:],
        smoothedFPS: Double = 60.0,
        lastSGP4ComputeMs: Double = 0.0,
        voxelVRAMBytes: Int = 0,
        metalBufferBytes: Int = 0,
        propagatorRAMBytes: Int = 0,
        usedCachedOrbits: Bool = false
    ) {
        self.isLoading = isLoading
        self.statusMessage = statusMessage
        self.loadedCount = loadedCount
        self.visibleCount = visibleCount
        self.categoryCounts = categoryCounts
        self.smoothedFPS = smoothedFPS
        self.lastSGP4ComputeMs = lastSGP4ComputeMs
        self.voxelVRAMBytes = voxelVRAMBytes
        self.metalBufferBytes = metalBufferBytes
        self.propagatorRAMBytes = propagatorRAMBytes
        self.usedCachedOrbits = usedCachedOrbits
    }
}

/// Result returned by `AOSEarthSatManager.load(...)` so callers using `AOSConfig.AOSSGP4OrbitConfig`
/// can persist refreshed `[CelesTrakTarget]` records without introducing an `AOSUniverse -> AOSConfig` cycle.
public struct AOSEarthSatLoadResult: Sendable {
    public let bodies: [AOSBody]
    public let refreshedTargets: [CelesTrakTarget]?
    public let refreshedJulianDate: Double?

    public init(
        bodies: [AOSBody],
        refreshedTargets: [CelesTrakTarget]? = nil,
        refreshedJulianDate: Double? = nil
    ) {
        self.bodies = bodies
        self.refreshedTargets = refreshedTargets
        self.refreshedJulianDate = refreshedJulianDate
    }
}

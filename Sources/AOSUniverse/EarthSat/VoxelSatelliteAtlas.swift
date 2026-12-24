//
//  VoxelSatelliteAtlas.swift
//  AOSUniverse
//

import Foundation
import Metal
import simd

/// 14 physical aerospace surface materials encoded into `.r8Unorm` (`rawValue * 16`).
internal enum VoxelSurfaceMaterial: UInt8, CaseIterable, Sendable {
    case empty             = 0
    case pvSolarBlue       = 1  // Cobalt silicon PV wings (Hubble, GOES, Jason, OneWeb, GNSS, EOS)
    case goldFoil          = 2  // Multi-layer Kapton gold thermal blanket
    case aluminumHull      = 3  // Brushed aerospace alloy / truss / rocket tank
    case mirrorDish        = 4  // Metallic parabolic mesh dish / reflector / optical mirror
    case matteCarbon       = 5  // CFRP struts, optical cavities, interstage rings, RTGs, engine bells
    case weatheredDebris   = 6  // Scorched alloy debris fragment
    case whiteThermal      = 7  // Crisp aerospace white beta-cloth / thermal paint / white HGA dishes
    case silverMLI         = 8  // Bright silverized Teflon foil (Hubble barrel, Chandra, Starlink deck)
    case amberSolarBlanket = 9  // Warm golden-amber Kapton PV blankets (ISS 8 wings, Tiangong CSS)
    case gaAsSolarDark     = 10 // Charcoal-indigo low-albedo GaAs PV cells (Starlink v2, Kuiper, Juno, CubeSats)
    case radiatorWhite     = 11 // Cool silver-white heat-rejection radiator panels (ISS S1/P1, Parker, EO-1)
    case trueGoldMirror    = 12 // Specular beryllium-gold mirror segments (JWST primary mirror)
    case copperTrim        = 13 // Anodized bronze/copper helical L-band elements & thruster rings

    var encodedTexelByte: UInt8 { rawValue &* 16 }
}

/// Canonical `64x64x64` 3D voxel spacecraft templates (49 templates: indices `0...48`),
/// covering all 32 unique NASA `.dae`/`.scn` spacecraft from `Documents/satellites`
/// plus 17 high-precision orbital constellation, station, capsule, booster, and debris templates.
public enum AOSVoxelSpacecraftTemplate: UInt8, CaseIterable, Sendable {
    // Group A: Space Stations & Visiting Crew/Cargo Spacecraft (0..2)
    case issZarya            = 0
    case tiangongCSS         = 1
    case crewCargoCapsule    = 2

    // Group B: Space Telescopes & Astrophysics Observatories (3..8)
    case hubbleScope         = 3
    case chandraScope        = 4
    case sunshieldJWST       = 5
    case tessObserver        = 6
    case swiftObserver       = 7
    case keplerScope         = 8

    // Group C: NASA EOS, Weather & Ocean/Radar Earth Observation (9..18)
    case terraEOS            = 9
    case aquaEOS             = 10
    case auraEOS             = 11
    case goesWeather         = 12
    case spinDrumWeather     = 13
    case jasonAltimeter      = 14
    case cloudsatRadar       = 15
    case quikscatRadar       = 16
    case eo1LandObs          = 17
    case sarRadarBar         = 18

    // Group D: GEO Relays, Mega-Constellations, GNSS, CubeSats, Boosters & Debris (19..32)
    case tdrsUmbrella        = 19
    case geoCommDualDish     = 20
    case starlinkV1Fin       = 21
    case starlinkV2Wing      = 22
    case flatBroadbandLeo    = 23
    case onewebBus           = 24
    case iridiumNextWedge    = 25
    case iridiumClassicPrism = 26
    case gnssHelical         = 27
    case cubeSat1UWhip       = 28
    case cubeSat3UPeacock    = 29
    case classicPayload      = 30
    case rocketUpperStage    = 31
    case debrisFragment      = 32

    // Group E: NASA Heliophysics, Lunar & Deep-Space Probes (33..48)
    case sohoSolar           = 33
    case parkerSolarProbe    = 34
    case stereoSolar         = 35
    case lroLunar            = 36
    case voyagerProbe        = 37
    case cassiniHuygens      = 38
    case pioneerProbe        = 39
    case newHorizons         = 40
    case junoPinwheel        = 41
    case mroMars             = 42
    case mavenMars           = 43
    case europaClipper       = 44
    case dawnIon             = 45
    case rosettaComet        = 46
    case osirisRex           = 47
    case deepImpactEPOXI     = 48

    public var tumblesInOrbit: Bool {
        switch self {
        case .rocketUpperStage, .debrisFragment:
            return true
        default:
            return false
        }
    }

    public var baseModelName: String {
        switch self {
        case .issZarya:            return "ISS Truss & 8-Wing"
        case .tiangongCSS:         return "CSS Tiangong T-Core"
        case .crewCargoCapsule:    return "Crew & Cargo Capsule"
        case .hubbleScope:         return "Hubble Observatory"
        case .chandraScope:        return "Chandra X-Ray Scope"
        case .sunshieldJWST:       return "JWST Sunshield Scope"
        case .tessObserver:        return "TESS Exoplanet Scope"
        case .swiftObserver:       return "Swift Gamma-Ray Obs"
        case .keplerScope:         return "Kepler Photometer"
        case .terraEOS:            return "Terra Single-Wing EOS"
        case .aquaEOS:             return "Aqua Microwave EOS"
        case .auraEOS:             return "Aura Atmospheric EOS"
        case .goesWeather:         return "GOES Imager + Boom"
        case .spinDrumWeather:     return "Spin-Drum Radiometer"
        case .jasonAltimeter:      return "Jason Ocean Altimeter"
        case .cloudsatRadar:       return "CloudSat 94GHz Radar"
        case .quikscatRadar:       return "QuikSCAT Scatterometer"
        case .eo1LandObs:          return "EO-1 Hyperspectral"
        case .sarRadarBar:         return "SAR Phased-Array Bar"
        case .tdrsUmbrella:        return "TDRS Dual-Umbrella"
        case .geoCommDualDish:     return "GEO Dual-Dish Bus"
        case .starlinkV1Fin:       return "Starlink Shark-Fin"
        case .starlinkV2Wing:      return "Starlink V2 Twin-Wing"
        case .flatBroadbandLeo:    return "Flat-Panel Broadband"
        case .onewebBus:           return "OneWeb Twin-Array"
        case .iridiumNextWedge:    return "Iridium NEXT Wedge"
        case .iridiumClassicPrism: return "3-Panel Flare Prism"
        case .gnssHelical:         return "GNSS Helical L-Band"
        case .cubeSat1UWhip:       return "1U CubeSat + Dipoles"
        case .cubeSat3UPeacock:    return "3U Peacock Nanosat"
        case .classicPayload:      return "Twin-Wing Spacecraft"
        case .rocketUpperStage:    return "Upper Stage R/B"
        case .debrisFragment:      return "Tumbling Fragment"
        case .sohoSolar:           return "SOHO L1 Solar Obs"
        case .parkerSolarProbe:    return "Parker Solar Probe"
        case .stereoSolar:         return "STEREO Heliophysics"
        case .lroLunar:            return "LRO Lunar Orbiter"
        case .voyagerProbe:        return "Voyager Dish & RTG"
        case .cassiniHuygens:      return "Cassini-Huygens"
        case .pioneerProbe:        return "Pioneer Dish & RTGs"
        case .newHorizons:         return "New Horizons RTG"
        case .junoPinwheel:        return "Juno 3-Wing Pinwheel"
        case .mroMars:             return "Mars Recon Orbiter"
        case .mavenMars:           return "MAVEN Gull-Wing"
        case .europaClipper:       return "Europa Clipper"
        case .dawnIon:             return "Dawn Long-Wing Ion"
        case .rosettaComet:        return "Rosetta 5-Panel Wing"
        case .osirisRex:           return "OSIRIS-REx TAGSAM"
        case .deepImpactEPOXI:     return "Deep Impact / EPOXI"
        }
    }

    public var displayLabel: String {
        displayLabel(for: .defaultTier)
    }

    public func displayLabel(for tier: AOSVoxelResolutionTier) -> String {
        "\(baseModelName) (\(tier.compactLabel) Voxel)"
    }

    /// Resolves any named NASA / Horizons / CelesTrak spacecraft (including deep-space probes for `AI_Regulus`)
    /// directly to its baked `64x64x64` voxel template when a specific mission match exists.
    public static func resolveNamedMission(_ rawName: String, noradID: Int? = nil) -> AOSVoxelSpacecraftTemplate? {
        if let norad = noradID {
            switch norad {
            case 25544:               return .issZarya
            case 48274, 53239, 54216: return .tiangongCSS
            case 20580:               return .hubbleScope
            case 25867, 25989:        return .chandraScope
            case 25994:               return .terraEOS
            case 27424:               return .aquaEOS
            case 28376:               return .auraEOS
            case 41240, 33105, 46984: return .jasonAltimeter
            case 29108:               return .cloudsatRadar
            case 25789:               return .quikscatRadar
            case 26619:               return .eo1LandObs
            case 43435:               return .tessObserver
            case 28485:               return .swiftObserver
            case 23726:               return .sohoSolar
            case 35315:               return .lroLunar
            default: break
            }
        }

        let upper = rawName.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !upper.isEmpty else { return nil }

        // Guard commercial CubeSats that contain famous mission substrings ("LEMUR-2-HUBBLE", "HUBBLE 6", "KEPLER-15")
        if upper.contains("LEMUR") || upper.hasPrefix("FLOCK") || upper.contains("SUPERDOVE") || upper.hasPrefix("KEPLER-") {
            return .cubeSat3UPeacock
        }
        if upper.hasPrefix("HUBBLE ") && upper != "HUBBLE SPACE TELESCOPE" {
            return .cubeSat3UPeacock
        }

        // Stations & Crew/Cargo Capsules
        if upper == "ISS" || upper.contains("ISS (ZARYA)") { return .issZarya }
        if upper.contains("CSS (") || upper.contains("TIANHE") || upper.contains("WENTIAN") || upper.contains("MENGTIAN") || upper == "TIANGONG" {
            return .tiangongCSS
        }
        if upper.contains("CREW DRAGON") || upper.contains("DRAGON CRS") || upper.contains("PROGRESS MS") ||
            upper.contains("SOYUZ MS") || upper.contains("SHENZHOU") || upper.contains("TIANZHOU") ||
            upper.contains("CYGNUS") || upper.contains("STARLINER") || upper == "POISK" || upper.contains("ISS (NAUKA)") || upper == "NAUKA" {
            return .crewCargoCapsule
        }

        // Deep-Space & Heliophysics NASA Probes
        if upper.contains("VOYAGER") { return .voyagerProbe }
        if upper.contains("CASSINI") { return .cassiniHuygens }
        if upper.contains("PIONEER 10") || upper.contains("PIONEER 11") || upper == "PIONEER" { return .pioneerProbe }
        if upper.contains("NEW HORIZONS") || upper.contains("NEW-HORIZONS") { return .newHorizons }
        if upper == "JUNO" || upper.hasPrefix("JUNO ") { return .junoPinwheel }
        if upper.contains("PARKER SOLAR") { return .parkerSolarProbe }
        if upper == "SOHO" || upper.contains("DSCOVR") || upper == "ACE" || upper == "WIND" || upper.contains("ADITYA") {
            return .sohoSolar
        }
        if upper.contains("STEREO-A") || upper.contains("STEREO-B") || upper.hasPrefix("STEREO ") { return .stereoSolar }
        if upper == "LRO" || upper.contains("LUNAR RECON") || upper.contains("DANURI") || upper.contains("CHANDRAYAAN") {
            return .lroLunar
        }
        if upper.contains("MARS RECON") || upper == "MRO" || upper.contains("MARS ODYSSEY") || upper.contains("MARS EXPRESS") || upper.contains("EXOMARS") {
            return .mroMars
        }
        if upper == "MAVEN" || upper.hasPrefix("MAVEN ") { return .mavenMars }
        if upper.contains("EUROPA CLIPPER") || upper.contains("JUICE") { return .europaClipper }
        if upper == "DAWN" || upper == "PSYCHE" { return .dawnIon }
        if upper.contains("ROSETTA") || upper.contains("BEPICOLOMBO") { return .rosettaComet }
        if upper.contains("OSIRIS-REX") || upper.contains("OSIRIS-APEX") || upper.contains("HAYABUSA") { return .osirisRex }
        if upper.contains("DEEP IMPACT") || upper.contains("EPOXI") || upper.contains("LUCY") { return .deepImpactEPOXI }

        // Astrophysics & Space Telescopes
        if upper == "HST" || upper.contains("HUBBLE SPACE") { return .hubbleScope }
        if upper == "CXO" || upper.contains("CHANDRA") || upper.contains("XMM") { return .chandraScope }
        if upper.contains("JWST") || upper.contains("JAMES WEBB") || upper == "GAIA" || upper.contains("EUCLID") {
            return .sunshieldJWST
        }
        if upper == "TESS" || upper.contains("TESS ") || upper.contains("CHEOPS") { return .tessObserver }
        if upper.contains("SWIFT") || upper.contains("FERMI") || upper.contains("NUSTAR") || upper.contains("IXPE") || upper.contains("XRISM") || upper.contains("INTEGRAL") {
            return .swiftObserver
        }
        if upper == "KEPLER" || upper.contains("WISE") || upper.contains("SPITZER") || upper.contains("IRAS") {
            return .keplerScope
        }

        // Earth Observation, Weather & Relays
        if upper.contains("TDRS") || upper.contains("EDRS") || upper.hasPrefix("LUCH") { return .tdrsUmbrella }
        if upper.contains("METEOSAT") { return .spinDrumWeather }
        if upper.contains("GOES ") || upper.contains("GOES-") || upper.contains("EWS-G") || upper.contains("HIMAWARI") ||
            upper.contains("FY-4") || upper.contains("FENGYUN 4") || upper.contains("GEO-KOMPSAT") || upper.contains("ELEKTRO-L") {
            return .goesWeather
        }
        if upper == "AQUA" || upper.contains("SUOMI") || upper.contains("JPSS") || upper.contains("NOAA 20") ||
            upper.contains("NOAA 21") || upper.contains("NOAA-20") || upper.contains("NOAA-21") {
            return .aquaEOS
        }
        if upper == "AURA" { return .auraEOS }
        if upper.contains("SENTINEL-1") || upper.contains("ICEYE") || upper.contains("CAPELLA") ||
            upper.contains("TERRASAR") || upper.contains("TANDEM-X") || upper.contains("RADARSAT") ||
            upper.hasPrefix("RCM-") || upper.contains("COSMO-SKYMED") || upper.contains("SAOCOM") ||
            upper.contains("ALOS") || upper == "SWOT" || upper.contains("NISAR") || upper.contains("STRIX") {
            return .sarRadarBar
        }
        if upper.contains("JASON-") || upper.contains("JASON ") || upper.contains("SENTINEL-6") ||
            upper.contains("CALIPSO") || upper.contains("HY-2") || upper.contains("HAIYANG-2") || upper.contains("SARAL") {
            return .jasonAltimeter
        }
        if upper.contains("CLOUDSAT") || upper.contains("GPM") || upper.contains("EARTHCARE") {
            return .cloudsatRadar
        }
        if upper.contains("QUIKSCAT") || upper.contains("QUICKSCAT") || upper.contains("SMAP") ||
            upper.contains("ICESAT") || upper.contains("OCEANSAT") || upper.contains("CFOSAT") {
            return .quikscatRadar
        }
        if upper == "EO-1" || upper.contains("GRACE") || upper.contains("CRYOSAT") || upper.contains("PRISMA") || upper.contains("ENMAP") {
            return .eo1LandObs
        }
        if upper == "TERRA" || upper.contains("LANDSAT") || upper.contains("SENTINEL-2") || upper.contains("SENTINEL-3") ||
            upper.contains("METOP") || upper.contains("NOAA 1") || upper.contains("NOAA-1") ||
            upper.contains("FY-3") || upper.contains("FENGYUN 3") || upper.contains("WORLDVIEW") ||
            upper.contains("PLEIADES") || upper.contains("GAOFEN") || upper.contains("JILIN") {
            return .terraEOS
        }

        return nil
    }

    internal static func resolve(for sat: CompactSatRecord) -> AOSVoxelSpacecraftTemplate {
        if sat.category == .rocketBody || sat.objectType == .rocketBody {
            return .rocketUpperStage
        }
        if sat.category == .debris || sat.objectType == .debris {
            return .debrisFragment
        }

        if let named = resolveNamedMission(sat.name, noradID: sat.noradID) {
            return named
        }

        let upper = sat.name.uppercased()

        if upper.contains("STARLINK") || upper.contains("STARSHIELD") {
            // Starlink v2 Mini launches began ~Feb 2023 around NORAD 56000+; earlier launches are v1.0/v1.5 Shark-Fins
            return (sat.noradID >= 56000 || upper.contains("STARSHIELD")) ? .starlinkV2Wing : .starlinkV1Fin
        }
        if upper.contains("ONEWEB") {
            return .onewebBus
        }
        if upper.contains("KUIPER") || upper.contains("QIANFAN") || upper.contains("HULIANWANG") ||
            upper.contains("GEESAT") || upper.contains("RASSVET") || upper.contains("BLUEBIRD") ||
            upper.contains("BLUEWALKER") || upper.contains("LYNK") {
            return .flatBroadbandLeo
        }
        if upper.contains("IRIDIUM") {
            return (sat.noradID < 41900) ? .iridiumClassicPrism : .iridiumNextWedge
        }
        if upper.contains("GLOBALSTAR") || upper.contains("O3B") || upper.contains("ORBCOMM") ||
            upper.contains("SDA ") || upper.contains("PRAETORIAN") {
            return .iridiumNextWedge
        }
        if upper.contains("HAWK") || upper.contains("SPIRE") || upper.contains("BLACKSKY") || upper.contains("DOVE") {
            return .cubeSat3UPeacock
        }

        switch sat.category {
        case .station:        return .crewCargoCapsule
        case .starlink:       return (sat.noradID >= 56000) ? .starlinkV2Wing : .starlinkV1Fin
        case .oneweb:         return .onewebBus
        case .gnss:           return .gnssHelical
        case .weather:        return .terraEOS
        case .science:        return .swiftObserver
        case .amateurCubeSat: return .cubeSat1UWhip
        case .geoComm:        return .geoCommDualDish
        case .rocketBody:     return .rocketUpperStage
        case .debris:         return .debrisFragment
        case .otherPayload:   return .classicPayload
        }
    }

    /// Shared apparent visual scale used identically by GPU rendering (`EarthSatelliteRenderer`)
    /// and analytical ray-cone picking (`AOSEarthSatManager.identifyBody`).
    internal static func visualSizeScale(for sat: CompactSatRecord, template: AOSVoxelSpacecraftTemplate) -> Float {
        let baseScale: Float = {
            switch template {
            case .issZarya:                                    return 2.60
            case .tiangongCSS:                                 return 2.25
            case .hubbleScope, .chandraScope, .sunshieldJWST:  return 1.62
            case .crewCargoCapsule:                            return 1.48
            case .tdrsUmbrella, .geoCommDualDish:              return 1.42
            case .terraEOS, .aquaEOS, .auraEOS, .goesWeather:  return 1.38
            case .sarRadarBar, .jasonAltimeter, .quikscatRadar, .cloudsatRadar, .eo1LandObs:
                return 1.34
            case .rocketUpperStage:                            return 1.34
            case .gnssHelical, .spinDrumWeather:               return 1.28
            case .starlinkV1Fin:                               return 0.90
            case .starlinkV2Wing, .flatBroadbandLeo:           return 0.96
            case .cubeSat1UWhip, .cubeSat3UPeacock:            return 0.86
            case .debrisFragment:                              return 0.72
            default:                                           return 1.12
            }
        }()

        // Gentle physical radar-cross-section (RCS) modulation around template baseline when SATCAT RCS is known
        guard sat.rcs > 0.001, sat.category != .station else {
            return baseScale
        }
        let logRCS = log10(max(0.01, min(sat.rcs, 120.0))) // [-2.0 ... +2.08]
        let rcsMultiplier = max(0.88, min(1.16, 1.0 + 0.06 * logRCS))
        return baseScale * rcsMultiplier
    }
}

internal typealias VoxelSatelliteTemplate = AOSVoxelSpacecraftTemplate

internal enum VoxelSatelliteAtlas {
    static let atlasWidth: Int = AOSVoxelResolutionTier.defaultTier.atlasWidth
    static let atlasHeight: Int = AOSVoxelResolutionTier.defaultTier.atlasHeight
    static let atlasByteSize: Int = AOSVoxelResolutionTier.defaultTier.atlasByteSize

    // Thin-feature-preserving tie-breaker priority for 2x2x2 cascading MIP downsampling:
    // Solar blankets/panels, gold mirrors, dishes, copper feeds, radiators, gold foil, white/silver thermal hulls.
    private static let downsamplePriority: [Int] = [9, 1, 10, 12, 4, 13, 11, 2, 7, 8, 5, 3, 6]

    static func makeAtlasTexture(device: MTLDevice, tier: AOSVoxelResolutionTier = .defaultTier) -> MTLTexture? {
        let rawBytes = buildRawAtlasBytes(for: tier)
        let width = tier.atlasWidth
        let height = tier.atlasHeight
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = .shared

        guard let texture = device.makeTexture(descriptor: desc) else { return nil }
        rawBytes.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                texture.replace(
                    region: MTLRegionMake2D(0, 0, width, height),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: width
                )
            }
        }
        texture.label = "EarthSatelliteVoxelAtlas_\(tier.rawValue)_\(tier.dimensionsLabel)_\(tier.atlasKilobytes)KB"
        return texture
    }

    /// Downsamples an `N x N x N` volume by `2x` along each axis into `(N/2)^3` while preserving
    /// 1-voxel-thin solar arrays, trusses, and instrument booms.
    private static func downsampleVolume2x(_ src: UnsafeBufferPointer<UInt8>, srcN: Int) -> [UInt8] {
        let dstN = srcN / 2
        var dst = [UInt8](repeating: 0, count: dstN * dstN * dstN)
        let srcN2 = srcN * srcN
        let dstN2 = dstN * dstN

        for cz in 0..<dstN {
            let z0 = cz * 2
            for cy in 0..<dstN {
                let y0 = cy * 2
                for cx in 0..<dstN {
                    let x0 = cx * 2
                    var counts = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
                    withUnsafeMutableBytes(of: &counts) { rawCounts in
                        let cPtr = rawCounts.bindMemory(to: Int.self).baseAddress!
                        for dz in 0..<2 {
                            let zOff = (z0 + dz) * srcN2
                            for dy in 0..<2 {
                                let yOff = zOff + (y0 + dy) * srcN
                                let m0 = Int(src[yOff + x0])
                                let m1 = Int(src[yOff + x0 + 1])
                                if m0 > 0 && m0 < 14 { cPtr[m0] &+= 1 }
                                if m1 > 0 && m1 < 14 { cPtr[m1] &+= 1 }
                            }
                        }
                        var bestMat: UInt8 = 0
                        var bestScore = 0
                        for m in downsamplePriority {
                            let c = cPtr[m]
                            if c > bestScore {
                                bestScore = c
                                bestMat = UInt8(m)
                            }
                        }
                        dst[cz * dstN2 + cy * dstN + cx] = bestMat
                    }
                }
            }
        }
        return dst
    }

    static func buildRawAtlasBytes(for tier: AOSVoxelResolutionTier = .defaultTier) -> [UInt8] {
        let masterAll = VoxelSatelliteBlueprints.decodeAllMasterVolumes()
        let masterN = VoxelSatelliteBlueprints.masterGridSize // 64
        let masterStride = VoxelSatelliteBlueprints.cellsPerTemplate // 262,144

        let fineN = tier.fineGridSize
        let coarseN = tier.coarseGridSize
        let fineZCols = tier.fineZCols
        let coarseZCols = tier.coarseZCols
        let stripH = tier.templateStripHeight
        let fineWidth = tier.fineAtlasWidth
        let totalWidth = tier.atlasWidth

        var atlas = [UInt8](repeating: 0, count: tier.atlasByteSize)

        masterAll.withUnsafeBufferPointer { masterPtr in
            guard let baseMaster = masterPtr.baseAddress else { return }

            for template in VoxelSatelliteTemplate.allCases {
                let tIdx = Int(template.rawValue)
                let slicePtr = UnsafeBufferPointer(start: baseMaster + (tIdx * masterStride), count: masterStride)

                // 1. Cascade 64^3 -> fineN^3 via structure-preserving 2x2x2 steps
                var currentVol: [UInt8]
                var curN = masterN
                if fineN == masterN {
                    currentVol = Array(slicePtr)
                } else {
                    currentVol = downsampleVolume2x(slicePtr, srcN: curN)
                    curN /= 2
                    while curN > fineN {
                        currentVol = currentVol.withUnsafeBufferPointer { downsampleVolume2x($0, srcN: curN) }
                        curN /= 2
                    }
                }

                // 2. Cascade one more 2x2x2 step from fineN^3 -> coarseN^3 anti-shimmer MIP
                let coarseVol = currentVol.withUnsafeBufferPointer { downsampleVolume2x($0, srcN: fineN) }

                let rowBase = tIdx * stripH
                let fineN2 = fineN * fineN
                let coarseN2 = coarseN * coarseN

                // 3. Pack fineN^3 into zero-waste 2D folded Z-slices (columns 0 ..< fineWidth)
                for fz in 0..<fineN {
                    let zRow = fz / fineZCols
                    let zCol = fz - zRow * fineZCols
                    let colXBase = zCol * fineN
                    let rowYBase = rowBase + zRow * fineN
                    let volZOff = fz * fineN2
                    for fy in 0..<fineN {
                        let dstOff = (rowYBase + fy) * totalWidth + colXBase
                        let srcOff = volZOff + fy * fineN
                        for fx in 0..<fineN {
                            atlas[dstOff + fx] = currentVol[srcOff + fx] &* 16
                        }
                    }
                }

                // 4. Pack coarseN^3 into zero-waste 2D folded Z-slices (columns fineWidth ..< totalWidth)
                for cz in 0..<coarseN {
                    let czRow = cz / coarseZCols
                    let czCol = cz - czRow * coarseZCols
                    let colXBase = fineWidth + czCol * coarseN
                    let rowYBase = rowBase + czRow * coarseN
                    let volZOff = cz * coarseN2
                    for cy in 0..<coarseN {
                        let dstOff = (rowYBase + cy) * totalWidth + colXBase
                        let srcOff = volZOff + cy * coarseN
                        for cx in 0..<coarseN {
                            atlas[dstOff + cx] = coarseVol[srcOff + cx] &* 16
                        }
                    }
                }
            }
        }

        return atlas
    }

    /// Decodes the material ID (`0...13`) from a packed raw atlas byte buffer using the exact GPU shader coordinates.
    static func sampleMaterialRaw(
        from atlasBytes: [UInt8],
        tier: AOSVoxelResolutionTier,
        template: VoxelSatelliteTemplate,
        x: Int,
        y: Int,
        z: Int,
        useCoarse: Bool = false
    ) -> UInt8 {
        let fineN = tier.fineGridSize
        let coarseN = tier.coarseGridSize
        let gridN = useCoarse ? coarseN : fineN
        guard (0..<gridN).contains(x), (0..<gridN).contains(y), (0..<gridN).contains(z) else { return 0 }

        let rowBase = Int(template.rawValue) * tier.templateStripHeight
        let tx: Int
        let ty: Int
        if useCoarse {
            let czCols = tier.coarseZCols
            let czRow = z / czCols
            let czCol = z - czRow * czCols
            tx = tier.fineAtlasWidth + czCol * coarseN + x
            ty = rowBase + czRow * coarseN + y
        } else {
            let fzCols = tier.fineZCols
            let zRow = z / fzCols
            let zCol = z - zRow * fzCols
            tx = zCol * fineN + x
            ty = rowBase + zRow * fineN + y
        }

        let idx = ty * tier.atlasWidth + tx
        guard idx >= 0 && idx < atlasBytes.count else { return 0 }
        return atlasBytes[idx] / 16
    }
}

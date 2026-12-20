//
//  VoxelSatelliteAtlas.swift
//  AOSUniverse
//

import Foundation
import Metal

internal enum VoxelSurfaceMaterial: UInt8, Sendable {
    case empty           = 0
    case pvSolar         = 1
    case goldFoil        = 2
    case aluminumHull    = 3
    case mirrorDish      = 4
    case matteCarbon     = 5
    case weatheredDebris = 6

    var encodedTexelByte: UInt8 { rawValue &* 32 }
}

/// Shared 3D Minecraft-style voxel templates for all 19,000+ satellites.
/// Canonical 3D geometry is authored on an 8x8x8 structural lattice and subdivided losslessly by 1x / 2x / 4x
/// for 8x8x8 (A), 16x16x16 (B), and 32x32x32 (C) so shapes remain 100% identical at higher pixel resolutions.
internal enum VoxelSatelliteTemplate: UInt8, CaseIterable, Sendable {
    case genericStation  = 0
    case starlinkShark   = 1
    case onewebBus       = 2
    case gnssNav         = 3
    case weatherDrum     = 4
    case scienceScope    = 5
    case cubeSat3U       = 6
    case geoCommDish     = 7
    case rocketBooster   = 8
    case debrisShard     = 9
    case classicPayload  = 10
    case issZarya        = 11
    case tiangongCSS     = 12
    case hubbleScope     = 13
    case sunshieldObs    = 14
    case iridiumPrism    = 15

    var tumblesInOrbit: Bool {
        switch self {
        case .rocketBooster, .debrisShard:
            return true
        default:
            return false
        }
    }

    var baseModelName: String {
        switch self {
        case .genericStation: return "Modular Station"
        case .starlinkShark:  return "Starlink Shark-Fin"
        case .onewebBus:      return "OneWeb Twin-Array"
        case .gnssNav:        return "GNSS L-Band Array"
        case .weatherDrum:    return "Weather Radiometer"
        case .scienceScope:   return "Space Telescope"
        case .cubeSat3U:      return "3U CubeSat + Whip"
        case .geoCommDish:    return "GEO Dual-Dish Bus"
        case .rocketBooster:  return "Upper Stage R/B"
        case .debrisShard:    return "Tumbling Fragment"
        case .classicPayload: return "Twin-Wing Spacecraft"
        case .issZarya:       return "ISS Truss & 8-Wing"
        case .tiangongCSS:    return "CSS Tiangong T-Core"
        case .hubbleScope:    return "Hubble Observatory"
        case .sunshieldObs:   return "Sunshield Observatory"
        case .iridiumPrism:   return "3-Panel Flare Prism"
        }
    }

    var displayLabel: String {
        displayLabel(for: .defaultTier)
    }

    func displayLabel(for tier: AOSVoxelResolutionTier) -> String {
        "\(baseModelName) (\(tier.compactLabel) Voxel)"
    }

    static func resolve(for sat: CompactSatRecord) -> VoxelSatelliteTemplate {
        let norad = sat.noradID
        if norad == 25544 { return .issZarya }
        if norad == 48274 { return .tiangongCSS }
        if norad == 20580 { return .hubbleScope }

        let upper = sat.name.uppercased()
        if upper.contains("JWST") || upper.contains("GAIA") || upper.contains("EUCLID") {
            return .sunshieldObs
        }
        if upper.contains("IRIDIUM") || upper.contains("GLOBALSTAR") {
            return .iridiumPrism
        }
        if upper.contains("CSS (") || upper.contains("TIANHE") || upper.contains("WENTIAN") || upper.contains("MENGTIAN") {
            return .tiangongCSS
        }

        switch sat.category {
        case .station:        return .genericStation
        case .starlink:       return .starlinkShark
        case .oneweb:         return .onewebBus
        case .gnss:           return .gnssNav
        case .weather:        return .weatherDrum
        case .science:        return .scienceScope
        case .amateurCubeSat: return .cubeSat3U
        case .geoComm:        return .geoCommDish
        case .rocketBody:     return .rocketBooster
        case .debris:         return .debrisShard
        case .otherPayload:   return .classicPayload
        }
    }
}

internal enum VoxelSatelliteAtlas {
    static let atlasWidth: Int = AOSVoxelResolutionTier.defaultTier.atlasWidth
    static let atlasHeight: Int = AOSVoxelResolutionTier.defaultTier.atlasHeight
    static let atlasByteSize: Int = AOSVoxelResolutionTier.defaultTier.atlasByteSize

    private struct Grid8 {
        var cells = [UInt8](repeating: 0, count: 512)

        mutating func set(_ x: Int, _ y: Int, _ z: Int, _ mat: VoxelSurfaceMaterial) {
            guard (0..<8).contains(x), (0..<8).contains(y), (0..<8).contains(z) else { return }
            cells[(z * 64) + (y * 8) + x] = mat.rawValue
        }

        func get(_ x: Int, _ y: Int, _ z: Int) -> UInt8 {
            guard (0..<8).contains(x), (0..<8).contains(y), (0..<8).contains(z) else { return 0 }
            return cells[(z * 64) + (y * 8) + x]
        }

        mutating func fillBox(
            x xr: ClosedRange<Int>,
            y yr: ClosedRange<Int>,
            z zr: ClosedRange<Int>,
            _ mat: VoxelSurfaceMaterial
        ) {
            for z in zr {
                for y in yr {
                    for x in xr {
                        set(x, y, z, mat)
                    }
                }
            }
        }
    }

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

    static func buildRawAtlasBytes(for tier: AOSVoxelResolutionTier = .defaultTier) -> [UInt8] {
        let fineN = tier.fineGridSize
        let coarseN = tier.coarseGridSize
        let scale = tier.subdivisionScaleFrom8
        let fineWidth = tier.fineAtlasWidth
        let totalWidth = tier.atlasWidth
        var atlas = [UInt8](repeating: 0, count: tier.atlasByteSize)

        // Priority order for 2x2x2 MIP downsampling ties: preserve structural base-body hull/foil/debris
        // at core cells and PV solar wings on outer cells.
        let priorityOrder: [Int] = [3, 2, 6, 1, 4, 5]

        for template in VoxelSatelliteTemplate.allCases {
            let baseGrid = buildTemplateGrid(template)
            let rowBase = Int(template.rawValue) * fineN

            // 1. Write fineN x fineN x fineN volume into columns 0 ..< fineWidth
            //    by exact integer subdivision (scale = 1, 2, or 4) of the canonical 8x8x8 shape.
            for fz in 0..<fineN {
                let bz = fz / scale
                let colZBase = fz * fineN
                for fy in 0..<fineN {
                    let by = fy / scale
                    let rowOffset = (rowBase + fy) * totalWidth
                    for fx in 0..<fineN {
                        let bx = fx / scale
                        let matRaw = baseGrid.get(bx, by, bz)
                        atlas[rowOffset + colZBase + fx] = matRaw &* 32
                    }
                }
            }

            // 2. Downsample 2x2x2 fine blocks into coarseN x coarseN x coarseN anti-shimmer MIP
            //    in columns fineWidth ..< totalWidth.
            for cz in 0..<coarseN {
                let colZBase = fineWidth + cz * coarseN
                for cy in 0..<coarseN {
                    let rowOffset = (rowBase + cy) * totalWidth
                    for cx in 0..<coarseN {
                        var counts = [Int](repeating: 0, count: 7)
                        for dz in 0..<2 {
                            let bz = (cz * 2 + dz) / scale
                            for dy in 0..<2 {
                                let by = (cy * 2 + dy) / scale
                                for dx in 0..<2 {
                                    let bx = (cx * 2 + dx) / scale
                                    let m = Int(baseGrid.get(bx, by, bz))
                                    if m > 0 && m < 7 {
                                        counts[m] += 1
                                    }
                                }
                            }
                        }
                        var bestMat: UInt8 = 0
                        var bestScore = 0
                        for m in priorityOrder where counts[m] > bestScore {
                            bestScore = counts[m]
                            bestMat = UInt8(m)
                        }
                        atlas[rowOffset + colZBase + cx] = bestMat &* 32
                    }
                }
            }
        }

        return atlas
    }

    /// Decodes the material ID (`0...6`) from a packed raw atlas byte buffer using the exact GPU shader coordinates.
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
        let tx = useCoarse ? (tier.fineAtlasWidth + z * coarseN + x) : (z * fineN + x)
        let ty = Int(template.rawValue) * fineN + y
        let idx = ty * tier.atlasWidth + tx
        guard idx >= 0 && idx < atlasBytes.count else { return 0 }
        return atlasBytes[idx] / 32
    }

    // MARK: - 16 Procedural Canonical 8x8x8 Spacecraft Blueprints
    // Axes: X = Cross-track (Wings), Y = Radial (0=Nadir/Earth, 7=Zenith/Space), Z = Velocity (7=Forward, 0=Aft)

    private static func buildTemplateGrid(_ template: VoxelSatelliteTemplate) -> Grid8 {
        var g = Grid8()

        switch template {
        case .genericStation:
            g.fillBox(x: 3...4, y: 3...4, z: 1...6, .aluminumHull)
            g.fillBox(x: 2...5, y: 3...4, z: 3...4, .goldFoil)
            g.fillBox(x: 0...1, y: 2...5, z: 1...2, .pvSolar)
            g.fillBox(x: 6...7, y: 2...5, z: 1...2, .pvSolar)
            g.fillBox(x: 0...1, y: 2...5, z: 5...6, .pvSolar)
            g.fillBox(x: 6...7, y: 2...5, z: 5...6, .pvSolar)
            g.fillBox(x: 3...4, y: 2...2, z: 3...4, .mirrorDish)

        case .starlinkShark:
            g.fillBox(x: 2...5, y: 1...1, z: 2...5, .mirrorDish)
            g.fillBox(x: 2...5, y: 2...3, z: 2...5, .aluminumHull)
            g.fillBox(x: 3...4, y: 2...2, z: 1...1, .goldFoil)
            g.fillBox(x: 1...6, y: 4...7, z: 3...4, .pvSolar)

        case .onewebBus:
            g.fillBox(x: 3...4, y: 3...4, z: 2...5, .goldFoil)
            g.fillBox(x: 3...4, y: 2...2, z: 3...4, .mirrorDish)
            g.fillBox(x: 0...2, y: 3...4, z: 3...4, .pvSolar)
            g.fillBox(x: 5...7, y: 3...4, z: 3...4, .pvSolar)
            g.fillBox(x: 3...4, y: 3...4, z: 1...1, .matteCarbon)

        case .gnssNav:
            g.fillBox(x: 2...5, y: 3...5, z: 3...4, .goldFoil)
            g.fillBox(x: 3...4, y: 3...5, z: 2...5, .goldFoil)
            g.fillBox(x: 2...5, y: 1...2, z: 3...4, .mirrorDish)
            g.fillBox(x: 0...1, y: 4...4, z: 2...5, .pvSolar)
            g.fillBox(x: 6...7, y: 4...4, z: 2...5, .pvSolar)

        case .weatherDrum:
            g.fillBox(x: 3...5, y: 3...5, z: 2...5, .goldFoil)
            g.fillBox(x: 3...4, y: 1...2, z: 3...4, .mirrorDish)
            g.set(4, 0, 4, .matteCarbon)
            g.fillBox(x: 0...2, y: 3...5, z: 3...4, .pvSolar)
            g.fillBox(x: 6...7, y: 4...4, z: 4...4, .aluminumHull)
            g.set(7, 5, 4, .mirrorDish)

        case .scienceScope:
            g.fillBox(x: 3...4, y: 3...4, z: 1...2, .goldFoil)
            g.fillBox(x: 2...5, y: 2...5, z: 1...2, .goldFoil)
            g.fillBox(x: 3...4, y: 3...4, z: 3...6, .aluminumHull)
            g.fillBox(x: 3...4, y: 3...4, z: 6...6, .matteCarbon)
            g.fillBox(x: 3...4, y: 5...6, z: 6...7, .mirrorDish)
            g.fillBox(x: 0...2, y: 3...4, z: 3...4, .pvSolar)
            g.fillBox(x: 5...7, y: 3...4, z: 3...4, .pvSolar)

        case .cubeSat3U:
            g.fillBox(x: 3...4, y: 3...4, z: 2...5, .aluminumHull)
            g.fillBox(x: 3...4, y: 3...4, z: 2...2, .goldFoil)
            g.fillBox(x: 2...2, y: 3...4, z: 3...4, .pvSolar)
            g.fillBox(x: 5...5, y: 3...4, z: 3...4, .pvSolar)
            g.set(2, 5, 5, .mirrorDish)
            g.set(1, 6, 6, .mirrorDish)
            g.set(5, 5, 5, .mirrorDish)
            g.set(6, 6, 6, .mirrorDish)

        case .geoCommDish:
            g.fillBox(x: 3...4, y: 2...5, z: 2...5, .goldFoil)
            g.fillBox(x: 1...2, y: 1...2, z: 3...4, .mirrorDish)
            g.fillBox(x: 5...6, y: 1...2, z: 3...4, .mirrorDish)
            g.fillBox(x: 0...2, y: 4...5, z: 3...4, .pvSolar)
            g.fillBox(x: 5...7, y: 4...5, z: 3...4, .pvSolar)
            g.fillBox(x: 3...4, y: 3...4, z: 1...1, .matteCarbon)

        case .rocketBooster:
            for z in 2...6 {
                let ringMat: VoxelSurfaceMaterial = (z == 5) ? .matteCarbon : .aluminumHull
                for y in 2...5 {
                    for x in 2...5 {
                        let isCorner = (x == 2 || x == 5) && (y == 2 || y == 5)
                        if !isCorner {
                            g.set(x, y, z, ringMat)
                        }
                    }
                }
            }
            g.fillBox(x: 3...4, y: 3...4, z: 7...7, .goldFoil)
            g.fillBox(x: 3...4, y: 3...4, z: 1...1, .matteCarbon)
            g.set(2, 3, 0, .matteCarbon); g.set(5, 4, 0, .matteCarbon)
            g.set(3, 2, 0, .matteCarbon); g.set(4, 5, 0, .matteCarbon)
            g.fillBox(x: 3...4, y: 3...4, z: 0...0, .matteCarbon)

        case .debrisShard:
            g.fillBox(x: 3...4, y: 3...4, z: 3...4, .weatheredDebris)
            g.set(2, 4, 3, .weatheredDebris)
            g.set(5, 3, 4, .weatheredDebris)
            g.set(4, 5, 2, .matteCarbon)
            g.set(3, 2, 5, .aluminumHull)

        case .classicPayload:
            g.fillBox(x: 3...4, y: 3...4, z: 3...4, .goldFoil)
            g.fillBox(x: 3...4, y: 2...2, z: 3...4, .mirrorDish)
            g.fillBox(x: 0...2, y: 3...4, z: 3...4, .pvSolar)
            g.fillBox(x: 5...7, y: 3...4, z: 3...4, .pvSolar)

        case .issZarya:
            g.fillBox(x: 0...7, y: 4...4, z: 3...4, .aluminumHull)
            g.fillBox(x: 3...4, y: 3...3, z: 1...6, .aluminumHull)
            g.fillBox(x: 3...4, y: 2...3, z: 3...4, .goldFoil)
            for zRange in [0...2, 5...7] {
                g.fillBox(x: 0...1, y: 3...5, z: zRange, .pvSolar)
                g.fillBox(x: 6...7, y: 3...5, z: zRange, .pvSolar)
            }
            g.fillBox(x: 2...2, y: 5...6, z: 3...4, .aluminumHull)
            g.fillBox(x: 5...5, y: 5...6, z: 3...4, .aluminumHull)

        case .tiangongCSS:
            g.fillBox(x: 3...4, y: 3...4, z: 1...6, .aluminumHull)
            g.fillBox(x: 1...6, y: 3...4, z: 4...5, .aluminumHull)
            g.fillBox(x: 3...4, y: 3...4, z: 4...5, .goldFoil)
            g.fillBox(x: 0...0, y: 2...5, z: 1...6, .pvSolar)
            g.fillBox(x: 7...7, y: 2...5, z: 1...6, .pvSolar)

        case .hubbleScope:
            g.fillBox(x: 2...5, y: 2...5, z: 1...2, .goldFoil)
            g.fillBox(x: 3...4, y: 3...4, z: 3...6, .aluminumHull)
            g.fillBox(x: 3...4, y: 5...6, z: 7...7, .mirrorDish)
            g.fillBox(x: 3...4, y: 3...4, z: 6...6, .matteCarbon)
            g.fillBox(x: 0...2, y: 3...4, z: 3...4, .pvSolar)
            g.fillBox(x: 5...7, y: 3...4, z: 3...4, .pvSolar)

        case .sunshieldObs:
            g.fillBox(x: 1...6, y: 1...1, z: 1...6, .aluminumHull)
            g.fillBox(x: 2...5, y: 2...2, z: 2...5, .goldFoil)
            g.fillBox(x: 3...4, y: 3...5, z: 3...3, .goldFoil)
            g.fillBox(x: 2...5, y: 4...5, z: 3...3, .mirrorDish)
            g.fillBox(x: 3...4, y: 4...4, z: 5...6, .matteCarbon)

        case .iridiumPrism:
            g.fillBox(x: 3...4, y: 2...5, z: 2...5, .goldFoil)
            g.fillBox(x: 2...2, y: 2...4, z: 3...4, .mirrorDish)
            g.fillBox(x: 5...5, y: 2...4, z: 3...4, .mirrorDish)
            g.fillBox(x: 3...4, y: 2...4, z: 6...6, .mirrorDish)
            g.fillBox(x: 0...2, y: 5...5, z: 3...4, .pvSolar)
            g.fillBox(x: 5...7, y: 5...5, z: 3...4, .pvSolar)
        }

        return g
    }
}

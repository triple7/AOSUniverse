//
//  SatelliteClassifier.swift
//  AOSUniverse
//

import Foundation
import SceneKit
@preconcurrency import SwiftCelesTrak

extension AOSEarthSatBandMask {
    internal static func from(hz: Int64) -> AOSEarthSatBandMask {
        fromFrequencyHz(Double(hz))
    }
}

internal enum SatCatObjectType: String, Codable, Sendable, CaseIterable {
    case payload    = "PAY"
    case rocketBody = "R/B"
    case debris     = "DEB"
    case unknown    = "UNK"

    init(rawCode: String) {
        let trimmed = rawCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        switch trimmed {
        case "PAY", "P", "PAYLOAD":
            self = .payload
        case "R/B", "RB", "ROCKET BODY":
            self = .rocketBody
        case "DEB", "D", "DEBRIS":
            self = .debris
        default:
            self = .unknown
        }
    }

    var displayName: String {
        switch self {
        case .payload:    return "Operational / Payload"
        case .rocketBody: return "Rocket Body (Upper Stage)"
        case .debris:     return "Orbital Debris / Fragment"
        case .unknown:    return "Unclassified Object"
        }
    }
}

internal enum FrequencySource: UInt8, Codable, Sendable {
    case none             = 0
    case inferredCategory = 1
    case verifiedSQLite   = 2

    var badgeText: String {
        switch self {
        case .verifiedSQLite:   return "Verified (SatNOGS DB)"
        case .inferredCategory: return "Mission-Standard Allocation"
        case .none:             return "Passive / Non-Emitting"
        }
    }
}

internal struct SatCatMetadata: Sendable, Equatable {
    let noradID: Int
    let objectType: SatCatObjectType
    let opsStatus: String
    let owner: String
    let rcs: Float
    let apogeeKm: Float
    let perigeeKm: Float
    let launchDate: String
}

internal struct SatelliteTransmitter: Sendable, Identifiable, Equatable {
    let uuid: String
    let noradID: Int
    let description: String
    let downlinkLowHz: Int64?
    let downlinkHighHz: Int64?
    let uplinkLowHz: Int64?
    let uplinkHighHz: Int64?
    let mode: String
    let baud: Double?
    let service: String
    let bandMask: AOSEarthSatBandMask
    let alive: Bool

    var id: String { uuid }

    var formattedDownlink: String? {
        guard let low = downlinkLowHz, low > 0 else { return nil }
        if let high = downlinkHighHz, high > low {
            return String(format: "%.3f - %.3f MHz", Double(low) / 1e6, Double(high) / 1e6)
        }
        return String(format: "%.3f MHz", Double(low) / 1e6)
    }

    var formattedUplink: String? {
        guard let low = uplinkLowHz, low > 0 else { return nil }
        if let high = uplinkHighHz, high > low {
            return String(format: "%.3f - %.3f MHz", Double(low) / 1e6, Double(high) / 1e6)
        }
        return String(format: "%.3f MHz", Double(low) / 1e6)
    }
}

extension AOSEarthSatOrbitalRegime {
    internal static func classify(meanMotion: Double, eccentricity: Double) -> (regime: AOSEarthSatOrbitalRegime, approxAltKm: Float) {
        guard meanMotion > 0.05 else { return (.heo, 35_786) }
        let mu = 398_600.4418
        let nRadSec = meanMotion * (2.0 * .pi / 86_400.0)
        let semiMajorKm = pow(mu / (nRadSec * nRadSec), 1.0 / 3.0)
        let meanAltKm = Float(max(0.0, semiMajorKm - 6_378.137))

        if eccentricity >= 0.25 {
            return (.heo, meanAltKm)
        }
        if meanMotion >= 11.25 || meanAltKm < 2_000.0 {
            return (.leo, meanAltKm)
        }
        if abs(meanMotion - 1.0027) <= 0.12 || (meanAltKm >= 34_500.0 && meanAltKm <= 37_200.0) {
            return (.geo, meanAltKm)
        }
        if meanAltKm > 37_200.0 {
            return (.heo, meanAltKm)
        }
        return (.meo, meanAltKm)
    }
}

extension AOSEarthSatCategory {
    internal var inferredFrequencyBands: AOSEarthSatBandMask {
        switch self {
        case .station:        return [.vhf, .uhf, .sBand, .kuBand]
        case .starlink:       return [.kuBand, .kaBand]
        case .oneweb:         return [.kuBand, .kaBand]
        case .gnss:           return [.lBand]
        case .weather:        return [.vhf, .lBand, .sBand, .xBand]
        case .science:        return [.sBand, .xBand, .kaBand]
        case .amateurCubeSat: return [.vhf, .uhf, .sBand]
        case .geoComm:        return [.cBand, .kuBand, .kaBand]
        case .rocketBody:     return []
        case .debris:         return []
        case .otherPayload:   return [.sBand, .xBand, .kuBand]
        }
    }
}

internal struct EnrichedSatellite: Sendable {
    let target: CelesTrakTarget
    let category: AOSEarthSatCategory
    let regime: AOSEarthSatOrbitalRegime
    let objectType: SatCatObjectType
    let frequencyBands: AOSEarthSatBandMask
    let frequencySource: FrequencySource
    let rcs: Float
    let owner: String
    let launchDate: String
    let apogeeKm: Float
    let perigeeKm: Float
    let approximateAltitudeKm: Float
}

/// Compact runtime record retained alongside `EarthSatelliteBatchPropagator` (~64 B/sat, zero raw OMM strings).
internal struct CompactSatRecord: Sendable, Identifiable, Hashable {
    let noradID: Int
    let name: String
    let objectID: String
    let owner: String
    let launchDate: String
    let inclinationDeg: Float
    let eccentricity: Float
    let raanDeg: Float
    let argPericenterDeg: Float
    let periodMinutes: Float
    let apogeeKm: Float
    let perigeeKm: Float
    let rcs: Float
    let category: AOSEarthSatCategory
    let regime: AOSEarthSatOrbitalRegime
    let objectType: SatCatObjectType
    let frequencyBands: AOSEarthSatBandMask
    let frequencySource: FrequencySource

    var id: Int { noradID }

    /// Canonical `Regulus` body name (`"<OBJECT_NAME>-<NORAD_CAT_ID>"`).
    var regulusBodyName: String {
        "\(name)-\(noradID)"
    }

    init(from enriched: EnrichedSatellite) {
        let t = enriched.target
        self.noradID = t.NORAD_CAT_ID
        self.name = t.OBJECT_NAME
        self.objectID = t.OBJECT_ID
        self.owner = enriched.owner
        self.launchDate = enriched.launchDate
        self.inclinationDeg = Float(t.INCLINATION)
        self.eccentricity = Float(t.ECCENTRICITY)
        self.raanDeg = Float(t.RA_OF_ASC_NODE)
        self.argPericenterDeg = Float(t.ARG_OF_PERICENTER)
        self.periodMinutes = t.MEAN_MOTION > 0.01 ? Float(1_440.0 / t.MEAN_MOTION) : 0
        self.apogeeKm = enriched.apogeeKm
        self.perigeeKm = enriched.perigeeKm
        self.rcs = enriched.rcs
        self.category = enriched.category
        self.regime = enriched.regime
        self.objectType = enriched.objectType
        self.frequencyBands = enriched.frequencyBands
        self.frequencySource = enriched.frequencySource
    }
}

internal enum SatelliteClassifier {

    static func classify(
        target: CelesTrakTarget,
        satcat: SatCatMetadata?,
        verifiedBands: AOSEarthSatBandMask?
    ) -> EnrichedSatellite {
        let upperName = target.OBJECT_NAME.uppercased()
        let (regime, approxAltKm) = AOSEarthSatOrbitalRegime.classify(
            meanMotion: target.MEAN_MOTION,
            eccentricity: target.ECCENTRICITY
        )

        let objectType: SatCatObjectType
        if let satcat, satcat.objectType != .unknown {
            objectType = satcat.objectType
        } else if upperName.contains("R/B") || upperName.contains("ROCKET") || upperName.contains("KICK STAGE") {
            objectType = .rocketBody
        } else if upperName.contains(" DEB") || upperName.hasSuffix("DEB") || upperName.contains("DEBRIS") {
            objectType = .debris
        } else {
            objectType = .payload
        }

        let category: AOSEarthSatCategory
        switch objectType {
        case .rocketBody:
            category = .rocketBody
        case .debris:
            category = .debris
        case .payload, .unknown:
            let isCommercialCubeSat = upperName.contains("CUBESAT") || upperName.contains("LEMUR") ||
                upperName.hasPrefix("FLOCK") || upperName.contains("SUPERDOVE") ||
                upperName.hasPrefix("KEPLER-") || (upperName.hasPrefix("HUBBLE ") && upperName != "HUBBLE SPACE TELESCOPE")

            if upperName.contains("ISS (ZARYA)") || upperName == "ISS" ||
                upperName.contains("CSS (TIANHE)") || upperName.contains("WENTIAN") ||
                upperName.contains("MENGTIAN") || upperName.contains("PROGRESS MS") ||
                upperName.contains("SOYUZ MS") || upperName.contains("CREW DRAGON") ||
                upperName.contains("DRAGON CRS") || upperName.contains("SHENZHOU") ||
                upperName.contains("TIANZHOU") || upperName.contains("CYGNUS") ||
                upperName.contains("POISK") || upperName.contains("NAUKA") {
                category = .station
            } else if upperName.contains("STARLINK") || upperName.contains("STARSHIELD") {
                category = .starlink
            } else if upperName.contains("ONEWEB") {
                category = .oneweb
            } else if upperName.contains("GPS BI") || upperName.contains("NAVSTAR") ||
                        upperName.contains("GSAT0") || upperName.contains("GALILEO") ||
                        upperName.contains("BEIDOU") || upperName.contains("GLONASS") ||
                        (regime == .meo && upperName.contains("COSMOS 2")) {
                category = .gnss
            } else if isCommercialCubeSat {
                category = .amateurCubeSat
            } else if upperName.contains("NOAA") || upperName.contains("GOES ") || upperName.contains("GOES-") ||
                        upperName.contains("EWS-G") || upperName.contains("METEOSAT") || upperName.contains("METOP") ||
                        upperName.contains("HIMAWARI") || upperName.contains("FENGYUN") ||
                        upperName.contains("FY-") || upperName.contains("SUOMI") ||
                        upperName.contains("JPSS") || upperName.contains("SENTINEL-") ||
                        upperName.contains("LANDSAT") || upperName.contains("JASON-") || upperName.contains("JASON ") ||
                        upperName.contains("CLOUDSAT") || upperName.contains("QUIKSCAT") || upperName.contains("QUICKSCAT") ||
                        upperName.contains("CALIPSO") || upperName.contains("SMAP") || upperName.contains("GPM") ||
                        upperName.contains("ICEYE") || upperName.contains("CAPELLA") || upperName.contains("RADARSAT") ||
                        upperName.contains("TERRASAR") || upperName.contains("TANDEM-X") ||
                        upperName.contains("COSMO-SKYMED") || upperName.contains("SAOCOM") ||
                        upperName.contains("EO-1") {
                category = .weather
            } else if upperName == "HST" || upperName.contains("HUBBLE SPACE") ||
                        upperName == "CXO" || upperName.contains("CHANDRA") ||
                        upperName.contains("JWST") || upperName.contains("JAMES WEBB") ||
                        upperName == "GAIA" || upperName.contains("EUCLID") ||
                        upperName == "TERRA" || upperName == "AQUA" || upperName == "AURA" ||
                        upperName.contains("XMM") || upperName.contains("FERMI") ||
                        upperName.contains("SWIFT") || upperName.contains("NUSTAR") ||
                        upperName.contains("IXPE") || upperName.contains("XRISM") ||
                        upperName == "SWOT" || upperName.contains("ICESAT") ||
                        upperName.contains("GRACE") || upperName.contains("CRYOSAT") ||
                        upperName == "TESS" || upperName.contains("CHEOPS") ||
                        upperName == "SOHO" || upperName.contains("DSCOVR") ||
                        upperName == "ACE" || upperName == "WIND" ||
                        upperName == "LRO" || upperName.contains("LUNAR RECON") {
                category = .science
            } else if regime == .geo {
                category = .geoComm
            } else if upperName.contains("AO-") || upperName.contains("SO-50") ||
                        upperName.contains("FO-") || upperName.contains("IO-") ||
                        upperName.contains("FUNCUBE") || upperName.contains("FOX-") ||
                        (verifiedBands != nil && !(verifiedBands?.isEmpty ?? true) &&
                         ((verifiedBands?.contains(.vhf) ?? false) || (verifiedBands?.contains(.uhf) ?? false))) {
                category = .amateurCubeSat
            } else {
                category = .otherPayload
            }
        }

        let bands: AOSEarthSatBandMask
        let freqSource: FrequencySource
        if let verifiedBands, !verifiedBands.isEmpty {
            bands = verifiedBands
            freqSource = .verifiedSQLite
        } else {
            let inferred = category.inferredFrequencyBands
            bands = inferred
            freqSource = inferred.isEmpty ? .none : .inferredCategory
        }

        let mu = 398_600.4418
        let nRadSec = max(0.05, target.MEAN_MOTION) * (2.0 * .pi / 86_400.0)
        let semiMajorKm = Float(pow(mu / (nRadSec * nRadSec), 1.0 / 3.0))
        let ecc = Float(max(0.0, min(target.ECCENTRICITY, 0.98)))
        let computedApogee = max(0, semiMajorKm * (1.0 + ecc) - 6_378.137)
        let computedPerigee = max(0, semiMajorKm * (1.0 - ecc) - 6_378.137)

        let apogee = (satcat?.apogeeKm ?? 0) > 0 ? satcat!.apogeeKm : computedApogee
        let perigee = (satcat?.perigeeKm ?? 0) > 0 ? satcat!.perigeeKm : computedPerigee
        let rcs = (satcat?.rcs ?? 0) > 0 ? satcat!.rcs : (category == .station ? 150.0 : (category == .rocketBody ? 8.0 : 1.0))
        let owner = satcat?.owner ?? ""
        let launchDate = satcat?.launchDate ?? ""

        return EnrichedSatellite(
            target: target,
            category: category,
            regime: regime,
            objectType: objectType,
            frequencyBands: bands,
            frequencySource: freqSource,
            rcs: rcs,
            owner: owner,
            launchDate: launchDate,
            apogeeKm: apogee,
            perigeeKm: perigee,
            approximateAltitudeKm: approxAltKm
        )
    }

    static func makeAOSBody(from record: CompactSatRecord, earthSceneRadius: Float) -> AOSBody {
        var body = AOSBody(
            name: record.regulusBodyName,
            id: record.noradID,
            type: .EarthSat
        )
        body.designation = record.objectID
        body.aliases = record.name
        // Effective close-up framing radius scaled proportionally to Earth radius (e.g. ~0.025 in Regulus, ~0.008 in PlanetViewer)
        let sizeScale: Float = (record.category == .station) ? 2.2 : 1.0
        body.setRadiusOfGeometry(radiusGeometry: max(0.006, earthSceneRadius * 0.0038 * sizeScale))

        let semiMajorKm = 6_378.137 + 0.5 * (record.apogeeKm + record.perigeeKm)
        body.setOrbitParameters(
            SemiMajorAxis: semiMajorKm,
            Eccentricity: record.eccentricity,
            Inclination: record.inclinationDeg,
            ArgPericenter: record.argPericenterDeg,
            RightAscension: record.raanDeg
        )
        return body
    }
}

// MARK: - CelesTrak CSV Fetch & Disk Cache Helper (Zero Changes to SwiftCelesTrak)

internal enum CelesTrakFetchHelper {

    static func defaultCacheDirectory() -> URL {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        let dir = appSupport
            .appendingPathComponent("AOSUniverse", isDirectory: true)
            .appendingPathComponent("CelesTrakCache", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    /// Quote-aware CSV row splitter handling commas inside quoted fields.
    static func splitCSVRow(_ line: Substring) -> [String] {
        var cols: [String] = []
        cols.reserveCapacity(18)
        var current = ""
        var inQuotes = false
        for ch in line {
            if ch == "\"" {
                inQuotes.toggle()
            } else if ch == "," && !inQuotes {
                cols.append(current)
                current.removeAll(keepingCapacity: true)
            } else if ch != "\r" {
                current.append(ch)
            }
        }
        cols.append(current)
        return cols
    }

    static func parseGPCsv(_ text: String) -> [CelesTrakTarget] {
        let lines = text.split(whereSeparator: \.isNewline)
        guard lines.count > 1 else { return [] }
        var output: [CelesTrakTarget] = []
        output.reserveCapacity(lines.count - 1)

        for (index, rawLine) in lines.enumerated() {
            if index == 0 && rawLine.hasPrefix("OBJECT_NAME") { continue }
            let cols = splitCSVRow(rawLine)
            guard cols.count >= 17 else { continue }
            let target = CelesTrakTarget(data: cols)
            if target.NORAD_CAT_ID > 0 && target.MEAN_MOTION > 0 {
                output.append(target)
            }
        }
        return output
    }

    static func fetchCatalogTargets(
        includeRecentLaunches: Bool,
        includeRocketBoosters: Bool,
        orbitTTLSeconds: TimeInterval,
        forceRefresh: Bool,
        session: URLSession = .shared
    ) async throws -> (targets: [CelesTrakTarget], usedDiskCache: Bool) {
        let cacheDir = defaultCacheDirectory()
        var mergedByNorad: [Int: CelesTrakTarget] = [:]
        mergedByNorad.reserveCapacity(20_000)
        var allUsedCache = true

        // 1. Active payloads (~11,500+ satellites including Starlink, OneWeb, GNSS, stations, science, CubeSats)
        let activeRes = try await fetchOrReadCachedCSV(
            urlString: "https://celestrak.org/NORAD/elements/gp.php?GROUP=active&FORMAT=csv",
            cacheURL: cacheDir.appendingPathComponent("gp_group_active.csv"),
            ttl: orbitTTLSeconds,
            forceRefresh: forceRefresh,
            session: session
        )
        allUsedCache = allUsedCache && activeRes.usedCache
        for t in activeRes.targets {
            mergedByNorad[t.NORAD_CAT_ID] = t
        }

        // 2. Last 30 days launches
        if includeRecentLaunches {
            if let recentRes = try? await fetchOrReadCachedCSV(
                urlString: "https://celestrak.org/NORAD/elements/gp.php?GROUP=last-30-days&FORMAT=csv",
                cacheURL: cacheDir.appendingPathComponent("gp_group_last30days.csv"),
                ttl: orbitTTLSeconds,
                forceRefresh: forceRefresh,
                session: session
            ) {
                allUsedCache = allUsedCache && recentRes.usedCache
                for t in recentRes.targets where mergedByNorad[t.NORAD_CAT_ID] == nil {
                    mergedByNorad[t.NORAD_CAT_ID] = t
                }
            }
        }

        // 3. On-orbit rocket bodies (R/B) & upper stages
        if includeRocketBoosters {
            if let rbRes = try? await fetchOrReadCachedCSV(
                urlString: "https://celestrak.org/NORAD/elements/gp.php?NAME=R/B&FORMAT=csv",
                cacheURL: cacheDir.appendingPathComponent("gp_name_rocket_bodies.csv"),
                ttl: orbitTTLSeconds,
                forceRefresh: forceRefresh,
                session: session
            ) {
                allUsedCache = allUsedCache && rbRes.usedCache
                for t in rbRes.targets where mergedByNorad[t.NORAD_CAT_ID] == nil {
                    mergedByNorad[t.NORAD_CAT_ID] = t
                }
            }
        }

        let sorted = mergedByNorad.values.sorted { $0.NORAD_CAT_ID < $1.NORAD_CAT_ID }
        return (sorted, allUsedCache)
    }

    private static func fetchOrReadCachedCSV(
        urlString: String,
        cacheURL: URL,
        ttl: TimeInterval,
        forceRefresh: Bool,
        session: URLSession
    ) async throws -> (targets: [CelesTrakTarget], usedCache: Bool) {
        let fm = FileManager.default
        if !forceRefresh,
           fm.fileExists(atPath: cacheURL.path),
           let attrs = try? fm.attributesOfItem(atPath: cacheURL.path),
           let modDate = attrs[.modificationDate] as? Date,
           Date().timeIntervalSince(modDate) < ttl,
           let text = try? String(contentsOf: cacheURL, encoding: .utf8) {
            let parsed = parseGPCsv(text)
            if !parsed.isEmpty {
                return (parsed, true)
            }
        }

        guard let url = URL(string: urlString) else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.setValue("gzip, deflate, br", forHTTPHeaderField: "Accept-Encoding")

        do {
            let (data, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw URLError(.badServerResponse)
            }
            let text = String(decoding: data, as: UTF8.self)
            let parsed = parseGPCsv(text)
            if !parsed.isEmpty {
                try? text.write(to: cacheURL, atomically: true, encoding: .utf8)
                return (parsed, false)
            }
            throw URLError(.cannotParseResponse)
        } catch {
            if fm.fileExists(atPath: cacheURL.path),
               let text = try? String(contentsOf: cacheURL, encoding: .utf8) {
                let parsed = parseGPCsv(text)
                if !parsed.isEmpty {
                    return (parsed, true)
                }
            }
            throw error
        }
    }
}

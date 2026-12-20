import Foundation
import SQLite3

private let SQLITE_TRANSIENT_DESTRUCTOR = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

internal struct ReferenceSyncInfo: Codable, Sendable {
    internal let satcatRowCount: Int
    internal let transmitterRowCount: Int
    internal let lastSatcatSync: Date?
    internal let lastTransmitterSync: Date?

    internal var isEmpty: Bool {
        satcatRowCount == 0 && transmitterRowCount == 0
    }
}

internal struct ReferenceSnapshot: Sendable {
    internal let satcatByNorad: [Int: SatCatMetadata]
    internal let verifiedBandsByNorad: [Int: AOSEarthSatBandMask]
    internal let syncInfo: ReferenceSyncInfo
}

private struct SatNOGSRawTransmitter: Decodable {
    let uuid: String?
    let description: String?
    let alive: Bool?
    let uplink_low: Int64?
    let uplink_high: Int64?
    let downlink_low: Int64?
    let downlink_high: Int64?
    let mode: String?
    let baud: Double?
    let norad_cat_id: Int?
    let status: String?
    let service: String?
}

/// Local SQLite store holding normalized SATCAT metadata and SatNOGS radio transmitter frequencies.
/// Designed to mirror and merge cleanly into Regulus's `astreos.sqlite3` without live network calls on load.
internal final class SatelliteReferenceSQLiteStore: @unchecked Sendable {
    internal let databaseURL: URL
    private let queue = DispatchQueue(label: "com.aos.satelliteReferenceSQLite", qos: .userInitiated)

    internal init(databaseURL: URL? = nil) {
        if let databaseURL {
            self.databaseURL = databaseURL
        } else {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            let dir = docs.appendingPathComponent("satellites", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.databaseURL = dir.appendingPathComponent("earthSatReference.sqlite3")
        }
        queue.sync {
            try? self.initializeSchema()
        }
    }

    // MARK: - Schema Initialization

    private func openDatabase() throws -> OpaquePointer {
        try? FileManager.default.createDirectory(
            at: databaseURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        if sqlite3_open_v2(databaseURL.path, &db, flags, nil) != SQLITE_OK || db == nil {
            let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "Unable to open SQLite database"
            if let db { sqlite3_close(db) }
            throw NSError(domain: "com.aos.earthSatSQLite", code: 1, userInfo: [NSLocalizedDescriptionKey: msg])
        }
        sqlite3_exec(db, "PRAGMA journal_mode=WAL;", nil, nil, nil)
        sqlite3_exec(db, "PRAGMA synchronous=NORMAL;", nil, nil, nil)
        return db!
    }

    private func initializeSchema() throws {
        let db = try openDatabase()
        defer { sqlite3_close(db) }

        let ddl = """
        CREATE TABLE IF NOT EXISTS satcat_meta (
            norad_id INTEGER PRIMARY KEY,
            object_type TEXT NOT NULL,
            ops_status TEXT NOT NULL,
            owner TEXT NOT NULL,
            rcs REAL NOT NULL,
            apogee REAL NOT NULL,
            perigee REAL NOT NULL,
            launch_date TEXT NOT NULL,
            updated_at INTEGER NOT NULL
        );

        CREATE TABLE IF NOT EXISTS sat_transmitters (
            uuid TEXT PRIMARY KEY,
            norad_id INTEGER NOT NULL,
            description TEXT NOT NULL,
            downlink_low INTEGER,
            downlink_high INTEGER,
            uplink_low INTEGER,
            uplink_high INTEGER,
            mode TEXT NOT NULL,
            baud REAL,
            service TEXT NOT NULL,
            band_mask INTEGER NOT NULL,
            alive INTEGER NOT NULL
        );

        CREATE INDEX IF NOT EXISTS idx_sat_tx_norad ON sat_transmitters(norad_id);

        CREATE TABLE IF NOT EXISTS sat_reference_sync (
            source TEXT PRIMARY KEY,
            last_synced_at INTEGER NOT NULL,
            record_count INTEGER NOT NULL
        );
        """

        var errMsg: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, ddl, nil, nil, &errMsg) != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "DDL execution failed"
            sqlite3_free(errMsg)
            throw NSError(domain: "com.aos.earthSatSQLite", code: 1, userInfo: [NSLocalizedDescriptionKey: msg])
        }
    }

    // MARK: - Fast Local Read (Zero Network)

    internal func getSyncInfo() -> ReferenceSyncInfo {
        queue.sync {
            guard let db = try? openDatabase() else {
                return ReferenceSyncInfo(satcatRowCount: 0, transmitterRowCount: 0, lastSatcatSync: nil, lastTransmitterSync: nil)
            }
            defer { sqlite3_close(db) }
            return readSyncInfoUnlocked(db: db)
        }
    }

    private func readSyncInfoUnlocked(db: OpaquePointer) -> ReferenceSyncInfo {
        var satcatCount = 0
        var txCount = 0
        var satcatDate: Date?
        var txDate: Date?

        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT source, last_synced_at, record_count FROM sat_reference_sync;", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let cStr = sqlite3_column_text(stmt, 0) else { continue }
                let source = String(cString: cStr)
                let ts = sqlite3_column_int64(stmt, 1)
                let count = Int(sqlite3_column_int64(stmt, 2))
                if source == "satcat" {
                    satcatCount = count
                    if ts > 0 { satcatDate = Date(timeIntervalSince1970: TimeInterval(ts)) }
                } else if source == "satnogs" {
                    txCount = count
                    if ts > 0 { txDate = Date(timeIntervalSince1970: TimeInterval(ts)) }
                }
            }
        }
        sqlite3_finalize(stmt)

        return ReferenceSyncInfo(
            satcatRowCount: satcatCount,
            transmitterRowCount: txCount,
            lastSatcatSync: satcatDate,
            lastTransmitterSync: txDate
        )
    }

    internal func loadSnapshot() -> ReferenceSnapshot {
        queue.sync {
            guard let db = try? openDatabase() else {
                let empty = ReferenceSyncInfo(satcatRowCount: 0, transmitterRowCount: 0, lastSatcatSync: nil, lastTransmitterSync: nil)
                return ReferenceSnapshot(satcatByNorad: [:], verifiedBandsByNorad: [:], syncInfo: empty)
            }
            defer { sqlite3_close(db) }

            let info = readSyncInfoUnlocked(db: db)
            var satcatMap: [Int: SatCatMetadata] = [:]
            satcatMap.reserveCapacity(max(info.satcatRowCount, 256))

            var stmt1: OpaquePointer?
            let q1 = "SELECT norad_id, object_type, ops_status, owner, rcs, apogee, perigee, launch_date FROM satcat_meta;"
            if sqlite3_prepare_v2(db, q1, -1, &stmt1, nil) == SQLITE_OK {
                while sqlite3_step(stmt1) == SQLITE_ROW {
                    let norad = Int(sqlite3_column_int64(stmt1, 0))
                    let objType = sqlite3_column_text(stmt1, 1).map { String(cString: $0) } ?? "UNK"
                    let ops = sqlite3_column_text(stmt1, 2).map { String(cString: $0) } ?? ""
                    let owner = sqlite3_column_text(stmt1, 3).map { String(cString: $0) } ?? ""
                    let rcs = Float(sqlite3_column_double(stmt1, 4))
                    let apogee = Float(sqlite3_column_double(stmt1, 5))
                    let perigee = Float(sqlite3_column_double(stmt1, 6))
                    let launch = sqlite3_column_text(stmt1, 7).map { String(cString: $0) } ?? ""

                    satcatMap[norad] = SatCatMetadata(
                        noradID: norad,
                        objectType: SatCatObjectType(rawCode: objType),
                        opsStatus: ops,
                        owner: owner,
                        rcs: rcs,
                        apogeeKm: apogee,
                        perigeeKm: perigee,
                        launchDate: launch
                    )
                }
            }
            sqlite3_finalize(stmt1)

            var bandMap: [Int: AOSEarthSatBandMask] = [:]
            var stmt2: OpaquePointer?
            let q2 = "SELECT norad_id, band_mask FROM sat_transmitters WHERE alive = 1;"
            if sqlite3_prepare_v2(db, q2, -1, &stmt2, nil) == SQLITE_OK {
                while sqlite3_step(stmt2) == SQLITE_ROW {
                    let norad = Int(sqlite3_column_int64(stmt2, 0))
                    let rawMask = UInt16(truncatingIfNeeded: sqlite3_column_int(stmt2, 1))
                    let mask = AOSEarthSatBandMask(rawValue: rawMask)
                    if let existing = bandMap[norad] {
                        bandMap[norad] = existing.union(mask)
                    } else {
                        bandMap[norad] = mask
                    }
                }
            }
            sqlite3_finalize(stmt2)

            return ReferenceSnapshot(
                satcatByNorad: satcatMap,
                verifiedBandsByNorad: bandMap,
                syncInfo: info
            )
        }
    }

    /// On-demand detail lookup for a single selected satellite (< 0.1 ms via index).
    internal func transmitters(forNoradID noradID: Int) -> [SatelliteTransmitter] {
        queue.sync {
            guard let db = try? openDatabase() else { return [] }
            defer { sqlite3_close(db) }

            var results: [SatelliteTransmitter] = []
            var stmt: OpaquePointer?
            let query = """
            SELECT uuid, description, downlink_low, downlink_high, uplink_low, uplink_high, mode, baud, service, band_mask, alive
            FROM sat_transmitters
            WHERE norad_id = ?
            ORDER BY downlink_low DESC;
            """
            if sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_int64(stmt, 1, sqlite3_int64(noradID))
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let uuid = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? UUID().uuidString
                    let desc = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
                    let dlLow: Int64? = sqlite3_column_type(stmt, 2) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, 2)
                    let dlHigh: Int64? = sqlite3_column_type(stmt, 3) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, 3)
                    let ulLow: Int64? = sqlite3_column_type(stmt, 4) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, 4)
                    let ulHigh: Int64? = sqlite3_column_type(stmt, 5) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, 5)
                    let mode = sqlite3_column_text(stmt, 6).map { String(cString: $0) } ?? ""
                    let baud: Double? = sqlite3_column_type(stmt, 7) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 7)
                    let service = sqlite3_column_text(stmt, 8).map { String(cString: $0) } ?? ""
                    let mask = AOSEarthSatBandMask(rawValue: UInt16(truncatingIfNeeded: sqlite3_column_int(stmt, 9)))
                    let alive = sqlite3_column_int(stmt, 10) != 0

                    results.append(
                        SatelliteTransmitter(
                            uuid: uuid,
                            noradID: noradID,
                            description: desc,
                            downlinkLowHz: dlLow,
                            downlinkHighHz: dlHigh,
                            uplinkLowHz: ulLow,
                            uplinkHighHz: ulHigh,
                            mode: mode,
                            baud: baud,
                            service: service,
                            bandMask: mask,
                            alive: alive
                        )
                    )
                }
            }
            sqlite3_finalize(stmt)
            return results
        }
    }

    // MARK: - Normalized Data Ingestion into SQLite (Periodic / Offline Sync)

    internal func ingestSatCatCSV(_ csvText: String) throws -> Int {
        let parsed = Self.normalizeSatCatCSV(csvText)
        try queue.sync {
            let db = try openDatabase()
            defer { sqlite3_close(db) }

            sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION;", nil, nil, nil)
            defer {
                if sqlite3_get_autocommit(db) == 0 {
                    sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
                }
            }

            let sql = """
            INSERT OR REPLACE INTO satcat_meta
            (norad_id, object_type, ops_status, owner, rcs, apogee, perigee, launch_date, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw NSError(domain: "com.aos.earthSatSQLite", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed preparing satcat_meta insert"])
            }
            defer { sqlite3_finalize(stmt) }

            let now = sqlite3_int64(Date().timeIntervalSince1970)
            for item in parsed {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                sqlite3_bind_int64(stmt, 1, sqlite3_int64(item.noradID))
                sqlite3_bind_text(stmt, 2, item.objectType.rawValue, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                sqlite3_bind_text(stmt, 3, item.opsStatus, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                sqlite3_bind_text(stmt, 4, item.owner, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                sqlite3_bind_double(stmt, 5, Double(item.rcs))
                sqlite3_bind_double(stmt, 6, Double(item.apogeeKm))
                sqlite3_bind_double(stmt, 7, Double(item.perigeeKm))
                sqlite3_bind_text(stmt, 8, item.launchDate, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                sqlite3_bind_int64(stmt, 9, now)
                _ = sqlite3_step(stmt)
            }

            let syncSQL = "INSERT OR REPLACE INTO sat_reference_sync (source, last_synced_at, record_count) VALUES ('satcat', ?, ?);"
            var syncStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, syncSQL, -1, &syncStmt, nil) == SQLITE_OK {
                sqlite3_bind_int64(syncStmt, 1, now)
                sqlite3_bind_int64(syncStmt, 2, sqlite3_int64(parsed.count))
                _ = sqlite3_step(syncStmt)
            }
            sqlite3_finalize(syncStmt)

            sqlite3_exec(db, "COMMIT;", nil, nil, nil)
        }
        return parsed.count
    }

    internal func ingestSatNOGSTransmittersJSON(_ jsonData: Data) throws -> Int {
        let normalized = try Self.normalizeSatNOGSJSON(jsonData)
        try queue.sync {
            let db = try openDatabase()
            defer { sqlite3_close(db) }

            sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION;", nil, nil, nil)
            defer {
                if sqlite3_get_autocommit(db) == 0 {
                    sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
                }
            }

            sqlite3_exec(db, "DELETE FROM sat_transmitters;", nil, nil, nil)

            let sql = """
            INSERT OR REPLACE INTO sat_transmitters
            (uuid, norad_id, description, downlink_low, downlink_high, uplink_low, uplink_high, mode, baud, service, band_mask, alive)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw NSError(domain: "com.aos.earthSatSQLite", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed preparing sat_transmitters insert"])
            }
            defer { sqlite3_finalize(stmt) }

            for tx in normalized {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                sqlite3_bind_text(stmt, 1, tx.uuid, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                sqlite3_bind_int64(stmt, 2, sqlite3_int64(tx.noradID))
                sqlite3_bind_text(stmt, 3, tx.description, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                if let v = tx.downlinkLowHz { sqlite3_bind_int64(stmt, 4, v) } else { sqlite3_bind_null(stmt, 4) }
                if let v = tx.downlinkHighHz { sqlite3_bind_int64(stmt, 5, v) } else { sqlite3_bind_null(stmt, 5) }
                if let v = tx.uplinkLowHz { sqlite3_bind_int64(stmt, 6, v) } else { sqlite3_bind_null(stmt, 6) }
                if let v = tx.uplinkHighHz { sqlite3_bind_int64(stmt, 7, v) } else { sqlite3_bind_null(stmt, 7) }
                sqlite3_bind_text(stmt, 8, tx.mode, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                if let b = tx.baud { sqlite3_bind_double(stmt, 9, b) } else { sqlite3_bind_null(stmt, 9) }
                sqlite3_bind_text(stmt, 10, tx.service, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                sqlite3_bind_int(stmt, 11, Int32(tx.bandMask.rawValue))
                sqlite3_bind_int(stmt, 12, tx.alive ? 1 : 0)
                _ = sqlite3_step(stmt)
            }

            let now = sqlite3_int64(Date().timeIntervalSince1970)
            let syncSQL = "INSERT OR REPLACE INTO sat_reference_sync (source, last_synced_at, record_count) VALUES ('satnogs', ?, ?);"
            var syncStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, syncSQL, -1, &syncStmt, nil) == SQLITE_OK {
                sqlite3_bind_int64(syncStmt, 1, now)
                sqlite3_bind_int64(syncStmt, 2, sqlite3_int64(normalized.count))
                _ = sqlite3_step(syncStmt)
            }
            sqlite3_finalize(syncStmt)

            sqlite3_exec(db, "COMMIT;", nil, nil, nil)
        }
        return normalized.count
    }

    // MARK: - Explicit Periodic Network Sync (Never Called Automatically on Regular Load)

    internal func syncFromRemote(session: URLSession = .shared) async throws -> ReferenceSyncInfo {
        guard let satcatURL = URL(string: "https://celestrak.org/pub/satcat.csv"),
              let satnogsURL = URL(string: "https://db.satnogs.org/api/transmitters/?format=json&alive=true") else {
            return getSyncInfo()
        }
        var satcatReq = URLRequest(url: satcatURL)
        satcatReq.setValue("gzip, deflate, br", forHTTPHeaderField: "Accept-Encoding")
        satcatReq.timeoutInterval = 45

        var satnogsReq = URLRequest(url: satnogsURL)
        satnogsReq.setValue("gzip, deflate, br", forHTTPHeaderField: "Accept-Encoding")
        satnogsReq.timeoutInterval = 45

        let finalSatcatReq = satcatReq
        let finalSatnogsReq = satnogsReq
        async let satcatPair = session.data(for: finalSatcatReq)
        async let satnogsPair = session.data(for: finalSatnogsReq)

        let (satcatData, satcatResp) = try await satcatPair
        if let http = satcatResp as? HTTPURLResponse, http.statusCode == 200 {
            let csvText = String(decoding: satcatData, as: UTF8.self)
            _ = try ingestSatCatCSV(csvText)
        }

        let (satnogsData, satnogsResp) = try await satnogsPair
        if let http = satnogsResp as? HTTPURLResponse, http.statusCode == 200 {
            _ = try ingestSatNOGSTransmittersJSON(satnogsData)
        }

        return getSyncInfo()
    }

    // MARK: - Raw Data Normalization Helpers

    internal static func normalizeSatCatCSV(_ text: String) -> [SatCatMetadata] {
        let lines = text.split(whereSeparator: \.isNewline)
        guard lines.count > 1 else { return [] }
        var output: [SatCatMetadata] = []
        output.reserveCapacity(lines.count - 1)

        let trimQuotes = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "'\""))

        for (index, rawLine) in lines.enumerated() {
            if index == 0 && rawLine.hasPrefix("OBJECT_NAME") { continue }
            let cols = CelesTrakFetchHelper.splitCSVRow(rawLine)
            guard cols.count >= 14 else { continue }

            let noradStr = cols[2].trimmingCharacters(in: trimQuotes)
            guard let norad = Int(noradStr), norad > 0 else { continue }

            let objType = SatCatObjectType(rawCode: cols[3].trimmingCharacters(in: trimQuotes))
            let ops = cols[4].trimmingCharacters(in: trimQuotes)
            let owner = cols[5].trimmingCharacters(in: trimQuotes)
            let launchDate = cols[6].trimmingCharacters(in: trimQuotes)
            let apogee = max(0, Float(cols[11].trimmingCharacters(in: trimQuotes)) ?? 0)
            let perigee = max(0, Float(cols[12].trimmingCharacters(in: trimQuotes)) ?? 0)
            let rcs = max(0, Float(cols[13].trimmingCharacters(in: trimQuotes)) ?? 0)

            output.append(
                SatCatMetadata(
                    noradID: norad,
                    objectType: objType,
                    opsStatus: ops,
                    owner: owner,
                    rcs: rcs,
                    apogeeKm: apogee,
                    perigeeKm: perigee,
                    launchDate: launchDate
                )
            )
        }
        return output
    }

    internal static func normalizeSatNOGSJSON(_ data: Data) throws -> [SatelliteTransmitter] {
        let rawItems = try JSONDecoder().decode([SatNOGSRawTransmitter].self, from: data)
        var seenUUIDs = Set<String>()
        var output: [SatelliteTransmitter] = []
        output.reserveCapacity(rawItems.count)

        let trimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "'\""))

        for raw in rawItems {
            guard let norad = raw.norad_cat_id, norad > 0 else { continue }
            let isAlive = raw.alive ?? false
            let statusLower = (raw.status ?? "").lowercased()
            if !isAlive || statusLower == "invalid" || statusLower == "inactive" {
                continue
            }

            let dlLow = (raw.downlink_low ?? 0) > 0 ? raw.downlink_low : nil
            let dlHigh = (raw.downlink_high ?? 0) > 0 ? raw.downlink_high : nil
            let ulLow = (raw.uplink_low ?? 0) > 0 ? raw.uplink_low : nil
            let ulHigh = (raw.uplink_high ?? 0) > 0 ? raw.uplink_high : nil

            guard dlLow != nil || ulLow != nil else { continue }

            let uuid = (raw.uuid ?? "").trimmingCharacters(in: trimSet)
            guard !uuid.isEmpty, !seenUUIDs.contains(uuid) else { continue }
            seenUUIDs.insert(uuid)

            var mask: AOSEarthSatBandMask = []
            if let f = dlLow { mask.formUnion(.from(hz: f)) }
            if let f = dlHigh { mask.formUnion(.from(hz: f)) }
            if let f = ulLow { mask.formUnion(.from(hz: f)) }
            if let f = ulHigh { mask.formUnion(.from(hz: f)) }
            guard !mask.isEmpty else { continue }

            let desc = (raw.description ?? "Transmitter").trimmingCharacters(in: trimSet)
            let mode = (raw.mode ?? "RF").trimmingCharacters(in: trimSet)
            let service = (raw.service ?? "Unknown").trimmingCharacters(in: trimSet)
            let cleanBaud = (raw.baud ?? 0) > 0 ? raw.baud : nil

            output.append(
                SatelliteTransmitter(
                    uuid: uuid,
                    noradID: norad,
                    description: desc.isEmpty ? "Transmitter" : desc,
                    downlinkLowHz: dlLow,
                    downlinkHighHz: dlHigh,
                    uplinkLowHz: ulLow,
                    uplinkHighHz: ulHigh,
                    mode: mode.isEmpty ? "RF" : mode,
                    baud: cleanBaud,
                    service: service,
                    bandMask: mask,
                    alive: true
                )
            )
        }
        return output
    }
}

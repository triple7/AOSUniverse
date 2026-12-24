#if os(macOS)
import AppKit
#endif
import Darwin
import Metal
import SceneKit
import SwiftCelesTrak
import XCTest
import simd
@testable import AOSUniverse

final class AOSUniverseTests: XCTestCase {

    func testMaster64CubedBlueprintsDecodeAndTightBoundsNeverClip() {
        XCTAssertEqual(AOSVoxelSpacecraftTemplate.allCases.count, 49)
        XCTAssertEqual(VoxelSatelliteBlueprints.tightHalfExtents.count, 49)

        let decoded = VoxelSatelliteBlueprints.decodeAllMasterVolumes()
        XCTAssertEqual(decoded.count, 49 * 64 * 64 * 64)

        let pad: Float = 2.0 / 64.0 + 1e-4

        for template in AOSVoxelSpacecraftTemplate.allCases {
            let tIdx = Int(template.rawValue)
            let base = tIdx * 64 * 64 * 64
            let ext = VoxelSatelliteBlueprints.tightHalfExtents[tIdx]
            let boundX = min(1.0, ext.x + pad)
            let boundY = min(1.0, ext.y + pad)
            let boundZ = min(1.0, ext.z + pad)

            var occupied = 0
            for z in 0..<64 {
                let zBoxMin = (Float(z) / 64.0) * 2.0 - 1.0
                let zBoxMax = (Float(z + 1) / 64.0) * 2.0 - 1.0
                for y in 0..<64 {
                    let yBoxMin = (Float(y) / 64.0) * 2.0 - 1.0
                    let yBoxMax = (Float(y + 1) / 64.0) * 2.0 - 1.0
                    let rowOff = base + (z * 4096) + (y * 64)
                    for x in 0..<64 {
                        let mat = decoded[rowOff + x]
                        if mat != 0 {
                            occupied += 1
                            XCTAssertLessThanOrEqual(mat, 13, "Invalid material \(mat) in \(template)")
                            let xBoxMin = (Float(x) / 64.0) * 2.0 - 1.0
                            let xBoxMax = (Float(x + 1) / 64.0) * 2.0 - 1.0
                            XCTAssertGreaterThanOrEqual(xBoxMin, -boundX, "X min clipped in \(template) at x=\(x)")
                            XCTAssertLessThanOrEqual(xBoxMax, boundX, "X max clipped in \(template) at x=\(x)")
                            XCTAssertGreaterThanOrEqual(yBoxMin, -boundY, "Y min clipped in \(template) at y=\(y)")
                            XCTAssertLessThanOrEqual(yBoxMax, boundY, "Y max clipped in \(template) at y=\(y)")
                            XCTAssertGreaterThanOrEqual(zBoxMin, -boundZ, "Z min clipped in \(template) at z=\(z)")
                            XCTAssertLessThanOrEqual(zBoxMax, boundZ, "Z max clipped in \(template) at z=\(z)")
                        }
                    }
                }
            }
            XCTAssertGreaterThan(occupied, 500, "Template \(template) has unexpectedly few voxels: \(occupied)")
        }
    }

    func testFoldedSliceAtlasParityAndFeatureSurvivalAcrossAllFourTiers() {
        let decoded = VoxelSatelliteBlueprints.decodeAllMasterVolumes()

        for tier in AOSVoxelResolutionTier.allCases {
            let atlas = VoxelSatelliteAtlas.buildRawAtlasBytes(for: tier)
            XCTAssertEqual(atlas.count, tier.atlasByteSize)

            let fineN = tier.fineGridSize
            let coarseN = tier.coarseGridSize

            for template in AOSVoxelSpacecraftTemplate.allCases {
                var fineNonEmpty = 0
                var coarseNonEmpty = 0

                for z in 0..<fineN {
                    for y in 0..<fineN {
                        for x in 0..<fineN {
                            let m = VoxelSatelliteAtlas.sampleMaterialRaw(
                                from: atlas,
                                tier: tier,
                                template: template,
                                x: x,
                                y: y,
                                z: z,
                                useCoarse: false
                            )
                            if m > 0 {
                                fineNonEmpty += 1
                            }
                            if tier == .tier64 {
                                let masterM = decoded[Int(template.rawValue) * 262_144 + z * 4096 + y * 64 + x]
                                XCTAssertEqual(m, masterM, "64^3 folded-slice mismatch for \(template) at (\(x),\(y),\(z))")
                            }
                        }
                    }
                }

                for cz in 0..<coarseN {
                    for cy in 0..<coarseN {
                        for cx in 0..<coarseN {
                            let cm = VoxelSatelliteAtlas.sampleMaterialRaw(
                                from: atlas,
                                tier: tier,
                                template: template,
                                x: cx,
                                y: cy,
                                z: cz,
                                useCoarse: true
                            )
                            if cm > 0 {
                                coarseNonEmpty += 1
                            }
                        }
                    }
                }

                XCTAssertGreaterThan(fineNonEmpty, 0, "Template \(template) empty in fine grid at tier \(tier)")
                XCTAssertGreaterThan(coarseNonEmpty, 0, "Template \(template) empty in coarse MIP at tier \(tier)")
            }

            if let device = MTLCreateSystemDefaultDevice() {
                let tex = VoxelSatelliteAtlas.makeAtlasTexture(device: device, tier: tier)
                XCTAssertNotNil(tex)
                XCTAssertEqual(tex?.width, tier.atlasWidth)
                XCTAssertEqual(tex?.height, tier.atlasHeight)
            }
        }
    }

    func testClassifierAndRealLifeTemplateInheritance() {
        func makeRecord(norad: Int, name: String, meanMotion: Double = 15.1, ecc: Double = 0.001, objType: SatCatObjectType = .payload) -> CompactSatRecord {
            let cols = [
                name, "2020-001A", "2026-12-24T00:00:00.000000",
                String(meanMotion), String(ecc), "51.6", "120.0", "45.0", "10.0",
                "0", "U", "\(norad)", "999", "1000", "0.0001", "0.00001", "0"
            ]
            let target = CelesTrakTarget(data: cols)
            let meta = SatCatMetadata(
                noradID: norad,
                objectType: objType,
                opsStatus: "+",
                owner: "US",
                rcs: 5.0,
                apogeeKm: 550,
                perigeeKm: 540,
                launchDate: "2020-01-01"
            )
            let enriched = SatelliteClassifier.classify(target: target, satcat: meta, verifiedBands: nil)
            return CompactSatRecord(from: enriched)
        }

        // Flagships & Stations
        XCTAssertEqual(VoxelSatelliteTemplate.resolve(for: makeRecord(norad: 25544, name: "ISS (ZARYA)")), .issZarya)
        XCTAssertEqual(VoxelSatelliteTemplate.resolve(for: makeRecord(norad: 48274, name: "CSS (TIANHE)")), .tiangongCSS)
        XCTAssertEqual(VoxelSatelliteTemplate.resolve(for: makeRecord(norad: 100882, name: "CREW DRAGON 13")), .crewCargoCapsule)
        XCTAssertEqual(VoxelSatelliteTemplate.resolve(for: makeRecord(norad: 20580, name: "HST")), .hubbleScope)

        // Rescued NASA missions previously trapped in classicPayload
        let chandra = makeRecord(norad: 25867, name: "CXO", meanMotion: 0.38, ecc: 0.75)
        XCTAssertEqual(chandra.category, .science)
        XCTAssertEqual(VoxelSatelliteTemplate.resolve(for: chandra), .chandraScope)

        let jason3 = makeRecord(norad: 41240, name: "JASON-3", meanMotion: 12.8)
        XCTAssertEqual(jason3.category, .weather)
        XCTAssertEqual(VoxelSatelliteTemplate.resolve(for: jason3), .jasonAltimeter)

        XCTAssertEqual(VoxelSatelliteTemplate.resolve(for: makeRecord(norad: 25994, name: "TERRA")), .terraEOS)
        XCTAssertEqual(VoxelSatelliteTemplate.resolve(for: makeRecord(norad: 27424, name: "AQUA")), .aquaEOS)
        XCTAssertEqual(VoxelSatelliteTemplate.resolve(for: makeRecord(norad: 28376, name: "AURA")), .auraEOS)
        XCTAssertEqual(VoxelSatelliteTemplate.resolve(for: makeRecord(norad: 51850, name: "GOES 18", meanMotion: 1.0027)), .goesWeather)
        XCTAssertEqual(VoxelSatelliteTemplate.resolve(for: makeRecord(norad: 40732, name: "METEOSAT-11 (MSG-4)", meanMotion: 1.0027)), .spinDrumWeather)
        XCTAssertEqual(VoxelSatelliteTemplate.resolve(for: makeRecord(norad: 19548, name: "TDRS 3", meanMotion: 1.0027)), .tdrsUmbrella)

        // Bluetooth / IoT CubeSats must NOT hijack Hubble or Kepler telescopes
        let hubbleCube = makeRecord(norad: 64562, name: "HUBBLE 6")
        XCTAssertEqual(hubbleCube.category, .amateurCubeSat)
        XCTAssertEqual(VoxelSatelliteTemplate.resolve(for: hubbleCube), .cubeSat3UPeacock)

        let lemurHubble = makeRecord(norad: 64565, name: "LEMUR-2-HUBBLE-4")
        XCTAssertEqual(lemurHubble.category, .amateurCubeSat)
        XCTAssertEqual(VoxelSatelliteTemplate.resolve(for: lemurHubble), .cubeSat3UPeacock)

        let keplerCube = makeRecord(norad: 48900, name: "KEPLER-15")
        XCTAssertEqual(keplerCube.category, .amateurCubeSat)
        XCTAssertEqual(VoxelSatelliteTemplate.resolve(for: keplerCube), .cubeSat3UPeacock)

        // Constellations & Radar
        XCTAssertEqual(VoxelSatelliteTemplate.resolve(for: makeRecord(norad: 44713, name: "STARLINK-1007")), .starlinkV1Fin)
        XCTAssertEqual(VoxelSatelliteTemplate.resolve(for: makeRecord(norad: 58200, name: "STARLINK-31050")), .starlinkV2Wing)
        XCTAssertEqual(VoxelSatelliteTemplate.resolve(for: makeRecord(norad: 63500, name: "KUIPER-0042")), .flatBroadbandLeo)
        XCTAssertEqual(VoxelSatelliteTemplate.resolve(for: makeRecord(norad: 39634, name: "SENTINEL-1A")), .sarRadarBar)
        XCTAssertEqual(VoxelSatelliteTemplate.resolve(for: makeRecord(norad: 24792, name: "IRIDIUM 8")), .iridiumClassicPrism)
        XCTAssertEqual(VoxelSatelliteTemplate.resolve(for: makeRecord(norad: 41917, name: "IRIDIUM 106")), .iridiumNextWedge)
        XCTAssertEqual(VoxelSatelliteTemplate.resolve(for: makeRecord(norad: 40000, name: "FALCON 9 R/B", objType: .rocketBody)), .rocketUpperStage)

        // Deep-Space NASA Mission Lookups (for AI_Regulus Horizons spacecraft)
        XCTAssertEqual(AOSVoxelSpacecraftTemplate.resolveNamedMission("Voyager 1"), .voyagerProbe)
        XCTAssertEqual(AOSVoxelSpacecraftTemplate.resolveNamedMission("Cassini Huygens"), .cassiniHuygens)
        XCTAssertEqual(AOSVoxelSpacecraftTemplate.resolveNamedMission("Pioneer 10"), .pioneerProbe)
        XCTAssertEqual(AOSVoxelSpacecraftTemplate.resolveNamedMission("New Horizons"), .newHorizons)
        XCTAssertEqual(AOSVoxelSpacecraftTemplate.resolveNamedMission("Juno"), .junoPinwheel)
        XCTAssertEqual(AOSVoxelSpacecraftTemplate.resolveNamedMission("Parker Solar Probe"), .parkerSolarProbe)
        XCTAssertEqual(AOSVoxelSpacecraftTemplate.resolveNamedMission("Mars Reconnaissance Orbiter"), .mroMars)
        XCTAssertEqual(AOSVoxelSpacecraftTemplate.resolveNamedMission("MAVEN"), .mavenMars)
        XCTAssertEqual(AOSVoxelSpacecraftTemplate.resolveNamedMission("Europa Clipper"), .europaClipper)
        XCTAssertEqual(AOSVoxelSpacecraftTemplate.resolveNamedMission("Dawn"), .dawnIon)
        XCTAssertEqual(AOSVoxelSpacecraftTemplate.resolveNamedMission("Rosetta"), .rosettaComet)
        XCTAssertEqual(AOSVoxelSpacecraftTemplate.resolveNamedMission("OSIRIS-REx"), .osirisRex)
        XCTAssertEqual(AOSVoxelSpacecraftTemplate.resolveNamedMission("Deep Impact"), .deepImpactEPOXI)
        XCTAssertEqual(AOSVoxelSpacecraftTemplate.resolveNamedMission("Kepler"), .keplerScope)
    }

    @MainActor
    func testRender64CubedGalleryAndMemoryProfileIfRequested() async throws {
        #if os(macOS)
        guard let jobPath = ProcessInfo.processInfo.environment["AOS_VOXEL_RENDER_JOB"],
              !jobPath.isEmpty,
              FileManager.default.fileExists(atPath: jobPath),
              let jobData = try? Data(contentsOf: URL(fileURLWithPath: jobPath)),
              let job = try? JSONSerialization.jsonObject(with: jobData) as? [String: String],
              let outDirStr = job["artifact_dir"],
              let satsDirStr = job["satellites_dir"],
              let device = MTLCreateSystemDefaultDevice() else {
            return
        }

        let outDir = URL(fileURLWithPath: outDirStr, isDirectory: true)
        let satsDir = URL(fileURLWithPath: satsDirStr, isDirectory: true)
        let sqliteURL = satsDir.appendingPathComponent("earthSatReference.sqlite3")

        // Load real merged CelesTrak GP targets from local cache (zero network required)
        var mergedByNorad: [Int: CelesTrakTarget] = [:]
        for csvName in ["gp_active.csv", "gp_last_30_days.csv", "gp_rocket_bodies.csv"] {
            let csvURL = satsDir.appendingPathComponent("cache/\(csvName)")
            if let text = try? String(contentsOf: csvURL, encoding: .utf8) {
                for t in CelesTrakFetchHelper.parseGPCsv(text) where mergedByNorad[t.NORAD_CAT_ID] == nil {
                    mergedByNorad[t.NORAD_CAT_ID] = t
                }
            }
        }
        let cachedTargets = mergedByNorad.values.sorted { $0.NORAD_CAT_ID < $1.NORAD_CAT_ID }
        XCTAssertGreaterThan(cachedTargets.count, 10_000)

        // Build SceneKit + Metal offscreen 4x-MSAA renderer
        let scene = SCNScene()
        scene.background.contents = NSColor(calibratedRed: 0.012, green: 0.016, blue: 0.028, alpha: 1.0)

        let earthNode = SCNNode()
        earthNode.name = "Earth"
        let earthSphere = SCNSphere(radius: 2.0)
        earthSphere.segmentCount = 96
        let earthMat = SCNMaterial()
        earthMat.lightingModel = .blinn
        let docsDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        let earthTexCandidates = [
            docsDir?.appendingPathComponent("earth/2k_earth_daymap.jpg"),
            docsDir?.appendingPathComponent("earth/earth_2k.jpg"),
            docsDir?.appendingPathComponent("planets/earth.jpg")
        ].compactMap { $0 }
        if let foundTex = earthTexCandidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }),
           let img = NSImage(contentsOf: foundTex) {
            earthMat.diffuse.contents = img
        } else {
            earthMat.diffuse.contents = NSColor(calibratedRed: 0.09, green: 0.22, blue: 0.46, alpha: 1.0)
        }
        earthMat.specular.contents = NSColor(white: 0.25, alpha: 1.0)
        earthSphere.materials = [earthMat]
        let earthGeom = SCNNode(geometry: earthSphere)
        earthGeom.name = "Earth_geometry"
        earthNode.addChildNode(earthGeom)
        scene.rootNode.addChildNode(earthNode)

        let sunLight = SCNLight()
        sunLight.type = .directional
        sunLight.intensity = 1150
        let sunNode = SCNNode()
        sunNode.name = "Sun"
        sunNode.light = sunLight
        sunNode.simdPosition = SIMD3<Float>(10, 5, 10)
        sunNode.simdLook(at: .zero, up: SIMD3<Float>(0, 1, 0), localFront: SIMD3<Float>(0, 0, -1))
        scene.rootNode.addChildNode(sunNode)

        let ambLight = SCNLight()
        ambLight.type = .ambient
        ambLight.intensity = 180
        ambLight.color = NSColor(calibratedRed: 0.35, green: 0.45, blue: 0.65, alpha: 1.0)
        let ambNode = SCNNode()
        ambNode.light = ambLight
        scene.rootNode.addChildNode(ambNode)

        let cam = SCNCamera()
        cam.fieldOfView = 36.0
        cam.zNear = 0.004
        cam.zFar = 200.0
        cam.wantsHDR = true
        cam.bloomIntensity = 0.25
        cam.bloomThreshold = 1.45
        let camNode = SCNNode()
        camNode.camera = cam
        scene.rootNode.addChildNode(camNode)

        let scnRenderer = SCNRenderer(device: device, options: nil)
        scnRenderer.scene = scene
        scnRenderer.pointOfView = camNode

        func savePNG(_ image: NSImage, name: String) {
            guard let tiff = image.tiffRepresentation,
                  let rep = NSBitmapImageRep(data: tiff),
                  let png = rep.representation(using: .png, properties: [:]) else { return }
            try? png.write(to: outDir.appendingPathComponent(name))
        }

        func samplePhysFootprintMB() -> Double {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size) / 4
            let kr = withUnsafeMutablePointer(to: &info) { ptr in
                ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
                }
            }
            return (kr == KERN_SUCCESS) ? (Double(info.phys_footprint) / 1_048_576.0) : 0.0
        }

        let manager = AOSEarthSatManager(sqliteReferenceURL: sqliteURL)
        let nowJD = (Date().timeIntervalSince1970 / 86_400.0) + 2_440_587.5
        _ = try await manager.load(
            in: scene,
            containerNode: earthNode,
            cachedTargets: cachedTargets,
            lastUpdatedJD: nowJD,
            orbitTTLHours: 24.0,
            forceRefresh: false
        )

        // 1. Empirical 4-Tier Memory & Frame-Time Profile (8^3, 16^3, 32^3, 64^3)
        var tierMetrics: [[String: Any]] = []
        let viewport = CGSize(width: 1440, height: 900)
        for tier in AOSVoxelResolutionTier.allCases {
            var cfg = AOSEarthSatRenderConfig(voxelTier: tier, colorMode: .realistic)
            cfg.lighting.isEnabled = true
            manager.applyRenderConfig(cfg)
            if let iss = manager.body(forNoradID: 25544),
               let anchor = manager.focusNode(for: iss, showOrbitPaths: true) {
                let p = anchor.simdWorldPosition
                let rDir = simd_normalize(p)
                camNode.simdPosition = p + simd_normalize(rDir * 0.55 + SIMD3<Float>(0.35, 0.42, 0.48)) * 0.068
                camNode.simdLook(at: p, up: rDir, localFront: SIMD3<Float>(0, 0, -1))
            }
            manager.update(atTime: 1.0)
            // Warmup frame
            _ = scnRenderer.snapshot(atTime: 1.0, with: viewport, antialiasingMode: .multisampling4X)

            let t0 = CFAbsoluteTimeGetCurrent()
            let frames = 12
            var lastImg: NSImage?
            for f in 0..<frames {
                let tm = 1.1 + Double(f) * 0.016
                manager.update(atTime: tm)
                lastImg = scnRenderer.snapshot(atTime: tm, with: viewport, antialiasingMode: .multisampling4X)
            }
            let avgFrameMs = ((CFAbsoluteTimeGetCurrent() - t0) * 1000.0) / Double(frames)
            let telem = manager.telemetry
            tierMetrics.append([
                "tier": tier.rawValue,
                "dimensions": tier.dimensionsLabel,
                "rawAtlasKB": tier.atlasKilobytes,
                "allocatedAtlasKB": Double(telem.voxelVRAMBytes) / 1024.0,
                "metalBuffersMB": Double(telem.metalBufferBytes) / 1_048_576.0,
                "propagatorRAMMB": Double(telem.propagatorRAMBytes) / 1_048_576.0,
                "deviceMetalAllocatedMB": Double(device.currentAllocatedSize) / 1_048_576.0,
                "processPhysFootprintMB": samplePhysFootprintMB(),
                "avgMacroFrameMs": avgFrameMs,
                "equivMacroFPS": min(120.0, 1000.0 / max(0.1, avgFrameMs)),
                "loadedSatellites": telem.loadedCount
            ])
            if tier == .tier8, let img = lastImg {
                savePNG(img, name: "render_tierA_8cubed_iss_macro.png")
            }
        }

        let metricsJSON = try JSONSerialization.data(withJSONObject: tierMetrics, options: [.prettyPrinted, .sortedKeys])
        try metricsJSON.write(to: outDir.appendingPathComponent("scratch/memory_profile_4tiers.json"))

        // 2. Render 64x64x64 Showcase Gallery at 1440x900 4x-MSAA
        // Overview 1: LEO Horizon + Constellations
        _ = manager.focusNode(for: nil)
        cam.fieldOfView = 50.0
        camNode.simdPosition = SIMD3<Float>(1.65, 1.05, 2.55)
        camNode.simdLook(at: SIMD3<Float>(0, 0.25, 0), up: SIMD3<Float>(0, 1, 0), localFront: SIMD3<Float>(0, 0, -1))
        var overviewCfg = AOSEarthSatRenderConfig(voxelTier: .tier64, colorMode: .category, apparentScale: 1.15)
        overviewCfg.lighting.isEnabled = true
        manager.applyRenderConfig(overviewCfg)
        manager.update(atTime: 2.0)
        savePNG(scnRenderer.snapshot(atTime: 2.0, with: viewport, antialiasingMode: .multisampling4X), name: "render_1_leo_belt_64cubed.png")

        // Helper to render a close-up 64x64x64 macro portrait of any NORAD satellite
        func renderNoradMacro(norad: Int, filename: String, dist: Float = 0.058, viewOffset: SIMD3<Float> = SIMD3<Float>(0.42, 0.48, 0.55), lit: Bool = false, showOrbits: Bool = true) {
            guard let body = manager.body(forNoradID: norad),
                  let anchor = manager.focusNode(for: body, showOrbitPaths: showOrbits) else { return }
            var cfg = AOSEarthSatRenderConfig(voxelTier: .tier64, colorMode: .realistic)
            cfg.lighting.isEnabled = lit
            manager.applyRenderConfig(cfg)
            manager.update(atTime: 3.0)
            let p = anchor.simdWorldPosition
            let up = simd_normalize(p)
            let forward = simd_normalize(simd_cross(up, SIMD3<Float>(0, 1, 0)))
            let side = simd_normalize(simd_cross(forward, up))
            let camOffset = simd_normalize(side * viewOffset.x + up * viewOffset.y + forward * viewOffset.z) * dist
            cam.fieldOfView = 33.0
            camNode.simdPosition = p + camOffset
            camNode.simdLook(at: p, up: up, localFront: SIMD3<Float>(0, 0, -1))
            manager.update(atTime: 3.05)
            savePNG(scnRenderer.snapshot(atTime: 3.05, with: viewport, antialiasingMode: .multisampling4X), name: filename)
        }

        renderNoradMacro(norad: 25544, filename: "render_2_iss_64cubed_realistic.png", dist: 0.072, viewOffset: SIMD3<Float>(0.38, 0.56, 0.52), lit: false)
        renderNoradMacro(norad: 25544, filename: "render_3_iss_64cubed_sunlit_shimmer.png", dist: 0.072, viewOffset: SIMD3<Float>(0.38, 0.56, 0.52), lit: true)
        renderNoradMacro(norad: 48274, filename: "render_4_tiangong_64cubed_realistic.png", dist: 0.064, viewOffset: SIMD3<Float>(0.40, 0.62, 0.45), lit: true)
        renderNoradMacro(norad: 20580, filename: "render_5_hubble_64cubed_realistic.png", dist: 0.050, viewOffset: SIMD3<Float>(0.52, 0.42, 0.56), lit: true)
        renderNoradMacro(norad: 25867, filename: "render_6_chandra_64cubed_realistic.png", dist: 0.052, viewOffset: SIMD3<Float>(0.46, 0.44, 0.58), lit: true, showOrbits: false)
        renderNoradMacro(norad: 51850, filename: "render_7_goes18_64cubed_realistic.png", dist: 0.050, viewOffset: SIMD3<Float>(0.36, 0.48, 0.62), lit: true, showOrbits: false)
        renderNoradMacro(norad: 19548, filename: "render_8_tdrs3_64cubed_realistic.png", dist: 0.052, viewOffset: SIMD3<Float>(0.35, 0.58, 0.52), lit: true, showOrbits: false)
        renderNoradMacro(norad: 27424, filename: "render_9_aqua_eos_64cubed_realistic.png", dist: 0.048, viewOffset: SIMD3<Float>(0.38, 0.52, 0.56), lit: true)
        renderNoradMacro(norad: 41240, filename: "render_10_jason3_64cubed_realistic.png", dist: 0.046, viewOffset: SIMD3<Float>(0.35, 0.52, 0.58), lit: true)
        renderNoradMacro(norad: 39634, filename: "render_11_sentinel1_sar_64cubed.png", dist: 0.046, viewOffset: SIMD3<Float>(0.52, 0.45, 0.48), lit: true)

        // 3. Deep-Space NASA Archetypes & Rocket Booster Showcase (using the exact same AOSEarthSatManager macro pipeline, spaced 25 deg apart)
        let showcaseSpecs: [(norad: Int, name: String, file: String, objType: SatCatObjectType, meanAnom: String)] = [
            (90001, "JWST", "render_12_jwst_64cubed.png", .payload, "0.0"),
            (90002, "VOYAGER 1", "render_13_voyager1_64cubed.png", .payload, "25.0"),
            (90003, "CASSINI HUYGENS", "render_14_cassini_64cubed.png", .payload, "50.0"),
            (90004, "JUNO", "render_15_juno_pinwheel_64cubed.png", .payload, "75.0"),
            (90005, "PARKER SOLAR PROBE", "render_16_parker_solar_64cubed.png", .payload, "100.0"),
            (90006, "EUROPA CLIPPER", "render_17_europa_clipper_64cubed.png", .payload, "125.0"),
            (90007, "FALCON 9 R/B", "render_18_rocket_upper_stage_64cubed.png", .rocketBody, "150.0")
        ]

        let isoEpoch = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: "Z", with: ".000000")
        var synthTargets: [CelesTrakTarget] = cachedTargets
        for spec in showcaseSpecs {
            let nameForType = (spec.objType == .rocketBody) ? "FALCON 9 R/B" : spec.name
            let cols = [
                nameForType, "2024-001A", isoEpoch,
                "6.0", "0.001", "28.5", "40.0", "10.0", spec.meanAnom,
                "0", "U", "\(spec.norad)", "999", "100", "0.00001", "0.0", "0"
            ]
            synthTargets.append(CelesTrakTarget(data: cols))
        }

        _ = try await manager.load(
            in: scene,
            containerNode: earthNode,
            cachedTargets: synthTargets,
            lastUpdatedJD: nowJD,
            orbitTTLHours: 24.0,
            forceRefresh: false
        )
        for spec in showcaseSpecs {
            renderNoradMacro(
                norad: spec.norad,
                filename: spec.file,
                dist: 0.056,
                viewOffset: SIMD3<Float>(0.42, 0.52, 0.56),
                lit: true,
                showOrbits: false
            )
        }
        manager.unload(purgeRAMCatalog: true)
        #endif
    }
}

//
//  AOSSpatialQueryable.swift
//  AOSUniverse
//

import Foundation
import SceneKit
import simd

/// Unified renderer-driven analytical ray/cone query protocol replacing `SCNView.hitTest`
/// across single-draw-call GPU clouds (EarthSats, GAIA/DESI octrees), Major Bodies, and volumetric/particle objects.
public protocol AOSSpatialQueryable: Sendable {
    func identifyBody(along ray: AOSSpatialRay) -> AOSSpatialHit?
}

/// Analytical 3D selection ray supporting both 60 Hz AR camera bore-sight scanning
/// (`renderer(_:updateAtTime:)`) and screen-space tap/click unprojection without acquiring `C3DSceneLock`.
public struct AOSSpatialRay: Sendable {
    public let worldOrigin: SIMD3<Float>
    public let worldDirection: SIMD3<Float>
    public let maxConeHalfAngleRadians: Float
    public let maxRangeSceneUnits: Float

    public init(
        worldOrigin: SIMD3<Float>,
        worldDirection: SIMD3<Float>,
        maxConeHalfAngleRadians: Float = 0.028,
        maxRangeSceneUnits: Float = 4_000_000.0
    ) {
        self.worldOrigin = worldOrigin
        let len = simd_length(worldDirection)
        self.worldDirection = len > 1e-6 ? (worldDirection / len) : SIMD3<Float>(0, 0, -1)
        self.maxConeHalfAngleRadians = maxConeHalfAngleRadians
        self.maxRangeSceneUnits = max(10.0, maxRangeSceneUnits)
    }

    /// Constructs a bore-sight ray directly from a camera `SCNNode` (looking down local `-Z`).
    public init(
        boreSightOf cameraNode: SCNNode,
        coneHalfAngleDegrees: Float? = nil
    ) {
        let wt = cameraNode.simdWorldTransform
        let origin = SIMD3<Float>(wt.columns.3.x, wt.columns.3.y, wt.columns.3.z)
        let forward = simd_normalize(-SIMD3<Float>(wt.columns.2.x, wt.columns.2.y, wt.columns.2.z))
        let fovDeg = Float(cameraNode.camera?.fieldOfView ?? 60.0)
        let halfAngleDeg = coneHalfAngleDegrees ?? min(3.2, max(1.4, fovDeg * 0.045))
        let zFar = Float(cameraNode.camera?.zFar ?? 4_000_000.0)
        self.init(
            worldOrigin: origin,
            worldDirection: forward,
            maxConeHalfAngleRadians: halfAngleDeg * (.pi / 180.0),
            maxRangeSceneUnits: zFar
        )
    }

    /// Analytically unprojects a 2D view tap/click point into a 3D world ray without calling `SCNView.hitTest` or `unprojectPoint`.
    public init?(
        screenPoint: CGPoint,
        viewportSize: CGSize,
        isViewFlipped: Bool = true,
        cameraNode: SCNNode,
        tapToleranceDegrees: Float = 1.65
    ) {
        let w = Float(viewportSize.width)
        let h = Float(viewportSize.height)
        guard w > 1.0, h > 1.0 else { return nil }

        let ndcX = (2.0 * Float(screenPoint.x) / w) - 1.0
        let rawY = (2.0 * Float(screenPoint.y) / h) - 1.0
        let ndcY = isViewFlipped ? -rawY : rawY

        let aspect = w / h
        let cam = cameraNode.camera
        let rayDirCam: SIMD3<Float>
        if let cam {
            let proj = cam.projectionTransform(withViewportSize: viewportSize)
            let m11 = Float(proj.m11)
            let m22 = Float(proj.m22)
            if abs(m11) > 1e-5 && abs(m22) > 1e-5 {
                rayDirCam = simd_normalize(
                    SIMD3<Float>(
                        ndcX / m11,
                        ndcY / m22,
                        -1.0
                    )
                )
            } else {
                let rawFov = Float(cam.fieldOfView)
                let tanHalfFovY = tan(max(5.0, min(rawFov, 150.0)) * (.pi / 360.0))
                rayDirCam = simd_normalize(SIMD3<Float>(ndcX * aspect * tanHalfFovY, ndcY * tanHalfFovY, -1.0))
            }
        } else {
            let tanHalfFovY = tan(60.0 * Float.pi / 360.0)
            rayDirCam = simd_normalize(SIMD3<Float>(ndcX * aspect * tanHalfFovY, ndcY * tanHalfFovY, -1.0))
        }

        let wt = cameraNode.presentation.simdWorldTransform
        let origin = SIMD3<Float>(wt.columns.3.x, wt.columns.3.y, wt.columns.3.z)
        let worldDir4 = wt * SIMD4<Float>(rayDirCam.x, rayDirCam.y, rayDirCam.z, 0.0)
        let worldDir = simd_normalize(SIMD3<Float>(worldDir4.x, worldDir4.y, worldDir4.z))
        let zFar = Float(cam?.zFar ?? 4_000_000.0)

        self.init(
            worldOrigin: origin,
            worldDirection: worldDir,
            maxConeHalfAngleRadians: tapToleranceDegrees * (.pi / 180.0),
            maxRangeSceneUnits: zFar
        )
    }
}

/// Matched celestial body hit returned by `AOSSpatialQueryable.identifyBody(along:)`,
/// carrying continuous angular proximity for `Regulus` reticle honing, CoreHaptics, and spatial audio.
public struct AOSSpatialHit: Sendable {
    public let body: AOSBody
    public let worldPosition: SIMD3<Float>
    public let localPosition: SIMD3<Float>
    public let angularDistanceDegrees: Float
    public let rangeSceneUnits: Float
    public let altitudeKm: Float

    public init(
        body: AOSBody,
        worldPosition: SIMD3<Float>,
        localPosition: SIMD3<Float>,
        angularDistanceDegrees: Float,
        rangeSceneUnits: Float,
        altitudeKm: Float = 0
    ) {
        self.body = body
        self.worldPosition = worldPosition
        self.localPosition = localPosition
        self.angularDistanceDegrees = angularDistanceDegrees
        self.rangeSceneUnits = rangeSceneUnits
        self.altitudeKm = altitudeKm
    }
}

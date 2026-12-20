//
//  SatelliteOrbitLineBuilder.swift
//  AOSUniverse
//

import Foundation
import SceneKit
import simd

#if os(iOS)
import UIKit
private typealias PlatformColor = UIColor
#elseif os(macOS)
import AppKit
private typealias PlatformColor = NSColor
#endif

/// Builds single-draw-call 3D orbit polylines with directional vertex-color gradients
/// for both Inertial (ECI) and Earth-Adjusted (rotating ECEF ground-track) trajectories.
internal enum SatelliteOrbitLineBuilder {

    static func buildOrbitOverlayNode(
        paths: AOSEarthSatOrbitPaths,
        showInertial: Bool,
        showEarthAdjusted: Bool
    ) -> SCNNode {
        let container = SCNNode()
        container.name = "SelectedSatelliteOrbitOverlay"

        if showInertial, paths.inertialPoints.count >= 2 {
            // Regulus Amiga500 gold / warm cream inertial trajectory
            let inertialNode = makeGradientPolylineNode(
                points: paths.inertialPoints,
                headColor: SIMD4<Float>(0.961, 0.804, 0.278, 0.94),
                tailColor: SIMD4<Float>(0.812, 0.624, 0.008, 0.16),
                name: "InertialOrbitLine"
            )
            container.addChildNode(inertialNode)
        }

        if showEarthAdjusted, paths.earthAdjustedPoints.count >= 2 {
            // AstreOS #FF6900 HUD orange Earth-adjusted ground-track trajectory
            let adjustedNode = makeGradientPolylineNode(
                points: paths.earthAdjustedPoints,
                headColor: SIMD4<Float>(1.000, 0.412, 0.000, 0.92),
                tailColor: SIMD4<Float>(0.761, 0.318, 0.000, 0.14),
                name: "EarthAdjustedOrbitLine"
            )
            container.addChildNode(adjustedNode)
        }

        return container
    }

    private static func makeGradientPolylineNode(
        points: [SIMD3<Float>],
        headColor: SIMD4<Float>,
        tailColor: SIMD4<Float>,
        name: String
    ) -> SCNNode {
        let vCount = points.count
        var packedPositions = [Float]()
        packedPositions.reserveCapacity(vCount * 3)
        var packedColors = [Float]()
        packedColors.reserveCapacity(vCount * 4)

        let denom = Float(max(1, vCount - 1))
        for (idx, pt) in points.enumerated() {
            let t = Float(idx) / denom
            let color = simd_mix(headColor, tailColor, SIMD4<Float>(repeating: t))
            packedPositions.append(pt.x)
            packedPositions.append(pt.y)
            packedPositions.append(pt.z)

            let linR = pow(max(color.x, 0.001), 2.2)
            let linG = pow(max(color.y, 0.001), 2.2)
            let linB = pow(max(color.z, 0.001), 2.2)
            let boost: Float = 1.68 * (1.0 - 0.45 * t) * color.w
            packedColors.append(linR * boost)
            packedColors.append(linG * boost)
            packedColors.append(linB * boost)
            packedColors.append(color.w)
        }

        let segCount = vCount - 1
        var lineIndices = [UInt32]()
        lineIndices.reserveCapacity(segCount * 2)
        for i in 0..<segCount {
            lineIndices.append(UInt32(i))
            lineIndices.append(UInt32(i + 1))
        }

        let posData = packedPositions.withUnsafeBufferPointer { Data(buffer: $0) }
        let posSource = SCNGeometrySource(
            data: posData,
            semantic: .vertex,
            vectorCount: vCount,
            usesFloatComponents: true,
            componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: 0,
            dataStride: MemoryLayout<Float>.size * 3
        )

        let colData = packedColors.withUnsafeBufferPointer { Data(buffer: $0) }
        let colSource = SCNGeometrySource(
            data: colData,
            semantic: .color,
            vectorCount: vCount,
            usesFloatComponents: true,
            componentsPerVector: 4,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: 0,
            dataStride: MemoryLayout<Float>.size * 4
        )

        let indexData = lineIndices.withUnsafeBufferPointer { Data(buffer: $0) }
        let element = SCNGeometryElement(
            data: indexData,
            primitiveType: .line,
            primitiveCount: segCount,
            bytesPerIndex: MemoryLayout<UInt32>.size
        )

        let geometry = SCNGeometry(sources: [posSource, colSource], elements: [element])
        let material = SCNMaterial()
        material.lightingModel = .constant
        material.diffuse.contents = PlatformColor.white
        material.emission.contents = PlatformColor.black
        material.blendMode = .alpha
        material.writesToDepthBuffer = false
        material.readsFromDepthBuffer = true
        material.isDoubleSided = true
        material.shaderModifiers = [
            .fragment: """
            #pragma transparent
            #pragma body
            _output.color = _output.color;
            """
        ]
        geometry.materials = [material]

        let node = SCNNode(geometry: geometry)
        node.name = name
        node.castsShadow = false
        node.renderingOrder = 18
        return node
    }
}

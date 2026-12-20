//
//  SatelliteVoxelShaders.swift
//  AOSUniverse
//

import Foundation

/// Pure Swift embedded Metal shader modifiers for 1-draw-call 3D voxel satellite rendering.
/// Self-contained in `AOSUniverse` with zero external `.metal` file reads.
internal enum SatelliteVoxelShaders {

    static let geometryModifier = """
    #pragma arguments
    float u_earthRadius;
    float u_deltaTime;
    float u_glyphScale;
    float u_categoryMask;
    float u_bandMask;
    float u_colorMode;
    float u_selectedIndex;
    float u_animTime;
    float u_lightingEnabled;
    float u_earthUmbraEnabled;
    float u_debrisTumbleEnabled;
    float3 u_sunDirection;

    #pragma body
    float3 r0 = _geometry.position.xyz;
    float3 v0 = _geometry.normal.xyz;
    float2 quadUV = _geometry.texcoords[0];

    int templateIdx = int(_geometry.texcoords[1].x + 0.5f);
    int catBandPacked = int(_geometry.texcoords[1].y + 0.5f);
    int catIdx = catBandPacked / 16;
    int bandIdx = catBandPacked - (catIdx * 16);

    uint catBit = uint(_geometry.texcoords[2].x + 0.5f);
    uint bandBits = uint(_geometry.texcoords[2].y + 0.5f);

    float sizeScale = _geometry.texcoords[3].x;
    float phase = _geometry.texcoords[3].y;

    int satIdx = int(_geometry.texcoords[4].x + 0.5f);
    int regimePacked = int(_geometry.texcoords[4].y + 0.5f);
    bool tumbles = (regimePacked >= 8);
    int regimeIdx = regimePacked % 8;

    float safeEarthR = max(u_earthRadius, 0.2f);
    float unitScale = safeEarthR * 0.5f; // 1.0 when R=2.0 (AOSPlanetViewer), 3.1855 when R=6.371 (Regulus)

    bool isSelected = (u_selectedIndex >= 0.0f) && (satIdx == int(u_selectedIndex + 0.5f));
    uint activeCats = uint(u_categoryMask + 0.5f);
    uint activeBands = uint(u_bandMask + 0.5f);

    bool visible = (length(r0) > (safeEarthR * 0.25f));
    if (!isSelected) {
        if ((catBit & activeCats) == 0u) {
            visible = false;
        }
        if (activeBands != 511u && (bandBits & activeBands) == 0u) {
            visible = false;
        }
    }

    if (!visible) {
        _geometry.position.xyz = float3(0.0f);
        _geometry.texcoords[0] = float2(0.0f);
        _geometry.texcoords[1] = float2(0.0f);
        _geometry.texcoords[2] = float2(0.0f);
        _geometry.texcoords[3] = float2(0.0f);
        _geometry.texcoords[4] = float2(0.0f, -1.0f);
        _geometry.texcoords[5] = float2(0.0f);
    } else {
        float3 pos = r0 + v0 * clamp(u_deltaTime, 0.0f, 1.5f);
        float3 camPos = scn_node.inverseModelViewTransform[3].xyz;
        float3 toCam = camPos - pos;
        float rawDist = max(1e-4f, length(toCam));
        float3 viewDirEarth = toCam / rawDist;

        // Orthonormal billboard basis facing the camera ray cleanly
        float3 camUpHint = normalize(scn_node.inverseModelViewTransform[1].xyz);
        float3 billRight = cross(camUpHint, viewDirEarth);
        float brLen = length(billRight);
        if (brLen > 1e-4f) {
            billRight /= brLen;
        } else {
            float3 refAxis = (abs(viewDirEarth.x) < 0.85f) ? float3(1.0f, 0.0f, 0.0f) : float3(0.0f, 1.0f, 0.0f);
            billRight = normalize(cross(refAxis, viewDirEarth));
        }
        float3 billUp = normalize(cross(viewDirEarth, billRight));

        // Strict SO(3) physical 3D LVLH orbital attitude frame (zero affine shear)
        float3 By = normalize(pos);
        float3 refUp = (abs(By.y) < 0.92f) ? float3(0.0f, 1.0f, 0.0f) : float3(1.0f, 0.0f, 0.0f);
        float3 fallbackTan = normalize(cross(refUp, By));
        float3 velDir = (length(v0) > 1e-5f) ? normalize(v0) : fallbackTan;
        float3 Bx = cross(By, velDir);
        float bxLen = length(Bx);
        Bx = (bxLen > 1e-4f) ? (Bx / bxLen) : fallbackTan;
        float3 Bz = normalize(cross(Bx, By));

        if (tumbles && u_debrisTumbleEnabled > 0.5f) {
            float spinT = (u_lightingEnabled > 0.5f) ? u_animTime : 0.0f;
            float a1 = phase + spinT * 0.62f;
            float c1 = cos(a1), s1 = sin(a1);
            float3 nBy = By * c1 + Bz * s1;
            float3 nBz = Bz * c1 - By * s1;

            float a2 = phase * 1.7f + spinT * 0.39f;
            float c2 = cos(a2), s2 = sin(a2);
            float3 oldBx = Bx;
            Bx = normalize(oldBx * c2 + nBz * s2);
            By = normalize(nBy - Bx * dot(nBy, Bx));
            Bz = normalize(cross(Bx, By));
        }

        // World/Earth-local Sun direction & scale-invariant Earth cylinder umbra/terminator shadow
        float3 m0 = scn_node.modelTransform[0].xyz;
        float3 m1 = scn_node.modelTransform[1].xyz;
        float3 m2 = scn_node.modelTransform[2].xyz;
        float3 sunLocal = normalize(float3(dot(m0, u_sunDirection), dot(m1, u_sunDirection), dot(m2, u_sunDirection)));

        float sunVis = 1.0f;
        float earthshine = 0.0f;
        if (u_earthUmbraEnabled > 0.5f) {
            float alongSun = dot(pos, sunLocal);
            float perpAxis = length(pos - sunLocal * alongSun);
            sunVis = (alongSun >= 0.0f) ? 1.0f : smoothstep(safeEarthR * 0.97f, safeEarthR * 1.05f, perpAxis);
            earthshine = clamp(dot(normalize(pos), sunLocal), 0.0f, 1.0f);
        }

        // Scale-invariant C^infinity sub-linear distance scaling
        float normDist = rawDist / unitScale;
        float distOverKnee = normDist / 1.05f;
        float dampedDist = (0.11f + (0.74f * normDist) * pow(1.0f + distOverKnee * distOverKnee, -0.35f)) * unitScale;
        float voxelHalfExtent = dampedDist * u_glyphScale * sizeScale * (isSelected ? 1.55f : 1.0f);
        float quadExtent = isSelected ? 2.45f : 2.08f;
        float2 uvCentered = (quadUV * 2.0f - 1.0f) * quadExtent;

        _geometry.position.xyz = pos + (billRight * uvCentered.x + billUp * uvCentered.y) * voxelHalfExtent;

        float3 R_vox = float3(dot(Bx, billRight),    dot(By, billRight),    dot(Bz, billRight));
        float3 U_vox = float3(dot(Bx, billUp),       dot(By, billUp),       dot(Bz, billUp));
        float3 V_vox = float3(dot(Bx, viewDirEarth), dot(By, viewDirEarth), dot(Bz, viewDirEarth));
        float3 L_vox = normalize(float3(dot(Bx, sunLocal), dot(By, sunLocal), dot(Bz, sunLocal)));

        float camDistVox = clamp(rawDist / max(voxelHalfExtent, 1e-5f), 11.0f, 96.0f);
        float3 planePtVox = uvCentered.x * R_vox + uvCentered.y * U_vox;
        float3 camOriginVox = V_vox * camDistVox;

        float3 srgbBody = float3(0.62f, 0.70f, 0.78f);
        int mode = int(u_colorMode + 0.5f);
        if (mode == 0) {
            if (catIdx == 0)      srgbBody = float3(0.86f, 0.80f, 0.67f);
            else if (catIdx == 1) srgbBody = float3(0.60f, 0.69f, 0.78f);
            else if (catIdx == 2) srgbBody = float3(0.55f, 0.71f, 0.69f);
            else if (catIdx == 3) srgbBody = float3(0.63f, 0.73f, 0.60f);
            else if (catIdx == 4) srgbBody = float3(0.67f, 0.76f, 0.82f);
            else if (catIdx == 5) srgbBody = float3(0.70f, 0.65f, 0.78f);
            else if (catIdx == 6) srgbBody = float3(0.76f, 0.73f, 0.56f);
            else if (catIdx == 7) srgbBody = float3(0.82f, 0.67f, 0.47f);
            else if (catIdx == 8) srgbBody = float3(0.78f, 0.56f, 0.46f);
            else if (catIdx == 9) srgbBody = float3(0.47f, 0.50f, 0.54f);
            else                  srgbBody = float3(0.73f, 0.63f, 0.66f);
        } else if (mode == 1) {
            if (bandIdx == 1 || bandIdx == 2) srgbBody = float3(0.58f, 0.73f, 0.63f);
            else if (bandIdx == 3)            srgbBody = float3(0.71f, 0.74f, 0.56f);
            else if (bandIdx == 4)            srgbBody = float3(0.80f, 0.73f, 0.53f);
            else if (bandIdx == 5)            srgbBody = float3(0.80f, 0.64f, 0.48f);
            else if (bandIdx == 6)            srgbBody = float3(0.77f, 0.56f, 0.54f);
            else if (bandIdx == 7)            srgbBody = float3(0.72f, 0.60f, 0.74f);
            else if (bandIdx == 8)            srgbBody = float3(0.59f, 0.69f, 0.79f);
            else if (bandIdx == 9)            srgbBody = float3(0.62f, 0.63f, 0.78f);
            else                              srgbBody = float3(0.50f, 0.53f, 0.57f);
        } else {
            if (regimeIdx == 0)      srgbBody = float3(0.60f, 0.70f, 0.79f);
            else if (regimeIdx == 1) srgbBody = float3(0.61f, 0.73f, 0.64f);
            else if (regimeIdx == 2) srgbBody = float3(0.82f, 0.69f, 0.49f);
            else                     srgbBody = float3(0.70f, 0.63f, 0.76f);
        }
        float3 linCol = pow(max(srgbBody, float3(0.001f)), float3(2.2f));

        float l1Norm = abs(L_vox.x) + abs(L_vox.y) + abs(L_vox.z) + 1e-6f;
        float2 oct = L_vox.xy / l1Norm;
        if (L_vox.z < 0.0f) {
            oct = (1.0f - abs(oct.yx)) * select(float2(-1.0f), float2(1.0f), oct >= 0.0f);
        }
        float2 oct01 = oct * 0.44f + 0.50f;
        float sunBucket = floor( sunVis * 15.0f + 0.5f ) * 2.0f;
        float earthBucket = floor( earthshine * 15.0f + 0.5f ) * 2.0f;

        bool useCoarse = (!isSelected) && ((voxelHalfExtent / rawDist) < 0.00135f);
        float packedCode = float(templateIdx) + (useCoarse ? 32.0f : 0.0f) + (isSelected ? 64.0f : 0.0f);

        _geometry.texcoords[0] = planePtVox.xy;
        _geometry.texcoords[1] = float2(planePtVox.z, camOriginVox.x);
        _geometry.texcoords[2] = camOriginVox.yz;
        _geometry.texcoords[3] = linCol.rg;
        _geometry.texcoords[4] = float2(linCol.b, packedCode);
        _geometry.texcoords[5] = float2(sunBucket + oct01.x, earthBucket + oct01.y);
    }
    """

    static let fragmentModifier = """
    #pragma arguments
    texture2d<float> u_voxelAtlas;
    float u_fineGridSize;
    float u_hdrBoost;
    float u_shimmerIntensity;
    float u_animTime;
    float u_lightingEnabled;

    #pragma transparent
    #pragma body
    float3 planePtVox = float3(_surface.diffuseTexcoord.x, _surface.diffuseTexcoord.y, _surface.ambientTexcoord.x);
    float3 fwPlane = fwidth(planePtVox);
    float pixSpanBox = max(max(fwPlane.x, fwPlane.y), fwPlane.z);

    float packedCode = _surface.normalTexcoord.y;
    if (packedCode < -0.5f) {
        discard_fragment();
    }

    int codeInt = int(packedCode + 0.5f);
    bool isSelected = (codeInt >= 64);
    if (isSelected) codeInt -= 64;
    bool useCoarse = (codeInt >= 32);
    if (useCoarse) codeInt -= 32;
    int templateIdx = clamp(codeInt, 0, 15);

    int fineN   = clamp(int(u_fineGridSize + 0.5f), 8, 32);
    int coarseN = max(4, fineN / 2);

    if (!isSelected && !useCoarse && fineN >= 32 && pixSpanBox > 0.090f) {
        useCoarse = true;
    }

    int gridN   = useCoarse ? coarseN : fineN;
    float gridF = float(gridN);

    float3 camOriginVox = float3(_surface.ambientTexcoord.y, _surface.specularTexcoord.x, _surface.specularTexcoord.y);
    float3 rayDir = normalize(planePtVox - camOriginVox);
    float3 rayOrigin = planePtVox - rayDir * 3.20f;
    float3 bodyCol = float3(_surface.emissionTexcoord.x, _surface.emissionTexcoord.y, _surface.normalTexcoord.x);

    float2 rawSun = _surface.multiplyTexcoord;
    float sunVis = clamp(floor(rawSun.x * 0.5f) / 15.0f, 0.0f, 1.0f);
    float earthshine = clamp(floor(rawSun.y * 0.5f) / 15.0f, 0.0f, 1.0f);
    float2 oct01 = rawSun - float2(floor(rawSun.x * 0.5f) * 2.0f, floor(rawSun.y * 0.5f) * 2.0f);
    float2 oct = (oct01 - 0.50f) / 0.44f;
    float3 L = float3(oct.x, oct.y, 1.0f - abs(oct.x) - abs(oct.y));
    if (L.z < 0.0f) {
        float2 wrapped = (1.0f - abs(L.yx)) * select(float2(-1.0f), float2(1.0f), L.xy >= 0.0f);
        L.x = wrapped.x;
        L.y = wrapped.y;
    }
    L = normalize(L);
    float3 V = -rayDir;

    float3 safeDir = select(rayDir, copysign(1e-5f, rayDir), abs(rayDir) < 1e-5f);
    float3 invDir = 1.0f / safeDir;
    float3 t0s = (-1.0f - rayOrigin) * invDir;
    float3 t1s = ( 1.0f - rayOrigin) * invDir;
    float3 tmin3 = min(t0s, t1s);
    float3 tmax3 = max(t0s, t1s);
    float tNear = max(max(tmin3.x, tmin3.y), max(tmin3.z, 0.0f));
    float tFar  = min(min(tmax3.x, tmax3.y), tmax3.z);

    uint hitMat = 0u;
    int3 hitCell = int3(0);
    float3 hitNormal = float3(0.0f, 1.0f, 0.0f);
    float hitT = tNear;

    if (tNear < tFar) {
        int maxIter = gridN * 3 - 1;
        uint fineWidth = uint(fineN * fineN);
        uint rowBase = uint(templateIdx * fineN);

        if (tmin3.x >= tmin3.y && tmin3.x >= tmin3.z) {
            hitNormal = float3((rayDir.x >= 0.0f) ? -1.0f : 1.0f, 0.0f, 0.0f);
        } else if (tmin3.y >= tmin3.x && tmin3.y >= tmin3.z) {
            hitNormal = float3(0.0f, (rayDir.y >= 0.0f) ? -1.0f : 1.0f, 0.0f);
        } else {
            hitNormal = float3(0.0f, 0.0f, (rayDir.z >= 0.0f) ? -1.0f : 1.0f);
        }

        float3 startUnit = clamp((rayOrigin + rayDir * (tNear + 1e-4f)) * 0.5f + 0.5f, 0.0001f, 0.9999f);
        int3 cell = clamp(int3(floor(startUnit * gridF)), int3(0), int3(gridN - 1));
        int3 stepDir = select(int3(-1), int3(1), rayDir >= 0.0f);
        float3 deltaT = abs(invDir) * (2.0f / gridF);

        float3 nextVox = float3(cell) + select(float3(0.0f), float3(1.0f), rayDir >= 0.0f);
        float3 nextBox = (nextVox / gridF) * 2.0f - 1.0f;
        float3 sideDist = (nextBox - rayOrigin) * invDir;

        for (int iter = 0; iter < maxIter; ++iter) {
            if (cell.x < 0 || cell.x >= gridN || cell.y < 0 || cell.y >= gridN || cell.z < 0 || cell.z >= gridN) {
                break;
            }
            uint tx = useCoarse
                ? (fineWidth + uint(cell.z * coarseN + cell.x))
                : uint(cell.z * fineN + cell.x);
            uint ty = rowBase + uint(cell.y);
            uint m = uint(u_voxelAtlas.read(uint2(tx, ty), 0).r * 255.0f / 32.0f + 0.5f);
            if (m > 0u) {
                hitMat = m;
                hitCell = cell;
                break;
            }
            if (sideDist.x < sideDist.y) {
                if (sideDist.x < sideDist.z) {
                    hitT = sideDist.x;
                    sideDist.x += deltaT.x;
                    cell.x += stepDir.x;
                    hitNormal = float3(-float(stepDir.x), 0.0f, 0.0f);
                } else {
                    hitT = sideDist.z;
                    sideDist.z += deltaT.z;
                    cell.z += stepDir.z;
                    hitNormal = float3(0.0f, 0.0f, -float(stepDir.z));
                }
            } else {
                if (sideDist.y < sideDist.z) {
                    hitT = sideDist.y;
                    sideDist.y += deltaT.y;
                    cell.y += stepDir.y;
                    hitNormal = float3(0.0f, -float(stepDir.y), 0.0f);
                } else {
                    hitT = sideDist.z;
                    sideDist.z += deltaT.z;
                    cell.z += stepDir.z;
                    hitNormal = float3(0.0f, 0.0f, -float(stepDir.z));
                }
            }
        }
    }

    if (hitMat == 0u) {
        if (isSelected) {
            float radial = length(cross(rayOrigin, rayDir));
            float pulse = 0.5f + 0.5f * sin(u_animTime * 4.5f);
            float ringR = mix(1.82f, 2.06f, pulse);
            float ring = smoothstep(0.11f, 0.02f, abs(radial - ringR));
            if (ring > 0.03f) {
                float3 ringCol = min(mix(bodyCol, float3(1.0f, 0.412f, 0.0f), 0.65f) * u_hdrBoost, float3(1.55f));
                _output.color = float4(ringCol * ring, ring);
            } else {
                discard_fragment();
            }
        } else {
            discard_fragment();
        }
    } else {
        bool litMode = (u_lightingEnabled > 0.5f);
        float h = litMode
            ? fract(sin(dot(float3(hitCell), float3(12.9898f, 78.233f, 37.719f))) * 43758.5453f)
            : 0.5f;
        float3 hitPos = (rayOrigin + rayDir * hitT) * 0.5f + 0.5f;

        float cellPixWidth = pixSpanBox * (0.5f * gridF);
        float cellFade = 1.0f - smoothstep(0.34f, 0.88f, cellPixWidth);
        float3 cellFrac = fract(hitPos * gridF);
        float2 cellUV = (abs(hitNormal.x) > 0.5f) ? cellFrac.yz : ((abs(hitNormal.y) > 0.5f) ? cellFrac.xz : cellFrac.xy);
        float cellEdge = min(min(cellUV.x, 1.0f - cellUV.x), min(cellUV.y, 1.0f - cellUV.y));
        float cellEdgeWidth = clamp(max(0.18f, cellPixWidth * 1.15f), 0.18f, 0.42f);
        float cellGrout = useCoarse ? 0.68f : 0.48f;
        float fineVoxelBevel = mix(1.0f, mix(cellGrout, 1.0f, smoothstep(0.0f, cellEdgeWidth, cellEdge)), cellFade);

        float panelSeam = 1.0f;
        if (!useCoarse && gridN > 8) {
            float panelPixWidth = pixSpanBox * 4.0f;
            float panelFade = 1.0f - smoothstep(0.38f, 0.92f, panelPixWidth);
            float3 macroFrac = fract(hitPos * 8.0f);
            float2 macroUV = (abs(hitNormal.x) > 0.5f) ? macroFrac.yz : ((abs(hitNormal.y) > 0.5f) ? macroFrac.xz : macroFrac.xy);
            float macroEdge = min(min(macroUV.x, 1.0f - macroUV.x), min(macroUV.y, 1.0f - macroUV.y));
            panelSeam = mix(1.0f, mix(0.82f, 1.0f, smoothstep(0.0f, 0.09f, macroEdge)), panelFade);
        }
        float voxelBevel = fineVoxelBevel * panelSeam;

        float3 N = hitNormal;
        float3 albedo = bodyCol;
        float3 specTint = bodyCol;
        float shininess = 20.0f;
        float specStrength = 0.42f;

        if (hitMat == 1u) {
            float3 pvCellLinear = float3(0.068f, 0.138f, 0.295f);
            albedo = litMode ? (pvCellLinear * (0.92f + 0.14f * h)) : pvCellLinear;
            specTint = float3(0.48f, 0.66f, 0.90f);
            shininess = 42.0f;
            specStrength = 0.88f;
        } else if (hitMat == 2u) {
            float3 kaptonLin = float3(0.56f, 0.34f, 0.11f);
            albedo = mix(bodyCol, kaptonLin, 0.44f);
            specTint = mix(bodyCol, float3(0.82f, 0.58f, 0.22f), 0.55f);
            if (litMode) {
                float3 crinkle = (float3(fract(h * 13.7f), fract(h * 29.3f), fract(h * 53.1f)) - 0.5f) * 0.40f;
                N = normalize(N + crinkle);
            }
            shininess = 15.0f;
            specStrength = 0.76f;
        } else if (hitMat == 3u) {
            albedo = bodyCol;
            specTint = mix(bodyCol, float3(0.80f, 0.84f, 0.89f), 0.32f);
            shininess = 11.0f;
            specStrength = 0.34f;
        } else if (hitMat == 4u) {
            float3 dishLinear = float3(0.615f, 0.665f, 0.730f);
            albedo = dishLinear;
            specTint = float3(0.88f, 0.92f, 0.96f);
            shininess = 54.0f;
            specStrength = 0.96f;
        } else if (hitMat == 5u) {
            albedo = float3(0.048f, 0.054f, 0.066f);
            specTint = float3(0.10f, 0.11f, 0.13f);
            shininess = 4.0f;
            specStrength = 0.05f;
        } else {
            albedo = litMode ? (bodyCol * (0.80f + 0.24f * h)) : bodyCol;
            specTint = mix(bodyCol, float3(0.65f, 0.70f, 0.76f), 0.25f);
            shininess = 18.0f;
            specStrength = 0.45f;
        }

        float faceAxisShade = (abs(hitNormal.y) > 0.5f)
            ? ((hitNormal.y > 0.0f) ? 1.00f : 0.76f)
            : ((abs(hitNormal.x) > 0.5f) ? 0.90f : 0.82f);

        float3 litLinear;
        if (!litMode) {
            litLinear = albedo * faceAxisShade * voxelBevel * (u_hdrBoost * 0.80f);
        } else {
            float NdotL = max(dot(N, L), 0.0f);
            float penumbra = sunVis * (1.0f - sunVis) * 4.0f;
            float3 sunTint = mix(float3(1.0f), float3(1.18f, 0.66f, 0.30f), penumbra * 0.65f);

            float3 umbraAmbient = mix(float3(0.36f, 0.40f, 0.52f), float3(0.46f), sunVis);
            float nadirBounce = max(-hitNormal.y, 0.0f) * earthshine * 0.20f;
            float3 diffuseTerm = albedo * (umbraAmbient + nadirBounce * float3(0.45f, 0.78f, 1.0f) + sunVis * NdotL * 0.92f * sunTint);

            float3 H = normalize(L + V);
            float shimmer = pow(max(dot(N, H), 0.0f), shininess) * specStrength * u_shimmerIntensity * sunVis;
            float3 specTerm = specTint * shimmer;

            litLinear = (diffuseTerm + specTerm) * faceAxisShade * voxelBevel * u_hdrBoost;
        }

        litLinear = min(litLinear, float3(1.68f));
        _output.color = float4(litLinear, 1.0f);
    }
    """
}

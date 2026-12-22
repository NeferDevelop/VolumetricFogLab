Shader "Hidden/VolumetricFog/RayMarch"
{
    SubShader
    {
        Tags { "RenderPipeline" = "UniversalPipeline" }
        ZWrite Off
        ZTest Always
        Cull Off

        Pass
        {
            Name "Volumetric Fog"

            HLSLPROGRAM
            #pragma vertex Vert
            #pragma fragment Frag
            #pragma target 4.5

            #include "Packages/com.unity.render-pipelines.universal/ShaderLibrary/Core.hlsl"
            #include "Packages/com.unity.render-pipelines.universal/ShaderLibrary/DeclareDepthTexture.hlsl"

            TEXTURE2D_X(_BlitTexture);

            #define MAX_VOLUMES 8
            // Per-volume data uploaded by VolumetricFogRendererFeature.
            float4x4 _WorldToLocal[MAX_VOLUMES]; // World position/direction to volume-local space.
            float4 _ShapeDensityFade[MAX_VOLUMES]; // x: sphere flag, y: density, z: edge fade.
            float4 _ColorNoise[MAX_VOLUMES]; // rgb: linear fog color, w: main noise amount.
            float4 _NoiseScaleVelocityX[MAX_VOLUMES]; // x/y: noise scales, z/w: velocity x/y.
            float4 _NoiseVelocityYZ[MAX_VOLUMES]; // x: velocity z, y: detail noise amount.
            int _VolumeCount; // Number of valid entries in the per-volume arrays.
            int _RayMarchSteps; // Number of midpoint samples for each volume intersection.
            float _Extinction; // Converts integrated density into transmittance.
            float _Orthographic; // Non-zero when the current camera is orthographic.
            float3 _CameraForwardWS; // Shared ray direction for an orthographic camera.

            struct Attributes
            {
                uint vertexID : SV_VertexID;
                UNITY_VERTEX_INPUT_INSTANCE_ID
            };

            struct Varyings
            {
                float4 positionCS : SV_POSITION;
                float2 uv : TEXCOORD0;
                UNITY_VERTEX_OUTPUT_STEREO
            };

            Varyings Vert(Attributes input)
            {
                Varyings output;
                UNITY_SETUP_INSTANCE_ID(input);
                UNITY_INITIALIZE_VERTEX_OUTPUT_STEREO(output);
                output.positionCS = GetFullScreenTriangleVertexPosition(input.vertexID);
                output.uv = GetFullScreenTriangleTexCoord(input.vertexID);
                return output;
            }

            // Deterministic pseudo-random value for one integer lattice point.
            float Hash31(float3 p)
            {
                p = frac(p * 0.1031);
                p += dot(p, p.yzx + 33.33);
                return frac((p.x + p.y) * p.z);
            }

            // Trilinearly interpolate the eight lattice values around p.
            // The result is remapped from [0, 1] to approximately [-1, 1].
            float ValueNoise(float3 p)
            {
                float3 cell = floor(p);
                float3 f = frac(p);
                f = f * f * (3.0 - 2.0 * f);

                float a = Hash31(cell);
                float b = Hash31(cell + float3(1, 0, 0));
                float c = Hash31(cell + float3(0, 1, 0));
                float d = Hash31(cell + float3(1, 1, 0));
                float e = Hash31(cell + float3(0, 0, 1));
                float f1 = Hash31(cell + float3(1, 0, 1));
                float g = Hash31(cell + float3(0, 1, 1));
                float h = Hash31(cell + float3(1, 1, 1));

                return lerp(lerp(lerp(a, b, f.x), lerp(c, d, f.x), f.y),
                            lerp(lerp(e, f1, f.x), lerp(g, h, f.x), f.y), f.z) * 2.0 - 1.0;
            }

            // TODO: Return the entry and exit distances where the world-space ray
            // intersects the selected unit box or unit sphere in volume-local space.
            bool IntersectVolume(float3 ro, float3 rd, int index, out float tEnter, out float tExit)
            {
                float3 localOrigin = mul(_WorldToLocal[index], float4(ro, 1.0)).xyz;
                float3 localDirection = mul((float3x3)_WorldToLocal[index], rd);

                // Sphere
                if (_ShapeDensityFade[index].x > 0.5)
                {
                    float a = dot(localDirection, localDirection);
                    float b = dot(localOrigin, localDirection);
                    float c = dot(localOrigin, localOrigin) - 0.25;

                    float discriminant = b * b - a * c;

                    if (discriminant < 0.0 || a < 1e-8)
                        return false;

                    float root = sqrt(discriminant);

                    tEnter = (-b - root) / a;
                    tExit = (-b + root) / a;

                    return tExit >= 0.0;
                }

                // Box
                float tMin = -1e20;
                float tMax = 1e20;

                if (abs(localDirection.x) < 1e-6)
                {
                    if (abs(localOrigin.x) > 0.5)
                        return false;
                }
                else
                {
                    float t1 = (-0.5 - localOrigin.x) / localDirection.x;
                    float t2 = ( 0.5 - localOrigin.x) / localDirection.x;

                    tMin = max(tMin, min(t1, t2));
                    tMax = min(tMax, max(t1, t2));
                }

                if (abs(localDirection.y) < 1e-6)
                {
                    if (abs(localOrigin.y) > 0.5)
                        return false;
                }
                else
                {
                    float t1 = (-0.5 - localOrigin.y) / localDirection.y;
                    float t2 = ( 0.5 - localOrigin.y) / localDirection.y;

                    tMin = max(tMin, min(t1, t2));
                    tMax = min(tMax, max(t1, t2));
                }

                if (abs(localDirection.z) < 1e-6)
                {
                    if (abs(localOrigin.z) > 0.5)
                        return false;
                }
                else
                {
                    float t1 = (-0.5 - localOrigin.z) / localDirection.z;
                    float t2 = ( 0.5 - localOrigin.z) / localDirection.z;

                    tMin = max(tMin, min(t1, t2));
                    tMax = min(tMax, max(t1, t2));
                }

                tEnter = tMin;
                tExit = tMax;

                return tMax >= tMin && tMax >= 0.0;
            }

            // TODO: Return a smooth multiplier from 0 to 1 near the selected volume
            // boundary. localPosition is in volume-local space, isSphere selects the
            // primitive, and width is the edge fade distance.
            float BoundaryFade(float3 localPosition, float isSphere, float width)
            {
                if (width <= 0.0)
                    return 1.0;

                float distanceToEdge;

                if (isSphere > 0.5)
                {
                    distanceToEdge = 0.5 - length(localPosition);
                }
                else
                {
                    float3 edgeDistance = 0.5 - abs(localPosition);
                    distanceToEdge = min(edgeDistance.x, min(edgeDistance.y, edgeDistance.z));
                }

                return smoothstep(0.0, width, distanceToEdge);
            }

            float4 Frag(Varyings input) : SV_Target
            {
                // Restore the stereo eye index before reading camera textures.
                UNITY_SETUP_STEREO_EYE_INDEX_POST_VERTEX(input);
                float2 uv = UnityStereoTransformScreenSpaceTex(input.uv);
                float4 sceneColor = SAMPLE_TEXTURE2D_X(_BlitTexture, sampler_LinearClamp, uv);

                // Depth reconstructs the first visible surface and limits the ray length.
                float rawDepth = SampleSceneDepth(uv);
                float3 scenePosition = ComputeWorldSpacePosition(uv, rawDepth, UNITY_MATRIX_I_VP);
                float3 cameraPosition = GetCameraPositionWS();
                float3 rayVector = scenePosition - cameraPosition;
                float rayLength = length(rayVector);
                if (rayLength <= 1e-4 || _VolumeCount <= 0)
                    return sceneColor;

                float3 rayDirection = rayVector / rayLength;
                if (_Orthographic > 0.5)
                {
                    rayDirection = normalize(_CameraForwardWS);
                    float3 rayOrigin = scenePosition - rayDirection * dot(rayVector, rayDirection);
                    cameraPosition = rayOrigin;
                    rayLength = max(dot(scenePosition - rayOrigin, rayDirection), 0.0);
                }

                float tau = 0.0;
                float3 weightedColor = 0.0;

                int steps = max(_RayMarchSteps, 1);

                for (int index = 0; index < _VolumeCount; index++)
                {
                    float tEnter;
                    float tExit;

                    if (!IntersectVolume(cameraPosition, rayDirection, index, tEnter, tExit))
                        continue;

                    tEnter = max(tEnter, 0.0);
                    tExit = min(tExit, rayLength);

                    if (tExit <= tEnter)
                        continue;

                    float4 shapeData = _ShapeDensityFade[index];
                    float4 colorData = _ColorNoise[index];
                    float4 scaleData = _NoiseScaleVelocityX[index];
                    float4 velocityData = _NoiseVelocityYZ[index];

                    if (shapeData.y <= 0.0)
                        continue;

                    float3 velocity = float3(scaleData.z, scaleData.w, velocityData.x);
                    float stepSize = (tExit - tEnter) / steps;

                    for (int i = 0; i < steps; i++)
                    {
                        float t = tEnter + (i + 0.5) * stepSize;

                        float3 worldPosition = cameraPosition + rayDirection * t;

                        float3 localPosition =
                            mul(_WorldToLocal[index], float4(worldPosition, 1.0)).xyz;

                        float edge = BoundaryFade(
                            localPosition,
                            shapeData.x,
                            shapeData.z
                        );

                        float3 noisePosition = worldPosition - velocity * _Time.y;

                        float mainNoise = ValueNoise(noisePosition * scaleData.x);
                        float detailNoise = ValueNoise(noisePosition * scaleData.y);

                        float noiseFactor = saturate(
                            1.0 +
                            colorData.w * mainNoise +
                            velocityData.y * detailNoise
                        );

                        float density = shapeData.y * edge * noiseFactor;
                        float deltaTau = density * stepSize;

                        tau += deltaTau;
                        weightedColor += colorData.rgb * deltaTau;
                    }
                }

                if (tau <= 0.0)
                    return sceneColor;

                float3 fogColor = weightedColor / tau;

                float transmittance = exp(-_Extinction * tau);

                float3 result = lerp(
                    sceneColor.rgb,
                    fogColor,
                    1.0 - transmittance
                );

                return float4(result, sceneColor.a);
            }
            ENDHLSL
        }
    }
}

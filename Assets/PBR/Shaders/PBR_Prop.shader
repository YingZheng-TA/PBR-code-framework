Shader "PBR/Shaders/PBR_Prop"
{
    Properties
    {
        _BaseMap      ("基础色贴图", 2D)   = "white" {}
        _BaseColor    ("基础色", Color)   = (1.0, 1.0, 1.0, 1.0)
        _MetallicMap  ("金属度贴图", 2D)   = "black" {}
        _RoughnessMap ("粗糙度贴图", 2D)   = "gray" {}
        _NormalMap    ("法线贴图", 2D)     = "bump" {}
        _OcclusionMap ("环境遮蔽贴图", 2D)  = "white" {}
        _OcclusionInt ("AO强度", Range(0.0, 1.0)) = 0.5 
    }
    SubShader
    {
        Tags { "RenderType"="Opaque" }
        LOD 300

        Pass
        {
            HLSLPROGRAM
            #pragma vertex vert
            #pragma fragment frag
            #pragma multi_compile _ADDITIONAL_LIGHTS
            #include "Packages/com.unity.render-pipelines.universal/ShaderLibrary/Core.hlsl"
			#include "Packages/com.unity.render-pipelines.universal/ShaderLibrary/Lighting.hlsl"
            
            TEXTURE2D(_BaseMap);       SAMPLER(sampler_BaseMap);
            TEXTURE2D(_MetallicMap);   SAMPLER(sampler_MetallicMap);
            TEXTURE2D(_RoughnessMap);  SAMPLER(sampler_RoughnessMap);
            TEXTURE2D(_NormalMap);     SAMPLER(sampler_NormalMap);
            TEXTURE2D(_OcclusionMap);  SAMPLER(sampler_OcclusionMap);
            
            CBUFFER_START(UnityPerMaterial)
            half4 _BaseColor;
            half  _OcclusionInt;
            CBUFFER_END
            
            struct Attributes
            {
                float4 vertex    : POSITION;
                float3 normalOS  : NORMAL;
                float4 tangentOS : TANGENT;
                float2 uv        : TEXCOORD0;
                UNITY_VERTEX_INPUT_INSTANCE_ID
            };

            struct Varyings
            {
                float4 positionCS  : SV_POSITION;
                float3 normalWS    : TEXCOORD0;
                float4 tangentWS   : TEXCOORD1;
                float2 uv          : TEXCOORD2;
                float3 positionWS  : TEXCOORD3;
                float4 shadowCoord : TEXCOORD4;
                UNITY_VERTEX_INPUT_INSTANCE_ID
            };

            Varyings vert(Attributes v)
            {
                Varyings o;
                o.positionCS  = TransformObjectToHClip(v.vertex.xyz);
                o.normalWS    = TransformObjectToWorldNormal(v.normalOS);
                float3 tDirWS = TransformObjectToWorldDir(v.tangentOS.xyz);
                o.tangentWS   = float4(tDirWS, v.tangentOS.w);
                o.uv          = v.uv;
                o.positionWS  = TransformObjectToWorld(v.vertex.xyz);
                o.shadowCoord = TransformWorldToShadowCoord(o.positionWS);
                return o;
            }

            //MikkTSpace算法 构建TBN矩阵
            //移动平台hlaf3, 其他平台float3
            float3x3 CreatTangentToWorld(float3 normal, float3 tangent, float flipSign)
            {
                //对于奇负缩放，要翻转正负号
                float sgn = flipSign * GetOddNegativeScale();
                float3 biTangent = cross(normal, tangent) * sgn;
                
                return float3x3(tangent, biTangent, normal);
            }            
            
            //MikkTSpace算法 切线空间转法线空间 
            float3x3 BuildTangenToWorld(float4 tangentWS, float3 normalWS)
            {
                //切线一定不能归一化
                float3 unNormalizeNormalWS = normalWS;
                float  renormFactor = 1.0 / max(0.0001, length(unNormalizeNormalWS));
                //构建TBN矩阵的量必须非归一化
                float3x3 tangeneToWorld = CreatTangentToWorld(unNormalizeNormalWS, tangentWS.xyz, tangentWS.w > 0 ? 1.0 : -1.0);
                //基于表面梯度的公式需要单位长度的法线
                //可以同时缩放三个分量
                //只缩放法线会打破该算法要求
                tangeneToWorld[0] = tangeneToWorld[0] * renormFactor;
                tangeneToWorld[1] = tangeneToWorld[1] * renormFactor;
                tangeneToWorld[2] = tangeneToWorld[2] * renormFactor;
                
                return tangeneToWorld;
            }            
            
            float D_GGX_Func(float a2, float NoH)
            {
                //按照 PBR的 D_GGX公式：
                //d = pow(NoH, 2.0) * (a2 - 1.0) + 1.0
                //优化算法后:
                //d = ( NoH * a2 - NoH ) * NoH + 1.0
                //用乘法代替次幂
                float d = ( NoH * a2 - NoH ) * NoH + 1.0;
                return a2 / (PI * d * d);
            }
            
            float V_SmithGGX(float NoL, float NoV, float a)
            {
                //移动端，性能优化好
                //float k = ((a + 1.0) * (a + 1.0)) / 8.0;
                //float V_SmithL = (NoL * (1.0 - k) + k);
                //float V_SmithV = (NoV * (1.0 - k) + k);
                //return rcp(V_SmithL * V_SmithV * 4.0);
                //高精确度
	            float Vis_SmithV = NoL * ( NoV * ( 1 - a ) + a );
	            float Vis_SmithL = NoV * ( NoL * ( 1 - a ) + a );
	            return 0.5 * rcp( Vis_SmithV + Vis_SmithL );
            }
            
            float3 F_Schlick_Func(float3 F0, float VoH)
            {
                float Fc = pow(1.0 - VoH, 5.0);
                return F0 + (1.0 - F0) * Fc;
            }
            
            float3 StandardBRDF(float3 DiffuseColor, float3 SpecularColor, float Roughness, float NoL, float NoV, float NoH, float VoH, float3 LightColor, float Shadow)
            {
                //辐射率
                float3 Radiance = NoL * LightColor * Shadow;
                //直接光漫反射
                float3 DiffuseLighting = (DiffuseColor / PI) * Radiance;
                //直接光镜面反射
                float a = Roughness * Roughness;
                float a2 = a * a;
                float  D = D_GGX_Func(a2, NoH);
                float  V = V_SmithGGX(NoL, NoV, a);
                float3  F = F_Schlick(SpecularColor, VoH);
                float3 SpecularLighting = D * V * F * Radiance;
                float3 DirectLighting = DiffuseLighting + SpecularLighting;    
                //返回直接光
                return DirectLighting;
            }
            
            //BRDF积分
            float3 EnvBRDF(float3 SpecularColor, float Roughness, float NoV)
            {
	            const float4 c0 = { -1, -0.0275, -0.572, 0.022 };
	            const float4 c1 = { 1, 0.0425, 1.04, -0.04 };
	            float4 r = Roughness * c0 + c1;
	            float a004 = min( r.x * r.x, exp2( -9.28 * NoV ) ) * r.x + r.y;
	            float2 ab = float2( -1.04, 1.04 ) * a004 + r.zw;

	            ab.y *= saturate( 50.0 * SpecularColor.g );

	            return SpecularColor * ab.x + ab.y;                
            }
            
            //考虑粗糙度的AO
            float GetSpecularOcclusion(float NoV, float RoughnessSq, float AO)
            {
                return saturate( pow( NoV + AO, RoughnessSq ) - 1 + AO );
            }
            
            //常数AO
            float3 BounceAO(float3 BaseColor, float AO)
            {
	            float3 a =  2.0404 * BaseColor - 0.3324;
	            float3 b = -4.7951 * BaseColor + 0.6417;
	            float3 c =  2.7552 * BaseColor + 0.6903;   
                return max(AO, ((AO * a + b) * AO + c) * AO);
            }
            
            float3 AmbientLighting(float3 V, float3 N, float3 DiffuseColor, float3 SpecularColor, float Occlusion, float3 WorldPos, float Roughness)
            {
                float NoV = saturate(abs(dot(N, V) + 1e-5));
                //漫反射IBL(漫反射颜色*SH)
                float3 RadianceSH = SampleSH(N);
                float3 DiffuseAO = BounceAO(DiffuseColor, Occlusion);
                float3 AmbientDiffuse = DiffuseColor * RadianceSH * DiffuseAO;
                //镜面IBL(光照积分*BRDF积分)
                float3 R = reflect(-V, N);
                float3 SpecularLD = GlossyEnvironmentReflection(R, WorldPos, Roughness, Occlusion);
                float3 SpecularLUT = EnvBRDF(SpecularColor, Roughness, NoV);
                float  SpecularOcclusion = GetSpecularOcclusion(NoV, Roughness*Roughness, Occlusion);
                float3 SpecularAO = BounceAO(SpecularColor, SpecularOcclusion);
                float3 AmbientSpecular = SpecularLD * SpecularLUT * SpecularAO;
                
                half3 AmbientLight = AmbientDiffuse + AmbientSpecular;
                return AmbientLight;
            }
            
            float4 frag(Varyings i) : SV_Target
            {
                //向量准备
                Light    mainLight = GetMainLight(i.shadowCoord);
                float3   nDirTS    = UnpackNormal(SAMPLE_TEXTURE2D(_NormalMap, sampler_NormalMap, i.uv));
                float3x3 TBN       = BuildTangenToWorld(i.tangentWS, i.normalWS);
                float3   nDirWS    = normalize(mul(nDirTS, TBN));
                float3   lDirWS    = mainLight.direction;
                float3   vDirWS    = normalize(_WorldSpaceCameraPos - i.positionWS);
                float3   hDirWS    = normalize(lDirWS + vDirWS);
                half     shadow    = mainLight.shadowAttenuation;
                half3    mainLightColor = mainLight.color;
                //准备中间量
                half nDotl = saturate(dot(nDirWS, lDirWS));
                half nDotv = saturate(dot(nDirWS, vDirWS));
                half nDoth = saturate(dot(nDirWS, hDirWS));
                half vDoth = saturate(dot(vDirWS, hDirWS));
                //纹理采样
                half4 var_BaseMap      = SAMPLE_TEXTURE2D(_BaseMap, sampler_BaseMap, i.uv);
                half  var_MetallicMap  = SAMPLE_TEXTURE2D(_MetallicMap, sampler_MetallicMap, i.uv).r;
                half  var_RoughnessMap = SAMPLE_TEXTURE2D(_RoughnessMap, sampler_RoughnessMap, i.uv).r;
                half  var_OcclusionMap = SAMPLE_TEXTURE2D(_OcclusionMap, sampler_OcclusionMap, i.uv).r;
                //提取信息
                half3 baseColor = var_BaseMap.rgb * _BaseColor;
                half  metallic  = saturate(var_MetallicMap);
                half  roughness = saturate(var_RoughnessMap);
                half  occlusion = saturate(var_OcclusionMap);
                occlusion = lerp(1.0,occlusion,_OcclusionInt);
                half3 diffuseColor  = lerp(baseColor, half3(0.0, 0.0, 0.0), metallic);
                half3 specularColor = lerp(half3(0.04, 0.04, 0.04),baseColor,  metallic);
                //光照计算
                //直接光
                    //主光
                    half3 directLighting = StandardBRDF(diffuseColor, specularColor, roughness, nDotl, nDotv, nDoth, vDoth, mainLightColor, shadow);
                    //其他光源
                    #ifdef _ADDITIONAL_LIGHTS
                    int additionalLightsCount = GetAdditionalLightsCount();
                    for (int j = 0; j < additionalLightsCount; j++)
                    {
                        Light additionalLight = GetAdditionalLight(j, i.positionWS);
                        half nDotl_add = saturate(dot(nDirWS, additionalLight.direction));
                        float3 hDirAdd = normalize(nDotl_add + vDirWS);
                        half nDoth_add = saturate(dot(nDirWS, hDirAdd));
                        half vDoth_add = saturate(dot(vDirWS, hDirAdd));
                        half additionalLightColor  = additionalLight.color * additionalLight.distanceAttenuation;
                        half additionalLightShadow = additionalLight.shadowAttenuation;
                        half3 additionalLighting = StandardBRDF(diffuseColor, specularColor, roughness, nDotl_add, nDotv, nDoth_add, vDoth_add, additionalLightColor, additionalLightShadow);
                        directLighting += additionalLighting;
                    }
                    #endif
                //间接光
                half3 ambientLighting = AmbientLighting(vDirWS, nDirWS, diffuseColor, specularColor, occlusion, i.positionWS, roughness);
                //最终混合
                half4 color = half4(directLighting + ambientLighting, 1.0);
                //返回值
                return color;
            }
            ENDHLSL
        }

        //投影Pass
       Pass
        {
            Name "ShadowCaster"
            Tags{"LightMode" = "ShadowCaster"}

            ZWrite On
            ColorMask 0
            Cull[_Cull]

            HLSLPROGRAM

            #pragma multi_compile_vertex _ _CASTING_PUNCTUAL_LIGHT_SHADOW

            #pragma vertex ShadowPassVertex
            #pragma fragment ShadowPassFragment

            #include "Packages/com.unity.render-pipelines.universal/Shaders/LitInput.hlsl"
            #include "Packages/com.unity.render-pipelines.universal/Shaders/ShadowCasterPass.hlsl"
            ENDHLSL
        }
    }
}

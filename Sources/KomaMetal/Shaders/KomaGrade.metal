#include "KomaCommon.metal"

inline float sample_curve_row(texture2d<float, access::read> curveTex, float x, uint row) {
    uint size = curveTex.get_width();
    float pos = clamp(x, 0.0f, 1.0f) * float(size - 1u);
    uint idx0 = uint(floor(pos));
    uint idx1 = min(idx0 + 1u, size - 1u);
    float frac = pos - float(idx0);
    float v0 = curveTex.read(uint2(idx0, row)).r;
    float v1 = curveTex.read(uint2(idx1, row)).r;
    return mix(v0, v1, frac);
}

/// Pass 1: Fused Stages 1–5 on rgba16Float Extended Linear Display P3.
///   Stage 1: White Balance & Fujifilm 2D R/B Shift
///   Stage 2: Exposure & Basic Tone (Highlights/Shadows/Whites/Blacks/Contrast)
///   Stage 3: Film Simulation 3D .cube LUT (exact tetrahedral interpolation)
///   Stage 4: Fujifilm Color Chrome + skin-protected Vibrance + Saturation
///   Stage 5a: Tone Curve (per-channel R/G/B + Master monotonic Hermite spline LUT)
///   Stage 5b: 8-Band HSL Color Mixer
kernel void koma_grade_kernel(
    texture2d<float, access::read>  srcTex    [[texture(0)]],
    texture2d<float, access::write> dstTex    [[texture(1)]],
    texture3d<float, access::read>  lutTex    [[texture(2)]],
    texture2d<float, access::read>  curveTex  [[texture(3)]],
    constant GradeUniforms&         u         [[buffer(0)]],
    uint2                           gid       [[thread_position_in_grid]]
) {
    if (gid.x >= dstTex.get_width() || gid.y >= dstTex.get_height()) {
        return;
    }

    float4 px = srcTex.read(gid);
    float3 rgb = px.rgb;

    // -------------------------------------------------------------------------
    // Stage 1: White Balance & Fuji 2D WB Shift (linear Display P3)
    // -------------------------------------------------------------------------
    if (u.wbGains.w > 0.5f) {
        rgb *= u.wbGains.xyz;
    }

    // -------------------------------------------------------------------------
    // Stage 2: Exposure & Light / Tone (preserves > 1.0 linear highlight headroom)
    // -------------------------------------------------------------------------
    if (u.hasExposure != 0u) {
        rgb *= u.exposureMult;
    }

    if (u.hasTone != 0u) {
        float luma = max(compute_luminance_p3(rgb), 0.0f);
        float p = linear_to_srgb_scalar(min(luma, 4.0f));
        float p_clamped = clamp(p, 0.0f, 1.0f);
        float delta = 0.0f;

        if (abs(u.shadows) > 1e-7f) {
            float w_shad = safe_pow(clamp(1.0f - p_clamped, 0.0f, 1.0f), 2.2f)
                         * (1.0f - exp(-p_clamped * 12.0f));
            delta += u.shadows * w_shad;
        }
        if (abs(u.highlights) > 1e-7f) {
            float w_high = safe_pow(clamp(p, 0.0f, 1.8f), 1.8f) * p_clamped;
            delta += u.highlights * w_high;
        }
        if (abs(u.blacks) > 1e-7f) {
            float w_blk = safe_pow(clamp(1.0f - p_clamped, 0.0f, 1.0f), 3.0f);
            delta += u.blacks * w_blk;
        }
        if (abs(u.whites) > 1e-7f) {
            float w_wht = safe_pow(p_clamped, 2.5f);
            delta += u.whites * w_wht;
        }

        float p_new = max(p + delta, 0.0f);

        if (abs(u.contrast) > 1e-7f) {
            const float pivot = 0.46f;
            float c = u.contrast;
            float centered = p_new - pivot;
            float strength = (c >= 0.0f) ? (1.0f + c * 0.75f) : (1.0f / (1.0f - c * 0.75f));
            float cs = centered / 0.55f;
            float taper = clamp(1.0f - 0.35f * cs * cs, 0.35f, 1.0f);
            p_new = max(pivot + centered * (1.0f + (strength - 1.0f) * taper), 0.0f);
        }

        float luma_new = srgb_to_linear_scalar(p_new);
        float ratio = (luma > 1e-6f) ? (luma_new / max(luma, 1e-6f)) : 1.0f;
        float black_lift = (luma <= 1e-6f) ? luma_new : 0.0f;
        rgb = max(rgb * ratio + float3(black_lift), float3(0.0f));
    }

    // -------------------------------------------------------------------------
    // Stage 3: Film Simulation 3D .cube LUT (tetrahedral interpolation)
    // Supports standard sRGB LUTs (0) and official Fujifilm F-Log (1), F-Log2 (2), F-Log2C (3).
    // -------------------------------------------------------------------------
    if (u.hasLUT != 0u && u.lutDomainMin.w > 1e-6f) {
        float alpha = clamp(u.lutDomainMin.w, 0.0f, 1.0f);
        if (u.lutInputSpace == 0u) {
            float3 lin_srgb = linear_p3_to_linear_srgb(rgb);
            float3 excess = max(lin_srgb - float3(1.0f), float3(0.0f));
            float3 base_lin = clamp(lin_srgb, float3(0.0f), float3(1.0f));
            float3 enc_srgb = linear_to_srgb_vec3(base_lin);

            float3 lut_out = sample_lut_tetrahedral(
                lutTex,
                enc_srgb,
                u.lutDomainMin.xyz,
                u.lutDomainMax.xyz,
                uint(u.lutDomainMax.w)
            );

            float3 graded_enc = mix(enc_srgb, lut_out, alpha);
            float3 graded_lin_srgb = srgb_to_linear_vec3(clamp(graded_enc, float3(0.0f), float3(1.0f))) + excess;
            rgb = max(linear_srgb_to_linear_p3(graded_lin_srgb), float3(0.0f));
        } else {
            // Feed full linear scene light (including > 1.0 RAW highlight headroom) into Fujifilm Log OETF.
            float3 lin_gamut;
            float3 log_in;
            if (u.lutInputSpace == 1u) {
                lin_gamut = max(linear_p3_to_linear_fgamut(rgb), float3(0.0f));
                log_in = linear_to_flog_vec3(lin_gamut);
            } else if (u.lutInputSpace == 2u) {
                lin_gamut = max(linear_p3_to_linear_fgamut(rgb), float3(0.0f));
                log_in = linear_to_flog2_vec3(lin_gamut);
            } else {
                lin_gamut = max(linear_p3_to_linear_fgamut_c(rgb), float3(0.0f));
                log_in = linear_to_flog2_vec3(lin_gamut);
            }

            float3 lut_out_rec709 = sample_lut_tetrahedral(
                lutTex,
                log_in,
                u.lutDomainMin.xyz,
                u.lutDomainMax.xyz,
                uint(u.lutDomainMax.w)
            );

            float3 graded_lin_srgb = srgb_to_linear_vec3(clamp(lut_out_rec709, float3(0.0f), float3(1.0f)));
            float3 graded_lin_p3 = max(linear_srgb_to_linear_p3(graded_lin_srgb), float3(0.0f));
            rgb = mix(rgb, graded_lin_p3, alpha);
        }
    }

    // -------------------------------------------------------------------------
    // Stage 4: Fujifilm Color Chrome + Skin-Protected Vibrance + Saturation
    // -------------------------------------------------------------------------
    if (u.hasColorStage != 0u) {
        float3 excess = max(rgb - float3(1.0f), float3(0.0f));
        float3 enc = linear_to_srgb_vec3(clamp(rgb, float3(0.0f), float3(1.0f)));

        float luma = dot(enc, kDisplayP3LumaApprox);
        float c_max = max(enc.r, max(enc.g, enc.b));
        float c_min = min(enc.r, min(enc.g, enc.b));
        float sat = (c_max > 1e-5f) ? ((c_max - c_min) / max(c_max, 1e-5f)) : 0.0f;

        if (u.colorChromeAmt > 0.0f) {
            float sat_mask = safe_pow(clamp((sat - 0.30f) / 0.70f, 0.0f, 1.0f), 1.4f);
            float mid_mask = clamp(luma * 2.5f, 0.0f, 1.0f);
            float weight = sat_mask * mid_mask;
            float darken = 1.0f - u.colorChromeAmt * 0.55f * weight;
            float chroma_boost = 1.0f + u.colorChromeAmt * 0.30f * weight;
            enc = clamp(
                float3(luma * darken) + (enc - float3(luma)) * (darken * chroma_boost),
                float3(0.0f),
                float3(1.0f)
            );
            luma = dot(enc, kDisplayP3LumaApprox);
            c_max = max(enc.r, max(enc.g, enc.b));
            c_min = min(enc.r, min(enc.g, enc.b));
            sat = (c_max > 1e-5f) ? ((c_max - c_min) / max(c_max, 1e-5f)) : 0.0f;
        }

        if (abs(u.vibrance) > 1e-6f) {
            float skin_mask = clamp((enc.r - enc.g) * 3.0f, 0.0f, 1.0f)
                            * clamp((enc.g - enc.b) * 3.0f, 0.0f, 1.0f);
            float skin_protect = 1.0f - 0.55f * skin_mask;
            float low_sat_weight = (1.0f - sat) * skin_protect;
            float vib_scale = 1.0f + u.vibrance * 0.95f * low_sat_weight;
            enc = float3(luma) + (enc - float3(luma)) * vib_scale;
        }

        if (abs(u.saturation) > 1e-6f) {
            float sat_scale = 1.0f + u.saturation;
            enc = float3(luma) + (enc - float3(luma)) * sat_scale;
        }

        rgb = srgb_to_linear_vec3(clamp(enc, float3(0.0f), float3(1.0f))) + excess;
    }

    // -------------------------------------------------------------------------
    // Stage 5a: Tone Curve (per-channel R/G/B first, then Master)
    // -------------------------------------------------------------------------
    if (u.hasToneCurve != 0u) {
        float3 excess = max(rgb - float3(1.0f), float3(0.0f));
        float3 enc = linear_to_srgb_vec3(clamp(rgb, float3(0.0f), float3(1.0f)));

        if ((u.toneCurveFlags & 1u) != 0u) {
            enc.r = sample_curve_row(curveTex, enc.r, 0u);
        }
        if ((u.toneCurveFlags & 2u) != 0u) {
            enc.g = sample_curve_row(curveTex, enc.g, 1u);
        }
        if ((u.toneCurveFlags & 4u) != 0u) {
            enc.b = sample_curve_row(curveTex, enc.b, 2u);
        }
        if ((u.toneCurveFlags & 8u) != 0u) {
            enc.r = sample_curve_row(curveTex, enc.r, 3u);
            enc.g = sample_curve_row(curveTex, enc.g, 3u);
            enc.b = sample_curve_row(curveTex, enc.b, 3u);
        }

        rgb = srgb_to_linear_vec3(clamp(enc, float3(0.0f), float3(1.0f))) + excess;
    }

    // -------------------------------------------------------------------------
    // Stage 5b: 8-Band HSL Color Mixer
    // -------------------------------------------------------------------------
    if (u.hasHSL != 0u) {
        float3 excess = max(rgb - float3(1.0f), float3(0.0f));
        float3 enc = linear_to_srgb_vec3(clamp(rgb, float3(0.0f), float3(1.0f)));

        float3 hls = rgb_to_hls(enc);
        float hue = hls.x;
        float light = hls.y;
        float sat = hls.z;

        float sat_gate = clamp(sat / 0.08f, 0.0f, 1.0f);
        float d_hue = 0.0f;
        float d_sat = 0.0f;
        float d_lum = 0.0f;

        for (int i = 0; i < 8; ++i) {
            if (u.hslBands[i].active == 0u) {
                continue;
            }
            float raw = hue - kHSLBandCenters[i] + 180.0f;
            float wrapped = raw - 360.0f * floor(raw / 360.0f);
            float ang_diff = abs(wrapped - 180.0f);
            float norm_d = clamp(ang_diff / kHSLBandWidths[i], 0.0f, 1.0f);
            float c = cos(norm_d * (M_PI_F * 0.5f));
            float weight = c * c * sat_gate;

            d_hue += weight * u.hslBands[i].hue;
            d_sat += weight * u.hslBands[i].saturation;
            d_lum += weight * u.hslBands[i].luminance;
        }

        float hue_out = (hue + d_hue) - 360.0f * floor((hue + d_hue) / 360.0f);
        float lum_taper = 4.0f * light * (1.0f - light);
        float light_out = clamp(light + d_lum * (0.35f + 0.65f * lum_taper), 0.0f, 1.0f);
        float sat_out = clamp(sat * max(1.0f + d_sat, 0.0f), 0.0f, 1.0f);

        float3 rgb_out = hls_to_rgb(float3(hue_out, light_out, sat_out));
        rgb = srgb_to_linear_vec3(clamp(rgb_out, float3(0.0f), float3(1.0f))) + excess;
    }

    dstTex.write(float4(rgb, px.a), gid);
}

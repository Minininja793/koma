#include "KomaCommon.metal"

// MARK: - Pass 2: Clarity (1/4-res Edge-Aware Bilateral) & X-Trans-Safe Luminance Sharpening

/// Downsample perceptual Display P3 luminance from full-res linear P3 texture to 1/4-res r16Float.
kernel void koma_detail_downsample_luma(
    texture2d<float, access::read>  srcTex      [[texture(0)]],
    texture2d<float, access::write> smallLuma   [[texture(1)]],
    uint2                           gid         [[thread_position_in_grid]]
) {
    uint dstW = smallLuma.get_width();
    uint dstH = smallLuma.get_height();
    if (gid.x >= dstW || gid.y >= dstH) {
        return;
    }

    uint srcW = srcTex.get_width();
    uint srcH = srcTex.get_height();

    float scaleX = float(srcW) / float(dstW);
    float scaleY = float(srcH) / float(dstH);

    uint x0 = min(uint(floor(float(gid.x) * scaleX)), srcW - 1u);
    uint y0 = min(uint(floor(float(gid.y) * scaleY)), srcH - 1u);
    uint x1 = min(max(x0 + 1u, uint(ceil(float(gid.x + 1u) * scaleX))), srcW);
    uint y1 = min(max(y0 + 1u, uint(ceil(float(gid.y + 1u) * scaleY))), srcH);

    float sum = 0.0f;
    float count = 0.0f;
    for (uint y = y0; y < y1; ++y) {
        for (uint x = x0; x < x1; ++x) {
            float3 rgb = srcTex.read(uint2(x, y)).rgb;
            float3 enc = linear_to_srgb_vec3(clamp(rgb, float3(0.0f), float3(1.0f)));
            sum += dot(enc, kDisplayP3LumaApprox);
            count += 1.0f;
        }
    }

    smallLuma.write(float4(sum / max(count, 1.0f), 0.0f, 0.0f, 1.0f), gid);
}

/// 7x7 edge-aware bilateral filter on the 1/4-res luminance texture for halo-free Clarity.
kernel void koma_detail_bilateral(
    texture2d<float, access::read>  smallLuma  [[texture(0)]],
    texture2d<float, access::write> baseLuma   [[texture(1)]],
    constant DetailUniforms&        u          [[buffer(0)]],
    uint2                           gid        [[thread_position_in_grid]]
) {
    uint w = baseLuma.get_width();
    uint h = baseLuma.get_height();
    if (gid.x >= w || gid.y >= h) {
        return;
    }

    float center = smallLuma.read(gid).r;
    float invTwoSigmaS2 = 0.5f / max(u.bilateralSigmaS * u.bilateralSigmaS, 1e-4f);
    float invTwoSigmaC2 = 0.5f / max(u.bilateralSigmaC * u.bilateralSigmaC, 1e-4f);

    float sumVal = 0.0f;
    float sumW = 0.0f;

    for (int dy = -3; dy <= 3; ++dy) {
        int sy = clamp(int(gid.y) + dy, 0, int(h) - 1);
        for (int dx = -3; dx <= 3; ++dx) {
            int sx = clamp(int(gid.x) + dx, 0, int(w) - 1);
            float sample = smallLuma.read(uint2(sx, sy)).r;
            float dSpace2 = float(dx * dx + dy * dy);
            float dColor = sample - center;
            float wgt = exp(-(dSpace2 * invTwoSigmaS2 + dColor * dColor * invTwoSigmaC2));
            sumVal += sample * wgt;
            sumW += wgt;
        }
    }

    baseLuma.write(float4(sumVal / max(sumW, 1e-6f), 0.0f, 0.0f, 1.0f), gid);
}

/// Bilinearly sample a 1/4-res base luminance texture at full-res pixel coordinate `gid`.
inline float sample_bilinear_r(texture2d<float, access::read> tex, uint2 gid, uint fullW, uint fullH) {
    uint sw = tex.get_width();
    uint sh = tex.get_height();
    float fx = ((float(gid.x) + 0.5f) * float(sw) / float(fullW)) - 0.5f;
    float fy = ((float(gid.y) + 0.5f) * float(sh) / float(fullH)) - 0.5f;

    int x0 = clamp(int(floor(fx)), 0, int(sw) - 1);
    int y0 = clamp(int(floor(fy)), 0, int(sh) - 1);
    int x1 = min(x0 + 1, int(sw) - 1);
    int y1 = min(y0 + 1, int(sh) - 1);

    float tx = clamp(fx - float(x0), 0.0f, 1.0f);
    float ty = clamp(fy - float(y0), 0.0f, 1.0f);

    float v00 = tex.read(uint2(x0, y0)).r;
    float v10 = tex.read(uint2(x1, y0)).r;
    float v01 = tex.read(uint2(x0, y1)).r;
    float v11 = tex.read(uint2(x1, y1)).r;

    return mix(mix(v00, v10, tx), mix(v01, v11, tx), ty);
}

/// Apply Clarity alone directly to `dstTex` (used when sharpening == 0).
kernel void koma_detail_apply_clarity_only(
    texture2d<float, access::read>  srcTex    [[texture(0)]],
    texture2d<float, access::read>  baseLuma  [[texture(1)]],
    texture2d<float, access::write> dstTex    [[texture(2)]],
    constant DetailUniforms&        u         [[buffer(0)]],
    uint2                           gid       [[thread_position_in_grid]]
) {
    uint w = dstTex.get_width();
    uint h = dstTex.get_height();
    if (gid.x >= w || gid.y >= h) {
        return;
    }

    float4 px = srcTex.read(gid);
    float3 rgb = px.rgb;
    float3 excess = max(rgb - float3(1.0f), float3(0.0f));
    float3 enc = linear_to_srgb_vec3(clamp(rgb, float3(0.0f), float3(1.0f)));

    float luma = dot(enc, kDisplayP3LumaApprox);
    float base = sample_bilinear_r(baseLuma, gid, w, h);
    float detail_layer = luma - base;
    float mid_weight = 4.0f * luma * (1.0f - luma);
    float luma_out = clamp(
        luma + detail_layer * u.clarityAmt * (0.25f + 0.75f * mid_weight),
        0.0f,
        1.0f
    );

    float delta_luma = luma_out - luma;
    enc = clamp(enc + float3(delta_luma), float3(0.0f), float3(1.0f));
    dstTex.write(float4(srgb_to_linear_vec3(enc) + excess, px.a), gid);
}

/// Extract full-res perceptual luminance (with Clarity applied if active) into r16Float for sharpening.
kernel void koma_detail_extract_luma(
    texture2d<float, access::read>  srcTex    [[texture(0)]],
    texture2d<float, access::read>  baseLuma  [[texture(1)]],
    texture2d<float, access::write> lumaTex   [[texture(2)]],
    constant DetailUniforms&        u         [[buffer(0)]],
    uint2                           gid       [[thread_position_in_grid]]
) {
    uint w = lumaTex.get_width();
    uint h = lumaTex.get_height();
    if (gid.x >= w || gid.y >= h) {
        return;
    }

    float3 rgb = srcTex.read(gid).rgb;
    float3 enc = linear_to_srgb_vec3(clamp(rgb, float3(0.0f), float3(1.0f)));
    float luma = dot(enc, kDisplayP3LumaApprox);

    if ((u.flags & 1u) != 0u) {
        float base = sample_bilinear_r(baseLuma, gid, w, h);
        float detail_layer = luma - base;
        float mid_weight = 4.0f * luma * (1.0f - luma);
        luma = luma + detail_layer * u.clarityAmt * (0.25f + 0.75f * mid_weight);
    }

    lumaTex.write(float4(luma, 0.0f, 0.0f, 1.0f), gid);
}

/// Separable horizontal 1D Gaussian blur (radius 3) on full-res luminance.
kernel void koma_detail_gauss_h(
    texture2d<float, access::read>  lumaIn    [[texture(0)]],
    texture2d<float, access::write> lumaBlurH [[texture(1)]],
    constant DetailUniforms&        u         [[buffer(0)]],
    uint2                           gid       [[thread_position_in_grid]]
) {
    uint w = lumaBlurH.get_width();
    uint h = lumaBlurH.get_height();
    if (gid.x >= w || gid.y >= h) {
        return;
    }

    float invTwoSigma2 = 0.5f / max(u.sharpSigma * u.sharpSigma, 1e-4f);
    float sum = 0.0f;
    float wSum = 0.0f;
    for (int dx = -3; dx <= 3; ++dx) {
        int sx = clamp(int(gid.x) + dx, 0, int(w) - 1);
        float wgt = exp(-float(dx * dx) * invTwoSigma2);
        sum += lumaIn.read(uint2(sx, gid.y)).r * wgt;
        wSum += wgt;
    }
    lumaBlurH.write(float4(sum / max(wSum, 1e-6f), 0.0f, 0.0f, 1.0f), gid);
}

/// Fused vertical 1D Gaussian blur + X-Trans-safe luminance sharpening + RGB reconstruction.
kernel void koma_detail_sharpen_combine(
    texture2d<float, access::read>  srcTex    [[texture(0)]],
    texture2d<float, access::read>  lumaMid   [[texture(1)]],
    texture2d<float, access::read>  lumaBlurH [[texture(2)]],
    texture2d<float, access::write> dstTex    [[texture(3)]],
    constant DetailUniforms&        u         [[buffer(0)]],
    uint2                           gid       [[thread_position_in_grid]]
) {
    uint w = dstTex.get_width();
    uint h = dstTex.get_height();
    if (gid.x >= w || gid.y >= h) {
        return;
    }

    float invTwoSigma2 = 0.5f / max(u.sharpSigma * u.sharpSigma, 1e-4f);
    float blurred = 0.0f;
    float wSum = 0.0f;
    for (int dy = -3; dy <= 3; ++dy) {
        int sy = clamp(int(gid.y) + dy, 0, int(h) - 1);
        float wgt = exp(-float(dy * dy) * invTwoSigma2);
        blurred += lumaBlurH.read(uint2(gid.x, sy)).r * wgt;
        wSum += wgt;
    }
    blurred /= max(wSum, 1e-6f);

    float4 px = srcTex.read(gid);
    float3 rgb = px.rgb;
    float3 excess = max(rgb - float3(1.0f), float3(0.0f));
    float3 enc = linear_to_srgb_vec3(clamp(rgb, float3(0.0f), float3(1.0f)));

    float luma_orig = dot(enc, kDisplayP3LumaApprox);
    float luma_out = lumaMid.read(gid).r;

    float high_freq = luma_out - blurred;
    float edge_mask = clamp((abs(high_freq) - u.sharpThreshold) / max(u.sharpRamp, 1e-6f), 0.0f, 1.0f);
    luma_out = clamp(luma_out + high_freq * u.sharpAmt * edge_mask, 0.0f, 1.0f);

    float delta_luma = luma_out - luma_orig;
    enc = clamp(enc + float3(delta_luma), float3(0.0f), float3(1.0f));
    dstTex.write(float4(srgb_to_linear_vec3(enc) + excess, px.a), gid);
}

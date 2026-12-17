#include "KomaCommon.metal"

// MARK: - Deterministic Procedural Fujifilm Film Grain

inline uint hash_u32(uint x) {
    x ^= x >> 16;
    x *= 0x7feb352du;
    x ^= x >> 15;
    x *= 0x846ca68bu;
    x ^= x >> 16;
    return x;
}

/// Stateless deterministic standard normal N(0, 1) sample at integer lattice coordinate `cell`.
inline float normal_noise_2d(int2 cell, uint seed) {
    uint hx = uint(cell.x) * 374761393u + uint(cell.y) * 668265263u + seed * 1442695041u;
    uint h1 = hash_u32(hx);
    uint h2 = hash_u32(h1 ^ 0x9e3779b9u);

    // Map to (0, 1] for Box-Muller transform
    float u1 = (float(h1 & 0x00FFFFFFu) + 1.0f) / 16777216.0f;
    float u2 = float(h2 & 0x00FFFFFFu) / 16777216.0f;
    return sqrt(-2.0f * log(max(u1, 1e-7f))) * cos(2.0f * M_PI_F * u2);
}

/// Unit-variance spatially correlated procedural grain matching Fujifilm Fine / Coarse texture.
inline float procedural_film_grain(float2 srcCoord, uint grainSize, uint seed) {
    if (grainSize == 0u) {
        // Fine grain: 3x3 Gaussian-correlated (sigma ~ 0.45), normalized to exact unit variance.
        // Center weight = 1.0, orthogonal = exp(-1/(2*0.45^2)) = 0.084658, diagonal = 0.007167
        // Norm factor = 1 / sqrt(1 + 4*w1^2 + 4*w2^2) = 0.98598
        int2 c = int2(floor(srcCoord + 0.5f));
        const float w0 = 1.0f;
        const float w1 = 0.084658f;
        const float w2 = 0.007167f;
        const float invNorm = 0.985981f;

        float acc =
            w0 * normal_noise_2d(c, seed) +
            w1 * (normal_noise_2d(c + int2(-1,  0), seed) +
                  normal_noise_2d(c + int2( 1,  0), seed) +
                  normal_noise_2d(c + int2( 0, -1), seed) +
                  normal_noise_2d(c + int2( 0,  1), seed)) +
            w2 * (normal_noise_2d(c + int2(-1, -1), seed) +
                  normal_noise_2d(c + int2( 1, -1), seed) +
                  normal_noise_2d(c + int2(-1,  1), seed) +
                  normal_noise_2d(c + int2( 1,  1), seed));
        return acc * invNorm;
    } else {
        // Coarse grain: half-resolution organic clumping with smooth 3x3 correlation, unit variance.
        float2 p = srcCoord * 0.5f;
        int2 c0 = int2(floor(p));
        float2 f = p - float2(c0);

        // Smooth bilinear blend over half-res correlated grain lattice
        // Variance of bilinear(u,v) = ((1-u)^2 + u^2) * ((1-v)^2 + v^2)
        float n00 = normal_noise_2d(c0, seed + 17u);
        float n10 = normal_noise_2d(c0 + int2(1, 0), seed + 17u);
        float n01 = normal_noise_2d(c0 + int2(0, 1), seed + 17u);
        float n11 = normal_noise_2d(c0 + int2(1, 1), seed + 17u);

        float val = mix(mix(n00, n10, f.x), mix(n01, n11, f.x), f.y);
        float vx = (1.0f - f.x) * (1.0f - f.x) + f.x * f.x;
        float vy = (1.0f - f.y) * (1.0f - f.y) + f.y * f.y;
        float fineTouch = normal_noise_2d(int2(floor(srcCoord + 0.5f)), seed + 53u);
        return (val / sqrt(max(vx * vy, 0.25f))) * 0.92f + fineTouch * 0.3919f;
    }
}

// MARK: - Reflect-101 Boundary & Catmull-Rom / Keys Bicubic Sampling

inline int reflect101(int i, int n) {
    if (n <= 1) {
        return 0;
    }
    int r = i;
    while (r < 0 || r >= n) {
        if (r < 0) {
            r = -r;
        }
        if (r >= n) {
            r = 2 * n - 2 - r;
        }
    }
    return r;
}

inline float cubic_weight(float t) {
    float a = -0.5f;
    float x = abs(t);
    if (x <= 1.0f) {
        return ((a + 2.0f) * x - (a + 3.0f)) * x * x + 1.0f;
    } else if (x < 2.0f) {
        return ((a * x - 5.0f * a) * x + 8.0f * a) * x - 4.0f * a;
    }
    return 0.0f;
}

inline float4 sample_bicubic_reflect101(
    texture2d<float, access::read> tex,
    float2 coord,
    uint srcW,
    uint srcH
) {
    int ix = int(floor(coord.x));
    int iy = int(floor(coord.y));
    float fx = coord.x - float(ix);
    float fy = coord.y - float(iy);

    float wx[4] = {
        cubic_weight(fx + 1.0f),
        cubic_weight(fx),
        cubic_weight(fx - 1.0f),
        cubic_weight(fx - 2.0f)
    };
    float wy[4] = {
        cubic_weight(fy + 1.0f),
        cubic_weight(fy),
        cubic_weight(fy - 1.0f),
        cubic_weight(fy - 2.0f)
    };

    float4 acc = float4(0.0f);
    for (int j = 0; j < 4; ++j) {
        int sy = reflect101(iy + j - 1, int(srcH));
        float4 row = float4(0.0f);
        for (int i = 0; i < 4; ++i) {
            int sx = reflect101(ix + i - 1, int(srcW));
            row += tex.read(uint2(sx, sy)) * wx[i];
        }
        acc += row * wy[j];
    }
    return max(acc, float4(0.0f));
}

// MARK: - Pass 3: Fused Grain + Vignette + Geometry + Output Transform

kernel void koma_finish_kernel(
    texture2d<float, access::read>  srcTex [[texture(0)]],
    texture2d<float, access::write> dstTex [[texture(1)]],
    constant FinishUniforms&        u      [[buffer(0)]],
    uint2                           gid    [[thread_position_in_grid]]
) {
    if (gid.x >= u.outWidth || gid.y >= u.outHeight) {
        return;
    }

    float2 srcCoord;
    float4 px;

    if ((u.geomFlags & 16u) != 0u) {
        // Fast path: identity geometry and identical output dimensions
        srcCoord = float2(float(gid.x), float(gid.y));
        px = srcTex.read(gid);
    } else {
        // Inverse Stage 7d: resize (if any) + normalized crop
        float xCrop;
        float yCrop;
        if (u.outWidth == u.cropWidth && u.outHeight == u.cropHeight) {
            xCrop = float(gid.x + u.cropX0);
            yCrop = float(gid.y + u.cropY0);
        } else {
            xCrop = ((float(gid.x) + 0.5f) * float(u.cropWidth) / float(u.outWidth) - 0.5f) + float(u.cropX0);
            yCrop = ((float(gid.y) + 0.5f) * float(u.cropHeight) / float(u.outHeight) - 0.5f) + float(u.cropY0);
        }

        // Inverse Stage 7c: inscribed rect offset + perspective homography or 2D straighten rotation
        float xRot = xCrop + float(u.inscribedX0);
        float yRot = yCrop + float(u.inscribedY0);
        bool outOfBounds = false;

        if ((u.geomFlags & 32u) != 0u) {
            float invW = (u.rotWidth > 1u) ? (2.0f / float(u.rotWidth - 1u)) : 0.0f;
            float invH = (u.rotHeight > 1u) ? (2.0f / float(u.rotHeight - 1u)) : 0.0f;
            float uNorm = xRot * invW - 1.0f;
            float vNorm = yRot * invH - 1.0f;
            float3 p = float3(uNorm, vNorm, 1.0f);
            float w = dot(u.perspInvRow2.xyz, p);
            if (w <= 1e-6f) {
                outOfBounds = true;
            } else {
                float uSrc = dot(u.perspInvRow0.xyz, p) / w;
                float vSrc = dot(u.perspInvRow1.xyz, p) / w;
                xRot = (uSrc + 1.0f) * 0.5f * float(max(u.rotWidth, 1u) - 1u);
                yRot = (vSrc + 1.0f) * 0.5f * float(max(u.rotHeight, 1u) - 1u);
            }
        } else if ((u.geomFlags & 4u) != 0u) {
            float cx = float(u.rotWidth) * 0.5f;
            float cy = float(u.rotHeight) * 0.5f;
            float dx = xRot - cx;
            float dy = yRot - cy;
            // Inverse of CW rotation by straightenDeg
            xRot =  u.cosTheta * dx + u.sinTheta * dy + cx;
            yRot = -u.sinTheta * dx + u.cosTheta * dy + cy;
        }

        // Inverse Stage 7b: Flip H / Flip V
        if ((u.geomFlags & 1u) != 0u) {
            xRot = float(u.rotWidth - 1u) - xRot;
        }
        if ((u.geomFlags & 2u) != 0u) {
            yRot = float(u.rotHeight - 1u) - yRot;
        }

        // Inverse Stage 7a: Discrete 90-degree CW rotation
        float sx;
        float sy;
        if (u.rotate90 == 90u) {
            sx = yRot;
            sy = float(u.srcHeight - 1u) - xRot;
        } else if (u.rotate90 == 180u) {
            sx = float(u.srcWidth - 1u) - xRot;
            sy = float(u.srcHeight - 1u) - yRot;
        } else if (u.rotate90 == 270u) {
            sx = float(u.srcWidth - 1u) - yRot;
            sy = xRot;
        } else {
            sx = xRot;
            sy = yRot;
        }

        if ((u.geomFlags & 64u) != 0u) {
            if (outOfBounds || sx < 0.0f || sx > float(u.srcWidth - 1u) || sy < 0.0f || sy > float(u.srcHeight - 1u)) {
                // Neutral dark studio matte (#141414 ≈ 0.008 linear), skipping grain & vignette
                float3 matteLin = float3(0.008f, 0.008f, 0.008f);
                if (u.outputColorSpace == 2u) {
                    dstTex.write(float4(matteLin, 1.0f), gid);
                } else {
                    float3 matteDisp = linear_to_srgb_vec3(matteLin);
                    dstTex.write(float4(matteDisp, 1.0f), gid);
                }
                return;
            }
        }

        srcCoord = float2(sx, sy);

        if ((u.geomFlags & 8u) != 0u) {
            px = sample_bicubic_reflect101(srcTex, srcCoord, u.srcWidth, u.srcHeight);
        } else {
            int ix = clamp(int(rint(sx)), 0, int(u.srcWidth) - 1);
            int iy = clamp(int(rint(sy)), 0, int(u.srcHeight) - 1);
            px = srcTex.read(uint2(ix, iy));
        }
    }

    float3 rgb = px.rgb;

    // -------------------------------------------------------------------------
    // Stage 6c & 6d: Procedural Fujifilm Film Grain & Radial Vignette
    // -------------------------------------------------------------------------
    bool hasGrain = (u.grainAmp > 1e-7f);
    bool hasVignette = (abs(u.vignetteAmt) > 1e-7f);

    if (hasGrain || hasVignette) {
        float3 excess = max(rgb - float3(1.0f), float3(0.0f));
        float3 enc = linear_to_srgb_vec3(clamp(rgb, float3(0.0f), float3(1.0f)));

        if (hasGrain) {
            float noise = procedural_film_grain(srcCoord, u.grainSize, u.grainSeed);
            float luma = dot(enc, kDisplayP3LumaApprox);
            float grain_env = clamp(
                safe_pow(clamp(luma, 0.0f, 1.0f), 0.35f)
                * safe_pow(clamp(1.0f - luma, 0.0f, 1.0f), 0.75f)
                * 2.2f,
                0.0f,
                1.0f
            );
            enc = clamp(enc + float3(noise * grain_env * u.grainAmp), float3(0.0f), float3(1.0f));
        }

        if (hasVignette) {
            float xx = (u.srcWidth > 1u) ? (2.0f * srcCoord.x / float(u.srcWidth - 1u) - 1.0f) : 0.0f;
            float yy = (u.srcHeight > 1u) ? (2.0f * srcCoord.y / float(u.srcHeight - 1u) - 1.0f) : 0.0f;
            float r2 = clamp((xx * xx + yy * yy) * 0.5f, 0.0f, 1.0f);
            float falloff = safe_pow(r2, 1.4f);
            float gain = max(1.0f + u.vignetteAmt * falloff, 0.05f);
            enc = clamp(enc * gain, float3(0.0f), float3(1.0f));
        }

        rgb = srgb_to_linear_vec3(enc) + excess;
    }

    // -------------------------------------------------------------------------
    // Stage 8: Output Display Transform (Display P3 / sRGB / EDR Linear)
    // -------------------------------------------------------------------------
    if (u.outputColorSpace == 2u) {
        // EDR / Extended Linear Display P3 passthrough (preserves > 1.0 highlight headroom)
        dstTex.write(float4(rgb, 1.0f), gid);
        return;
    }

    if (u.outputColorSpace == 1u) {
        rgb = linear_p3_to_linear_srgb(rgb);
    }

    if (u.applyRolloff != 0u) {
        rgb = soft_highlight_rolloff(rgb, 0.88f);
    }

    float3 displayRGB = clamp(
        linear_to_srgb_vec3(clamp(rgb, float3(0.0f), float3(1.0f))),
        float3(0.0f),
        float3(1.0f)
    );
    dstTex.write(float4(displayRGB, 1.0f), gid);
}

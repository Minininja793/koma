#include <metal_stdlib>
using namespace metal;

// MARK: - Color Space Constants & Helpers

constant float3 kDisplayP3LumaWeights = float3(0.22897456f, 0.69173852f, 0.07928691f);
constant float3 kDisplayP3LumaApprox  = float3(0.22897f, 0.69174f, 0.07929f);
constant float3 kSRGBLumaWeights      = float3(0.2126f, 0.7152f, 0.0722f);

// 8-band HSL hue centers and cosine-squared window half-widths in degrees [0, 360)
// Order: red, orange, yellow, green, aqua, blue, purple, magenta
constant float kHSLBandCenters[8] = {
    0.0f, 30.0f, 60.0f, 120.0f, 180.0f, 235.0f, 275.0f, 320.0f
};
constant float kHSLBandWidths[8] = {
    35.0f, 30.0f, 40.0f, 55.0f, 50.0f, 45.0f, 42.0f, 42.0f
};

inline float safe_pow(float x, float e) {
    return (x <= 0.0f) ? 0.0f : pow(x, e);
}

inline float compute_luminance_p3(float3 rgb) {
    return dot(rgb, kDisplayP3LumaWeights);
}

/// Exact D65 Linear Display P3 -> Linear sRGB matrix (from chromaticity coordinates).
inline float3 linear_p3_to_linear_srgb(float3 rgb) {
    return float3(
         1.22494018f * rgb.r - 0.22494018f * rgb.g,
        -0.04205695f * rgb.r + 1.04205695f * rgb.g,
        -0.01963755f * rgb.r - 0.07863605f * rgb.g + 1.09827360f * rgb.b
    );
}

/// Exact D65 Linear sRGB -> Linear Display P3 matrix (from chromaticity coordinates).
inline float3 linear_srgb_to_linear_p3(float3 rgb) {
    return float3(
        0.82246197f * rgb.r + 0.17753803f * rgb.g,
        0.03319420f * rgb.r + 0.96680580f * rgb.g,
        0.01708263f * rgb.r + 0.07239744f * rgb.g + 0.91051993f * rgb.b
    );
}

/// Exact D65 Linear Display P3 -> Linear F-Gamut (BT.2020) matrix.
/// Computed from CIE 1931 D65 primaries: F-Gamut R(0.708,0.292) G(0.170,0.797) B(0.131,0.046).
inline float3 linear_p3_to_linear_fgamut(float3 rgb) {
    return float3(
         0.75383303f * rgb.r + 0.19859737f * rgb.g + 0.04756960f * rgb.b,
         0.04574385f * rgb.r + 0.94177722f * rgb.g + 0.01247893f * rgb.b,
        -0.00121034f * rgb.r + 0.01760172f * rgb.g + 0.98360862f * rgb.b
    );
}

/// Exact D65 Linear Display P3 -> Linear F-Gamut C (Fujifilm Cinema) matrix.
/// Computed from Fujifilm Data Sheet CIE 1931 D65 primaries: R(0.7347,0.2653) G(0.0263,0.9737) B(0.1173,-0.0224).
inline float3 linear_p3_to_linear_fgamut_c(float3 rgb) {
    return float3(
        0.61463729f * rgb.r + 0.30848762f * rgb.g + 0.07687509f * rgb.b,
        0.07251020f * rgb.r + 0.81533444f * rgb.g + 0.11215536f * rgb.b,
        0.00000000f * rgb.r + 0.04142423f * rgb.g + 0.95857577f * rgb.b
    );
}

/// Fujifilm official F-Log Data Sheet OETF (scene linear reflection -> F-Log code value).
/// Maps 18% linear gray (0.18) to 0.4593 (470/1023).
inline float linear_to_flog_scalar(float x) {
    float v = max(x, 0.0f);
    if (v >= 0.00089f) {
        return 0.344676f * log10(0.555556f * v + 0.009468f) + 0.790453f;
    }
    return 8.735631f * v + 0.092864f;
}

inline float3 linear_to_flog_vec3(float3 rgb) {
    return float3(
        linear_to_flog_scalar(rgb.r),
        linear_to_flog_scalar(rgb.g),
        linear_to_flog_scalar(rgb.b)
    );
}

/// Fujifilm official F-Log2 / F-Log2C Data Sheet OETF (scene linear reflection -> F-Log2 code value).
/// Maps 18% linear gray (0.18) to 0.3910 (400/1023).
inline float linear_to_flog2_scalar(float x) {
    float v = max(x, 0.0f);
    if (v >= 0.000889f) {
        return 0.245281f * log10(5.555556f * v + 0.064829f) + 0.384316f;
    }
    return 8.799461f * v + 0.092864f;
}

inline float3 linear_to_flog2_vec3(float3 rgb) {
    return float3(
        linear_to_flog2_scalar(rgb.r),
        linear_to_flog2_scalar(rgb.g),
        linear_to_flog2_scalar(rgb.b)
    );
}

/// Forward IEC 61966-2-1 sRGB / Display P3 transfer curve (linear -> display-encoded).
inline float linear_to_srgb_scalar(float x) {
    float ax = abs(x);
    float enc = (ax <= 0.0031308f)
        ? (ax * 12.92f)
        : (1.055f * pow(max(ax, 1e-12f), 1.0f / 2.4f) - 0.055f);
    return copysign(enc, x);
}

inline float3 linear_to_srgb_vec3(float3 rgb) {
    return float3(
        linear_to_srgb_scalar(rgb.r),
        linear_to_srgb_scalar(rgb.g),
        linear_to_srgb_scalar(rgb.b)
    );
}

/// Inverse IEC 61966-2-1 sRGB / Display P3 transfer curve (display-encoded -> linear).
inline float srgb_to_linear_scalar(float x) {
    float ax = abs(x);
    float lin = (ax <= 0.04045f)
        ? (ax / 12.92f)
        : pow((ax + 0.055f) / 1.055f, 2.4f);
    return copysign(lin, x);
}

inline float3 srgb_to_linear_vec3(float3 rgb) {
    return float3(
        srgb_to_linear_scalar(rgb.r),
        srgb_to_linear_scalar(rgb.g),
        srgb_to_linear_scalar(rgb.b)
    );
}

/// Filmic shoulder compressing linear values above `knee` smoothly toward 1.0.
inline float3 soft_highlight_rolloff(float3 lin, float knee) {
    float3 x = max(lin, float3(0.0f));
    float headroom = 1.0f - knee;
    float3 over = max(x - float3(knee), float3(0.0f));
    float3 compressed = float3(knee) + headroom * (over / (over + float3(headroom)));
    return select(x, compressed, x > float3(knee));
}

// MARK: - Exact 6-Tetrahedra 3D LUT Interpolation

inline float3 sample_lut_tetrahedral(
    texture3d<float, access::read> lutTex,
    float3 rgb,
    float3 domainMin,
    float3 domainMax,
    uint lutSize
) {
    float3 denom = max(domainMax - domainMin, float3(1e-7f));
    float3 norm = clamp((rgb - domainMin) / denom, float3(0.0f), float3(1.0f));

    uint maxIdx = lutSize - 1u;
    float3 coords = norm * float(maxIdx);

    uint r0 = min(uint(floor(coords.r)), maxIdx);
    uint g0 = min(uint(floor(coords.g)), maxIdx);
    uint b0 = min(uint(floor(coords.b)), maxIdx);

    uint r1 = min(r0 + 1u, maxIdx);
    uint g1 = min(g0 + 1u, maxIdx);
    uint b1 = min(b0 + 1u, maxIdx);

    float fr = coords.r - float(r0);
    float fg = coords.g - float(g0);
    float fb = coords.b - float(b0);

    float3 c000 = lutTex.read(uint3(r0, g0, b0)).rgb;
    float3 c111 = lutTex.read(uint3(r1, g1, b1)).rgb;

    if (fr >= fg && fg >= fb) {
        float3 c100 = lutTex.read(uint3(r1, g0, b0)).rgb;
        float3 c110 = lutTex.read(uint3(r1, g1, b0)).rgb;
        return c000 + (c100 - c000) * fr + (c110 - c100) * fg + (c111 - c110) * fb;
    } else if (fr >= fb && fb > fg) {
        float3 c100 = lutTex.read(uint3(r1, g0, b0)).rgb;
        float3 c101 = lutTex.read(uint3(r1, g0, b1)).rgb;
        return c000 + (c100 - c000) * fr + (c111 - c101) * fg + (c101 - c100) * fb;
    } else if (fb > fr && fr >= fg) {
        float3 c001 = lutTex.read(uint3(r0, g0, b1)).rgb;
        float3 c101 = lutTex.read(uint3(r1, g0, b1)).rgb;
        return c000 + (c101 - c001) * fr + (c111 - c101) * fg + (c001 - c000) * fb;
    } else if (fg > fr && fr >= fb) {
        float3 c010 = lutTex.read(uint3(r0, g1, b0)).rgb;
        float3 c110 = lutTex.read(uint3(r1, g1, b0)).rgb;
        return c000 + (c110 - c010) * fr + (c010 - c000) * fg + (c111 - c110) * fb;
    } else if (fg >= fb && fb > fr) {
        float3 c010 = lutTex.read(uint3(r0, g1, b0)).rgb;
        float3 c011 = lutTex.read(uint3(r0, g1, b1)).rgb;
        return c000 + (c111 - c011) * fr + (c010 - c000) * fg + (c011 - c010) * fb;
    } else {
        float3 c001 = lutTex.read(uint3(r0, g0, b1)).rgb;
        float3 c011 = lutTex.read(uint3(r0, g1, b1)).rgb;
        return c000 + (c111 - c011) * fr + (c011 - c001) * fg + (c001 - c000) * fb;
    }
}

// MARK: - RGB <-> HLS Helpers (matching OpenCV RGB2HLS / HLS2RGB)

/// Returns float3(H in [0, 360), L in [0, 1], S in [0, 1]).
inline float3 rgb_to_hls(float3 rgb) {
    float vmax = max(rgb.r, max(rgb.g, rgb.b));
    float vmin = min(rgb.r, min(rgb.g, rgb.b));
    float delta = vmax - vmin;
    float l = 0.5f * (vmax + vmin);

    if (delta <= 1e-7f) {
        return float3(0.0f, l, 0.0f);
    }

    float s = (l < 0.5f)
        ? (delta / max(vmax + vmin, 1e-7f))
        : (delta / max(2.0f - vmax - vmin, 1e-7f));

    float h;
    if (vmax == rgb.r) {
        h = 60.0f * ((rgb.g - rgb.b) / delta);
        if (h < 0.0f) {
            h += 360.0f;
        }
    } else if (vmax == rgb.g) {
        h = 60.0f * (2.0f + (rgb.b - rgb.r) / delta);
    } else {
        h = 60.0f * (4.0f + (rgb.r - rgb.g) / delta);
    }
    h = h - 360.0f * floor(h / 360.0f);
    return float3(h, l, clamp(s, 0.0f, 1.0f));
}

/// Converts float3(H in [0, 360), L in [0, 1], S in [0, 1]) back to RGB in [0, 1].
inline float3 hls_to_rgb(float3 hls) {
    float h = hls.x - 360.0f * floor(hls.x / 360.0f);
    float l = clamp(hls.y, 0.0f, 1.0f);
    float s = clamp(hls.z, 0.0f, 1.0f);

    float c = (1.0f - abs(2.0f * l - 1.0f)) * s;
    float hp = h / 60.0f;
    float x = c * (1.0f - abs(fmod(hp, 2.0f) - 1.0f));
    float m = l - 0.5f * c;

    float3 rgb1;
    if (hp < 1.0f) {
        rgb1 = float3(c, x, 0.0f);
    } else if (hp < 2.0f) {
        rgb1 = float3(x, c, 0.0f);
    } else if (hp < 3.0f) {
        rgb1 = float3(0.0f, c, x);
    } else if (hp < 4.0f) {
        rgb1 = float3(0.0f, x, c);
    } else if (hp < 5.0f) {
        rgb1 = float3(x, 0.0f, c);
    } else {
        rgb1 = float3(c, 0.0f, x);
    }
    return clamp(rgb1 + float3(m), float3(0.0f), float3(1.0f));
}

// MARK: - Uniform Structs (16-byte aligned, matching PipelineUniforms.swift)

struct HSLBandUniform {
    float hue;        // (adj.hue / 100.0) * 30.0
    float saturation; // adj.saturation / 100.0
    float luminance;  // (adj.luminance / 100.0) * 0.35
    uint  active;     // 1 if non-neutral, 0 otherwise
};

struct GradeUniforms {
    float4 wbGains;        // xyz = linear WB gains, w = hasWB (0 or 1)

    float  exposureMult;   // 2^exposure
    float  shadows;        // (shadows / 100.0) * 0.42
    float  highlights;     // (highlights / 100.0) * 0.36
    float  blacks;         // (blacks / 100.0) * 0.22

    float  whites;         // (whites / 100.0) * 0.25
    float  contrast;       // contrast / 100.0
    uint   hasExposure;
    uint   hasTone;

    float4 lutDomainMin;   // xyz = domainMin, w = lutStrength
    float4 lutDomainMax;   // xyz = domainMax, w = float(lutSize)

    uint   hasLUT;
    uint   hasColorStage;
    uint   hasToneCurve;
    uint   hasHSL;

    float  colorChromeAmt; // 0.0 (off), 0.24 (weak), 0.45 (strong)
    float  vibrance;       // vibrance / 100.0
    float  saturation;     // saturation / 100.0
    uint   toneCurveFlags; // bit0=R, bit1=G, bit2=B, bit3=Master

    uint   lutInputSpace;  // 0 = srgb, 1 = fLog, 2 = fLog2, 3 = fLog2C
    uint   _gradePad0;
    uint   _gradePad1;
    uint   _gradePad2;

    HSLBandUniform hslBands[8];
};

struct DetailUniforms {
    float clarityAmt;      // (clarity / 100.0) * 0.75
    float sharpAmt;        // (sharpening / 100.0) * 1.15
    float bilateralSigmaS; // sigma_px / 4.0
    float bilateralSigmaC; // 0.18

    float sharpSigma;      // 0.85 or 1.15
    float sharpThreshold;  // 0.012
    float sharpRamp;       // 0.025
    uint  flags;           // bit0 = hasClarity, bit1 = hasSharpening
};

struct FinishUniforms {
    uint  srcWidth;
    uint  srcHeight;
    uint  rotWidth;        // dimensions after rotate90
    uint  rotHeight;

    uint  inscribedWidth;  // dimensions after straighten inscribed rect
    uint  inscribedHeight;
    uint  inscribedX0;
    uint  inscribedY0;

    uint  cropX0;
    uint  cropY0;
    uint  cropWidth;
    uint  cropHeight;

    uint  outWidth;
    uint  outHeight;
    uint  rotate90;        // 0, 90, 180, 270
    uint  geomFlags;       // bit0=flipH, bit1=flipV, bit2=hasStraighten, bit3=needsBicubic, bit4=isIdentity, bit5=hasPerspective, bit6=matteOutOfBounds

    float cosTheta;
    float sinTheta;
    float grainAmp;        // (grainStrength / 100.0) * 0.065
    uint  grainSize;       // 0 = fine, 1 = coarse

    float vignetteAmt;     // (vignette / 100.0) * 0.75
    uint  grainSeed;       // deterministic seed (20261211)
    uint  outputColorSpace;// 0 = displayP3, 1 = sRGB, 2 = edr
    uint  applyRolloff;    // 0 or 1

    float4 perspInvRow0;   // Inverse 3x3 homography row 0 (xyz)
    float4 perspInvRow1;   // Inverse 3x3 homography row 1 (xyz)
    float4 perspInvRow2;   // Inverse 3x3 homography row 2 (xyz)
};

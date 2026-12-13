#include "KomaCommon.metal"

// MARK: - Pass 4: Threadgroup-Local 256-Bin Atomic Histogram & Clipping Counters

/// Buffer layout (1282 x uint32):
///   [0    .. 255 ] : R histogram
///   [256  .. 511 ] : G histogram
///   [512  .. 767 ] : B histogram
///   [768  .. 1023] : Luma histogram
///   [1024 .. 1279] : HSV Saturation histogram (for overflow-free exact meanSaturation)
///   [1280]         : Shadow clip pixel count (all RGB <= 2)
///   [1281]         : Highlight clip pixel count (any RGB >= 253)
///
/// MUST be dispatched via `dispatchThreadgroups` with `threadsPerThreadgroup = (16, 16, 1)`
/// so all 256 threadgroup slots initialize and flush cleanly on arbitrary image dimensions.
kernel void koma_histogram_kernel(
    texture2d<float, access::read> srcTex  [[texture(0)]],
    device atomic_uint*            outBins [[buffer(0)]],
    uint2                          gid     [[thread_position_in_grid]],
    uint                           tid     [[thread_index_in_threadgroup]]
) {
    threadgroup atomic_uint localR[256];
    threadgroup atomic_uint localG[256];
    threadgroup atomic_uint localB[256];
    threadgroup atomic_uint localLuma[256];
    threadgroup atomic_uint localSat[256];
    threadgroup atomic_uint localClips[2];

    atomic_store_explicit(&localR[tid], 0u, memory_order_relaxed);
    atomic_store_explicit(&localG[tid], 0u, memory_order_relaxed);
    atomic_store_explicit(&localB[tid], 0u, memory_order_relaxed);
    atomic_store_explicit(&localLuma[tid], 0u, memory_order_relaxed);
    atomic_store_explicit(&localSat[tid], 0u, memory_order_relaxed);
    if (tid < 2u) {
        atomic_store_explicit(&localClips[tid], 0u, memory_order_relaxed);
    }

    threadgroup_barrier(mem_flags::mem_threadgroup);

    uint w = srcTex.get_width();
    uint h = srcTex.get_height();
    if (gid.x < w && gid.y < h) {
        float3 rgb = clamp(srcTex.read(gid).rgb, float3(0.0f), float3(1.0f));

        uint rBin = min(uint(rint(rgb.r * 255.0f)), 255u);
        uint gBin = min(uint(rint(rgb.g * 255.0f)), 255u);
        uint bBin = min(uint(rint(rgb.b * 255.0f)), 255u);

        float lumaF = float(rBin) * kSRGBLumaWeights.r
                    + float(gBin) * kSRGBLumaWeights.g
                    + float(bBin) * kSRGBLumaWeights.b;
        uint lumaBin = min(uint(rint(lumaF)), 255u);

        atomic_fetch_add_explicit(&localR[rBin], 1u, memory_order_relaxed);
        atomic_fetch_add_explicit(&localG[gBin], 1u, memory_order_relaxed);
        atomic_fetch_add_explicit(&localB[bBin], 1u, memory_order_relaxed);
        atomic_fetch_add_explicit(&localLuma[lumaBin], 1u, memory_order_relaxed);

        if (rBin <= 2u && gBin <= 2u && bBin <= 2u) {
            atomic_fetch_add_explicit(&localClips[0], 1u, memory_order_relaxed);
        }
        if (rBin >= 253u || gBin >= 253u || bBin >= 253u) {
            atomic_fetch_add_explicit(&localClips[1], 1u, memory_order_relaxed);
        }

        float rf = float(rBin) / 255.0f;
        float gf = float(gBin) / 255.0f;
        float bf = float(bBin) / 255.0f;
        float cMax = max(rf, max(gf, bf));
        float cMin = min(rf, min(gf, bf));
        float sat = (cMax > 1e-6f) ? ((cMax - cMin) / max(cMax, 1e-6f)) : 0.0f;
        uint satBin = min(uint(rint(sat * 255.0f)), 255u);
        atomic_fetch_add_explicit(&localSat[satBin], 1u, memory_order_relaxed);
    }

    threadgroup_barrier(mem_flags::mem_threadgroup);

    uint cR = atomic_load_explicit(&localR[tid], memory_order_relaxed);
    if (cR > 0u) {
        atomic_fetch_add_explicit(&outBins[tid], cR, memory_order_relaxed);
    }
    uint cG = atomic_load_explicit(&localG[tid], memory_order_relaxed);
    if (cG > 0u) {
        atomic_fetch_add_explicit(&outBins[256u + tid], cG, memory_order_relaxed);
    }
    uint cB = atomic_load_explicit(&localB[tid], memory_order_relaxed);
    if (cB > 0u) {
        atomic_fetch_add_explicit(&outBins[512u + tid], cB, memory_order_relaxed);
    }
    uint cL = atomic_load_explicit(&localLuma[tid], memory_order_relaxed);
    if (cL > 0u) {
        atomic_fetch_add_explicit(&outBins[768u + tid], cL, memory_order_relaxed);
    }
    uint cS = atomic_load_explicit(&localSat[tid], memory_order_relaxed);
    if (cS > 0u) {
        atomic_fetch_add_explicit(&outBins[1024u + tid], cS, memory_order_relaxed);
    }
    if (tid < 2u) {
        uint cClip = atomic_load_explicit(&localClips[tid], memory_order_relaxed);
        if (cClip > 0u) {
            atomic_fetch_add_explicit(&outBins[1280u + tid], cClip, memory_order_relaxed);
        }
    }
}

/// Fast GPU box-area downsample to <= 96px thumbnail for k-means dominant color extraction.
kernel void koma_downsample_rgb_kernel(
    texture2d<float, access::read>  srcTex [[texture(0)]],
    texture2d<float, access::write> dstTex [[texture(1)]],
    uint2                           gid    [[thread_position_in_grid]]
) {
    uint dstW = dstTex.get_width();
    uint dstH = dstTex.get_height();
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

    // Subsample large footprints (e.g. 40MP -> 96px has ~80x80 block) cleanly with bounded taps
    uint stepX = max(1u, (x1 - x0) / 8u);
    uint stepY = max(1u, (y1 - y0) / 8u);

    float3 sum = float3(0.0f);
    float count = 0.0f;
    for (uint y = y0; y < y1; y += stepY) {
        for (uint x = x0; x < x1; x += stepX) {
            sum += clamp(srcTex.read(uint2(x, y)).rgb, float3(0.0f), float3(1.0f));
            count += 1.0f;
        }
    }

    dstTex.write(float4(sum / max(count, 1.0f), 1.0f), gid);
}

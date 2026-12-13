import Foundation
import Metal
import MetalKit
import simd

/// Uniforms passed to the `MTKView` display compositor fragment shader.
struct CanvasUniforms {
    var viewportSize: SIMD2<Float>     // Drawable dimensions in physical pixels
    var imageOrigin: SIMD2<Float>      // Top-left of displayed photo in physical pixels
    var imageSize: SIMD2<Float>        // Width & height of displayed photo in physical pixels
    var splitXPixel: Float             // Vertical split line position in physical drawable pixels
    var compareMode: UInt32            // 0 = after only, 1 = before only, 2 = split
    var inputIsLinear: UInt32          // 1 = rgba16Float linear P3 (EDR), 0 = gamma-encoded
    var inputIsSRGB: UInt32            // 1 = sRGB proofing (convert linear sRGB -> linear P3)
    var showClipping: UInt32           // 1 = highlight red / shadow blue clipping overlay
    var hasBeforeTexture: UInt32       // 1 = beforeTexture is valid
    var _pad0: UInt32 = 0
    var _pad1: UInt32 = 0
}

/// Zero-copy Metal display compositor that renders `KomaMetal` output textures directly into
/// an `MTKView` (`rgba16Float`, Extended Linear Display P3 + EDR), with Before/After split
/// comparison, sRGB soft-proofing, and GPU highlight/shadow clipping overlays.
final class CanvasRenderer {
    let device: any MTLDevice
    let commandQueue: any MTLCommandQueue
    private let pipelineState: any MTLRenderPipelineState
    private let samplerLinear: any MTLSamplerState
    private let samplerNearest: any MTLSamplerState
    private let dummyTexture: any MTLTexture

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct CanvasUniforms {
        float2 viewportSize;
        float2 imageOrigin;
        float2 imageSize;
        float  splitXPixel;
        uint   compareMode;
        uint   inputIsLinear;
        uint   inputIsSRGB;
        uint   showClipping;
        uint   hasBeforeTexture;
        uint   _pad0;
        uint   _pad1;
    };

    struct VertexOut {
        float4 position [[position]];
    };

    vertex VertexOut koma_canvas_vertex(uint vid [[vertex_id]]) {
        float2 positions[3] = {
            float2(-1.0f, -1.0f),
            float2( 3.0f, -1.0f),
            float2(-1.0f,  3.0f)
        };
        VertexOut out;
        out.position = float4(positions[vid], 0.0f, 1.0f);
        return out;
    }

    inline float srgb_to_linear_ch(float c) {
        if (c <= 0.04045f) {
            return c / 12.92f;
        }
        return pow((c + 0.055f) / 1.055f, 2.4f);
    }

    inline float3 srgb_to_linear(float3 c) {
        return float3(srgb_to_linear_ch(c.r), srgb_to_linear_ch(c.g), srgb_to_linear_ch(c.b));
    }

    inline float linear_to_srgb_ch(float c) {
        float x = clamp(c, 0.0f, 1.0f);
        if (x <= 0.0031308f) {
            return 12.92f * x;
        }
        return 1.055f * pow(x, 1.0f / 2.4f) - 0.055f;
    }

    inline float3 linear_to_srgb(float3 c) {
        return float3(linear_to_srgb_ch(c.r), linear_to_srgb_ch(c.g), linear_to_srgb_ch(c.b));
    }

    // Exact IEC sRGB linear -> Display P3 linear 3x3 matrix (matching KomaCommon.metal)
    inline float3 linear_srgb_to_linear_p3(float3 rgb) {
        return float3(
            0.8224620f * rgb.r + 0.1775380f * rgb.g + 0.0000000f * rgb.b,
            0.0331942f * rgb.r + 0.9668058f * rgb.g + 0.0000000f * rgb.b,
            0.0170826f * rgb.r + 0.0723974f * rgb.g + 0.9105200f * rgb.b
        );
    }

    fragment float4 koma_canvas_fragment(
        VertexOut in [[stage_in]],
        texture2d<float> afterTex [[texture(0)]],
        texture2d<float> beforeTex [[texture(1)]],
        sampler samp [[sampler(0)]],
        constant CanvasUniforms& u [[buffer(0)]]
    ) {
        // Neutral dark studio canvas (#1A1A1A in linear space)
        const float3 bgColor = float3(0.01033f, 0.01033f, 0.01033f);
        const float3 borderColor = float3(0.0331f, 0.0331f, 0.0331f);

        float2 pos = in.position.xy;
        float2 rel = pos - u.imageOrigin;

        // Subtle 1px hairline border around the photo frame
        if (rel.x < 0.0f || rel.y < 0.0f || rel.x >= u.imageSize.x || rel.y >= u.imageSize.y) {
            bool onBorder = (rel.x >= -1.5f && rel.y >= -1.5f &&
                             rel.x <= u.imageSize.x + 1.5f && rel.y <= u.imageSize.y + 1.5f);
            return float4(onBorder ? borderColor : bgColor, 1.0f);
        }

        float2 uv = rel / max(u.imageSize, float2(1.0f));

        bool sampleBefore = false;
        if (u.hasBeforeTexture != 0u) {
            if (u.compareMode == 1u) {
                sampleBefore = true;
            } else if (u.compareMode == 2u && pos.x < u.splitXPixel) {
                sampleBefore = true;
            }
        }

        float3 raw = sampleBefore
            ? beforeTex.sample(samp, uv).rgb
            : afterTex.sample(samp, uv).rgb;

        float3 linearP3;
        float3 displayCheck;
        if (u.inputIsLinear != 0u) {
            linearP3 = max(raw, float3(0.0f));
            displayCheck = linear_to_srgb(clamp(linearP3, float3(0.0f), float3(1.0f)));
        } else {
            displayCheck = clamp(raw, float3(0.0f), float3(1.0f));
            float3 lin = srgb_to_linear(displayCheck);
            linearP3 = (u.inputIsSRGB != 0u) ? linear_srgb_to_linear_p3(lin) : lin;
        }

        if (u.showClipping != 0u) {
            float maxVal = max(raw.r, max(raw.g, raw.b));
            float maxEnc = max(displayCheck.r, max(displayCheck.g, displayCheck.b));
            bool isHighlightClip = (u.inputIsLinear != 0u) ? (maxVal >= 0.992f) : (maxEnc >= 0.992f);
            bool isShadowClip = (maxEnc <= 0.008f);

            if (isHighlightClip) {
                linearP3 = mix(linearP3, float3(0.78f, 0.025f, 0.025f), 0.78f);
            } else if (isShadowClip) {
                linearP3 = mix(linearP3, float3(0.025f, 0.12f, 0.85f), 0.78f);
            }
        }

        // Crisp 2px vertical divider line in split comparison mode
        if (u.compareMode == 2u && u.hasBeforeTexture != 0u) {
            float dist = abs(pos.x - u.splitXPixel);
            if (dist < 1.25f) {
                return float4(float3(0.85f, 0.85f, 0.85f), 1.0f);
            }
        }

        return float4(linearP3, 1.0f);
    }
    """

    init(device: any MTLDevice, commandQueue: any MTLCommandQueue) throws {
        self.device = device
        self.commandQueue = commandQueue

        let library = try device.makeLibrary(source: Self.shaderSource, options: nil)
        guard let vfn = library.makeFunction(name: "koma_canvas_vertex"),
              let ffn = library.makeFunction(name: "koma_canvas_fragment")
        else {
            throw NSError(domain: "KomaCanvas", code: 1, userInfo: [NSLocalizedDescriptionKey: "Missing canvas shader functions"])
        }

        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vfn
        desc.fragmentFunction = ffn
        desc.colorAttachments[0].pixelFormat = .rgba16Float
        self.pipelineState = try device.makeRenderPipelineState(descriptor: desc)

        let linDesc = MTLSamplerDescriptor()
        linDesc.minFilter = .linear
        linDesc.magFilter = .linear
        linDesc.sAddressMode = .clampToEdge
        linDesc.tAddressMode = .clampToEdge
        self.samplerLinear = device.makeSamplerState(descriptor: linDesc)!

        let nearDesc = MTLSamplerDescriptor()
        nearDesc.minFilter = .linear
        nearDesc.magFilter = .nearest
        nearDesc.sAddressMode = .clampToEdge
        nearDesc.tAddressMode = .clampToEdge
        self.samplerNearest = device.makeSamplerState(descriptor: nearDesc)!

        let dummyDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: 1,
            height: 1,
            mipmapped: false
        )
        dummyDesc.usage = [.shaderRead]
        self.dummyTexture = device.makeTexture(descriptor: dummyDesc)!
    }

    @MainActor
    func draw(
        in view: MTKView,
        afterTexture: (any MTLTexture)?,
        beforeTexture: (any MTLTexture)?,
        uniforms: CanvasUniforms,
        useNearestMag: Bool
    ) {
        guard let drawable = view.currentDrawable,
              let passDesc = view.currentRenderPassDescriptor,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDesc)
        else {
            return
        }

        if let afterTexture {
            var u = uniforms
            encoder.setRenderPipelineState(pipelineState)
            encoder.setFragmentTexture(afterTexture, index: 0)
            encoder.setFragmentTexture(beforeTexture ?? dummyTexture, index: 1)
            encoder.setFragmentSamplerState(useNearestMag ? samplerNearest : samplerLinear, index: 0)
            encoder.setFragmentBytes(&u, length: MemoryLayout<CanvasUniforms>.stride, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }

        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }
}

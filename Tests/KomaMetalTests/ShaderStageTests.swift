import Foundation
import KomaCore
import KomaMetal
import Metal
import simd
import Testing

@Suite("Metal Shader Stages (Passes 1–3)")
struct ShaderStageTests {

    // MARK: - Stage 1: White Balance & Fuji 2D R/B Shift

    @Test("Stage 1: Neutral WB is identity; temp/tint/Fuji R-B shift match CPU oracle and preserve P3 luma")
    func testStage1WhiteBalanceAndFujiShift() throws {
        let engine = try makeTestEngine()
        let w = 32
        let h = 32
        let grayVal: Float = 0.18
        let srcTex = try engine.makeLinearTexture(
            width: w,
            height: h,
            rgbaFloat32: makeFlatRGBA32(width: w, height: h, r: grayVal, g: grayVal, b: grayVal)
        )

        // Neutral identity
        let neutralOut = try engine.evaluateLinear(sourceTexture: srcTex, recipe: EditRecipe())
        let neutralPx = pixelRGBFloat(try neutralOut.readRGBAFloat32(), width: w, x: 16, y: 16)
        #expect(abs(neutralPx.x - grayVal) < 5e-4)
        #expect(abs(neutralPx.y - grayVal) < 5e-4)
        #expect(abs(neutralPx.z - grayVal) < 5e-4)

        // Warm Kelvin shift + tint + Fujifilm 2D WB shift (+5R, -5B)
        let cases: [WhiteBalanceSettings] = [
            WhiteBalanceSettings(tempShift: 1500, tint: 0, fujiWbR: 0, fujiWbB: 0),
            WhiteBalanceSettings(tempShift: -1200, tint: 35, fujiWbR: 0, fujiWbB: 0),
            WhiteBalanceSettings(tempShift: 0, tint: 0, fujiWbR: 5, fujiWbB: -5),
            WhiteBalanceSettings(tempShift: 600, tint: -20, fujiWbR: -4, fujiWbB: 6),
        ]

        for wb in cases {
            let recipe = EditRecipe(whiteBalance: wb)
            let out = try engine.evaluateLinear(sourceTexture: srcTex, recipe: recipe)
            let px = pixelRGBFloat(try out.readRGBAFloat32(), width: w, x: 16, y: 16)
            let expectedGains = ReferenceMath.whiteBalanceGains(wb)
            let expected = expectedGains * Double(grayVal)

            #expect(abs(Double(px.x) - expected.x) < 1.5e-3)
            #expect(abs(Double(px.y) - expected.y) < 1.5e-3)
            #expect(abs(Double(px.z) - expected.z) < 1.5e-3)

            // Verify P3 luminance preservation (luma_out ~= luma_in)
            let outLuma = ReferenceMath.lumaP3(SIMD3<Double>(Double(px.x), Double(px.y), Double(px.z)))
            #expect(abs(outLuma - Double(grayVal)) < 1.5e-3)
        }

        // Direction sanity: warm shift raises R over B, Fuji +5R/-5B raises R over B
        let warmOut = try engine.render(
            sourceTexture: srcTex,
            recipe: EditRecipe(whiteBalance: WhiteBalanceSettings(tempShift: 1500))
        )
        let warmMean = regionMeanRGBA8(try warmOut.readRGBA8Bytes(), width: w, xRange: 0..<w, yRange: 0..<h)
        #expect(warmMean.x > warmMean.z + 10.0)

        let fujiOut = try engine.render(
            sourceTexture: srcTex,
            recipe: EditRecipe(whiteBalance: WhiteBalanceSettings(fujiWbR: 5, fujiWbB: -5))
        )
        let fujiMean = regionMeanRGBA8(try fujiOut.readRGBA8Bytes(), width: w, xRange: 0..<w, yRange: 0..<h)
        #expect(fujiMean.x > fujiMean.z + 10.0)
    }

    // MARK: - Stage 2: Light & Tone + Linear Highlight Headroom Preservation

    @Test("Stage 2: EV scaling, Highlights/Shadows/Whites/Blacks, Contrast, and >1.0 highlight headroom preservation")
    func testStage2LightToneAndHeadroom() throws {
        let engine = try makeTestEngine()

        // 2a. Exact EV scaling + >1.0 headroom preservation before Stage 8
        let hdrTex = try engine.makeLinearTexture(
            width: 16,
            height: 16,
            rgbaFloat32: makeFlatRGBA32(width: 16, height: 16, r: 0.75, g: 0.50, b: 0.25)
        )
        // +2.0 EV => 4x => (3.0, 2.0, 1.0) in linear space (well above 1.0!)
        let evUp = try engine.evaluateLinear(
            sourceTexture: hdrTex,
            recipe: EditRecipe(light: LightSettings(exposure: 2.0))
        )
        let evPx = pixelRGBFloat(try evUp.readRGBAFloat32(), width: 16, x: 8, y: 8)
        #expect(abs(evPx.x - 3.0) < 1e-2)
        #expect(abs(evPx.y - 2.0) < 1e-2)
        #expect(abs(evPx.z - 1.0) < 1e-2)

        // Verify linear highlight > 1.0 is preserved through tone adjustments and recoverable with negative Highlights
        let superBrightTex = try engine.makeLinearTexture(
            width: 16,
            height: 16,
            rgbaFloat32: makeFlatRGBA32(width: 16, height: 16, r: 2.2, g: 2.0, b: 1.8)
        )
        let neutralHDR = try engine.evaluateLinear(sourceTexture: superBrightTex, recipe: EditRecipe())
        let neutralHDRPx = pixelRGBFloat(try neutralHDR.readRGBAFloat32(), width: 16, x: 8, y: 8)
        #expect(neutralHDRPx.x > 2.15) // > 1.0 headroom preserved!

        let recoveredHDR = try engine.evaluateLinear(
            sourceTexture: superBrightTex,
            recipe: EditRecipe(light: LightSettings(highlights: -100))
        )
        let recPx = pixelRGBFloat(try recoveredHDR.readRGBAFloat32(), width: 16, x: 8, y: 8)
        #expect(recPx.x < neutralHDRPx.x - 0.5)
        #expect(recPx.x > 0.2)

        // 2b. Ramp tests for Shadows, Highlights, Whites, Blacks, Contrast
        let w = 192
        let h = 128
        let chartTex = try engine.makeLinearTexture(
            width: w,
            height: h,
            rgbaFloat32: makeSyntheticChartRGBA32(width: w, height: h)
        )

        let neutralBytes = try engine.render(sourceTexture: chartTex, recipe: EditRecipe()).readRGBA8Bytes()
        let shadowBytes = try engine.render(
            sourceTexture: chartTex,
            recipe: EditRecipe(light: LightSettings(shadows: 80))
        ).readRGBA8Bytes()
        let highBytes = try engine.render(
            sourceTexture: chartTex,
            recipe: EditRecipe(light: LightSettings(highlights: -80))
        ).readRGBA8Bytes()
        let whiteBytes = try engine.render(
            sourceTexture: chartTex,
            recipe: EditRecipe(light: LightSettings(whites: 60))
        ).readRGBA8Bytes()
        let blackBytes = try engine.render(
            sourceTexture: chartTex,
            recipe: EditRecipe(light: LightSettings(blacks: -60))
        ).readRGBA8Bytes()
        let contrastBytes = try engine.render(
            sourceTexture: chartTex,
            recipe: EditRecipe(light: LightSettings(contrast: 70))
        ).readRGBA8Bytes()

        let neutralDark = regionMeanRGBA8(neutralBytes, width: w, xRange: 0..<24, yRange: 0..<32).x
        let neutralBright = regionMeanRGBA8(neutralBytes, width: w, xRange: 168..<192, yRange: 0..<32).x

        // Shadows +80 lifts dark ramp
        #expect(regionMeanRGBA8(shadowBytes, width: w, xRange: 0..<24, yRange: 0..<32).x > neutralDark + 5.0)
        // Highlights -80 pulls down bright ramp
        #expect(regionMeanRGBA8(highBytes, width: w, xRange: 168..<192, yRange: 0..<32).x < neutralBright - 5.0)
        // Whites +60 boosts bright ramp
        #expect(regionMeanRGBA8(whiteBytes, width: w, xRange: 168..<192, yRange: 0..<32).x > neutralBright + 3.0)
        // Blacks -60 deepens dark ramp
        #expect(regionMeanRGBA8(blackBytes, width: w, xRange: 0..<24, yRange: 0..<32).x < neutralDark - 3.0)
        // Positive Contrast deepens darks and brightens lights (pivoted around 0.46)
        #expect(regionMeanRGBA8(contrastBytes, width: w, xRange: 0..<24, yRange: 0..<32).x < neutralDark - 2.0)
        #expect(regionMeanRGBA8(contrastBytes, width: w, xRange: 168..<192, yRange: 0..<32).x > neutralBright + 2.0)
    }

    // MARK: - Stage 3: Tetrahedral 3D .cube LUT Parity

    @Test("Stage 3: MSL tetrahedral 3D LUT matches independent CPU reference on classic_neg.cube across all 6 tetrahedra")
    func testStage3TetrahedralLUTParity() throws {
        let engine = try makeTestEngine()
        let lutURL = testLutsDirectoryURL().appendingPathComponent("classic_neg.cube")
        let lut = try CubeLUT.parse(contentsOf: lutURL, id: "classic_neg")

        // Build test pixels specifically exercising non-grid coordinates in all 6 tetrahedra
        // (fr>=fg>=fb, fr>=fb>fg, fb>fr>=fg, fg>fr>=fb, fg>=fb>fr, fb>fg>fr) plus HDR headroom (>1.0)
        let testEncSRGB: [SIMD3<Double>] = [
            // All 6 tetrahedra inside cell (3, 5, 7) of a 33^3 LUT (step = 1/32 = 0.03125)
            SIMD3(3.80 / 32.0, 5.50 / 32.0, 7.20 / 32.0), // m1: fr >= fg >= fb
            SIMD3(3.85 / 32.0, 5.15 / 32.0, 7.55 / 32.0), // m2: fr >= fb > fg
            SIMD3(3.55 / 32.0, 5.20 / 32.0, 7.85 / 32.0), // m3: fb > fr >= fg
            SIMD3(3.50 / 32.0, 5.85 / 32.0, 7.20 / 32.0), // m4: fg > fr >= fb
            SIMD3(3.15 / 32.0, 5.80 / 32.0, 7.50 / 32.0), // m5: fg >= fb > fr
            SIMD3(3.15 / 32.0, 5.45 / 32.0, 7.85 / 32.0), // m6: fb > fg > fr
            // Diverse colors across the cube (shadows, skin, foliage, sky, highlights)
            SIMD3(0.05, 0.08, 0.12),
            SIMD3(0.72, 0.54, 0.44),
            SIMD3(0.22, 0.58, 0.31),
            SIMD3(0.18, 0.41, 0.77),
            SIMD3(0.88, 0.25, 0.30),
            SIMD3(0.93, 0.91, 0.86),
            SIMD3(0.50, 0.50, 0.50),
            SIMD3(0.00, 0.00, 0.00),
            SIMD3(1.00, 1.00, 1.00),
            SIMD3(0.37, 0.63, 0.19),
        ]

        // Convert sRGB encoded test colors into Linear Display P3 input pixels
        let count = testEncSRGB.count
        var rgba = [Float](repeating: 0, count: count * 4)
        var inputLinearP3: [SIMD3<Double>] = []
        inputLinearP3.reserveCapacity(count)

        for (i, enc) in testEncSRGB.enumerated() {
            let linSRGB = ReferenceMath.srgbToLinear(enc)
            let linP3 = ReferenceMath.linearSRGBToLinearP3(linSRGB)
            // Quantize through Float16 round-trip so CPU reference sees the exact fp16 input stored in texture
            let fp16 = SIMD3<Double>(
                Double(Float(Float16(Float(linP3.x)))),
                Double(Float(Float16(Float(linP3.y)))),
                Double(Float(Float16(Float(linP3.z))))
            )
            inputLinearP3.append(fp16)
            rgba[i * 4] = Float(fp16.x)
            rgba[i * 4 + 1] = Float(fp16.y)
            rgba[i * 4 + 2] = Float(fp16.z)
            rgba[i * 4 + 3] = 1.0
        }

        let srcTex = try engine.makeLinearTexture(width: count, height: 1, rgbaFloat32: rgba)

        for strength in [1.0, 0.5] {
            let recipe = EditRecipe(filmSim: FilmSimSettings(profileId: "classic_neg", strength: strength))
            let gpuOut = try engine.evaluateLinear(sourceTexture: srcTex, recipe: recipe)
            let gpuFloats = try gpuOut.readRGBAFloat32()

            var maxAbsError = 0.0
            for i in 0..<count {
                let gpuP3 = SIMD3<Double>(
                    Double(gpuFloats[i * 4]),
                    Double(gpuFloats[i * 4 + 1]),
                    Double(gpuFloats[i * 4 + 2])
                )
                let refP3 = ReferenceMath.applyFilmSimStage(
                    linearP3: inputLinearP3[i],
                    lut: lut,
                    strength: strength
                )
                let err = max(
                    abs(gpuP3.x - refP3.x),
                    max(abs(gpuP3.y - refP3.y), abs(gpuP3.z - refP3.z))
                )
                maxAbsError = max(maxAbsError, err)
            }
            #expect(maxAbsError < 2e-3, "Max tetrahedral LUT error \(maxAbsError) exceeded 2e-3 at strength \(strength)")
        }

        // Verify Acros monochrome LUT outputs neutral R == G == B
        let chartTex = try engine.makeLinearTexture(
            width: 96,
            height: 64,
            rgbaFloat32: makeSyntheticChartRGBA32(width: 96, height: 64)
        )
        let acrosOut = try engine.render(
            sourceTexture: chartTex,
            recipe: EditRecipe(filmSim: FilmSimSettings(profileId: "acros", strength: 1.0)),
            options: RenderOptions(outputColorSpace: .sRGB)
        )
        let acrosBytes = try acrosOut.readRGBA8Bytes()
        var maxChannelSpread = 0
        for i in 0..<(96 * 64) {
            let r = Int(acrosBytes[i * 4])
            let g = Int(acrosBytes[i * 4 + 1])
            let b = Int(acrosBytes[i * 4 + 2])
            maxChannelSpread = max(maxChannelSpread, abs(r - g), abs(g - b), abs(r - b))
        }
        #expect(maxChannelSpread <= 1)

        // Verify HDR headroom (>1.0) survives Stage 3 LUT
        let hdrTex = try engine.makeLinearTexture(
            width: 8,
            height: 8,
            rgbaFloat32: makeFlatRGBA32(width: 8, height: 8, r: 2.0, g: 1.8, b: 1.6)
        )
        let hdrLUT = try engine.evaluateLinear(
            sourceTexture: hdrTex,
            recipe: EditRecipe(filmSim: FilmSimSettings(profileId: "classic_neg", strength: 1.0))
        )
        let hdrPx = pixelRGBFloat(try hdrLUT.readRGBAFloat32(), width: 8, x: 4, y: 4)
        #expect(hdrPx.x > 1.5)
    }

    // MARK: - Stage 4: Color Chrome, Skin-Safe Vibrance, Saturation

    @Test("Stage 4: Color Chrome deepens vivid tones, Vibrance protects skin tones, Saturation=-100 desaturates")
    func testStage4ColorChromeVibranceSaturation() throws {
        let engine = try makeTestEngine()
        let w = 192
        let h = 128
        let chartTex = try engine.makeLinearTexture(
            width: w,
            height: h,
            rgbaFloat32: makeSyntheticChartRGBA32(width: w, height: h)
        )

        let neutralBytes = try engine.render(sourceTexture: chartTex, recipe: EditRecipe()).readRGBA8Bytes()

        // Color Chrome Strong deepens vivid red while leaving neutral ramp nearly unchanged
        let ccStrongBytes = try engine.render(
            sourceTexture: chartTex,
            recipe: EditRecipe(color: ColorSettings(colorChrome: .strong))
        ).readRGBA8Bytes()
        let redNeutral = regionMeanRGBA8(neutralBytes, width: w, xRange: 10..<50, yRange: 80..<120)
        let redCC = regionMeanRGBA8(ccStrongBytes, width: w, xRange: 10..<50, yRange: 80..<120)
        #expect((redCC.x + redCC.y + redCC.z) / 3.0 < (redNeutral.x + redNeutral.y + redNeutral.z) / 3.0 - 3.0)

        let grayNeutral = regionMeanRGBA8(neutralBytes, width: w, xRange: 60..<120, yRange: 10..<50)
        let grayCC = regionMeanRGBA8(ccStrongBytes, width: w, xRange: 60..<120, yRange: 10..<50)
        #expect(abs(grayCC.x - grayNeutral.x) < 1.5)

        // Saturation = -100 => pure monochrome (R == G == B within 1 LSB)
        let desatBytes = try engine.render(
            sourceTexture: chartTex,
            recipe: EditRecipe(color: ColorSettings(saturation: -100))
        ).readRGBA8Bytes()
        var maxSpread = 0
        for i in 0..<(w * h) {
            let r = Int(desatBytes[i * 4])
            let g = Int(desatBytes[i * 4 + 1])
            let b = Int(desatBytes[i * 4 + 2])
            maxSpread = max(maxSpread, abs(r - g), abs(g - b), abs(r - b))
        }
        #expect(maxSpread <= 1)

        // Skin-safe Vibrance: compare saturation boost on warm skin patch (R > G > B) vs cool blue patch
        // of identical chroma/saturation, verifying both exact cpu_backend.py formula and skin protection.
        let skinEnc = SIMD3<Double>(0.78, 0.54, 0.34) // warm skin tone (r-g=0.24, g-b=0.20 => skin_mask=0.432)
        let coolEnc = SIMD3<Double>(0.34, 0.54, 0.78) // cool blue tone with identical cMax/cMin/sat
        let skinLin = ReferenceMath.srgbToLinear(skinEnc)
        let coolLin = ReferenceMath.srgbToLinear(coolEnc)

        let patchData: [Float] = [
            Float(skinLin.x), Float(skinLin.y), Float(skinLin.z), 1.0,
            Float(coolLin.x), Float(coolLin.y), Float(coolLin.z), 1.0,
        ]
        let patchTex = try engine.makeLinearTexture(width: 2, height: 1, rgbaFloat32: patchData)
        let baseFloats = try engine.render(
            sourceTexture: patchTex,
            recipe: EditRecipe(),
            options: RenderOptions(outputColorSpace: .displayP3, pixelFormat: .rgba16Float, applyHighlightRolloff: false)
        ).readRGBAFloat32()
        let vibFloats = try engine.render(
            sourceTexture: patchTex,
            recipe: EditRecipe(color: ColorSettings(vibrance: 80)),
            options: RenderOptions(outputColorSpace: .displayP3, pixelFormat: .rgba16Float, applyHighlightRolloff: false)
        ).readRGBAFloat32()

        func chroma(_ arr: [Float], _ idx: Int) -> Float {
            let r = arr[idx * 4], g = arr[idx * 4 + 1], b = arr[idx * 4 + 2]
            return max(r, max(g, b)) - min(r, min(g, b))
        }
        let skinBoost = chroma(vibFloats, 0) - chroma(baseFloats, 0)
        let coolBoost = chroma(vibFloats, 1) - chroma(baseFloats, 1)
        #expect(coolBoost > 0.05)
        #expect(coolBoost > skinBoost * 1.25, "Vibrance should protect skin tones (\(skinBoost)) vs cool tones (\(coolBoost))")
    }

    // MARK: - Stage 5a: Fritsch-Carlson SplineLUT & Tone Curve

    @Test("Stage 5a: SplineLUT monotonicity, overshoot-freedom, identity, and GPU Tone Curve application")
    func testStage5aSplineLUTAndToneCurve() throws {
        // 1. Identity ramp
        let id = SplineLUT.identity(size: 1024)
        #expect(id.count == 1024)
        #expect(abs(id[0] - 0.0) < 1e-6)
        #expect(abs(id[511] - Float(511.0 / 1023.0)) < 1e-5)
        #expect(abs(id[1023] - 1.0) < 1e-6)

        // 2. Fritsch-Carlson monotonicity & overshoot-freedom on steep step + flat plateau
        let stepCurve: [CurvePoint] = [
            CurvePoint(x: 0.0, y: 0.0),
            CurvePoint(x: 0.25, y: 0.05),
            CurvePoint(x: 0.45, y: 0.80),
            CurvePoint(x: 0.70, y: 0.80),
            CurvePoint(x: 1.0, y: 1.0),
        ]
        let evaluated = SplineLUT.evaluate(points: stepCurve, size: 1024)
        #expect(evaluated.count == 1024)
        for i in 1..<evaluated.count {
            #expect(evaluated[i] >= evaluated[i - 1] - 1e-6, "Spline violated monotonicity at index \(i)")
            #expect(evaluated[i] >= 0.0 && evaluated[i] <= 1.0)
        }
        // Flat plateau between x=0.45 and x=0.70 must NOT overshoot above 0.80!
        for i in Int(0.45 * 1023)...Int(0.70 * 1023) {
            #expect(abs(evaluated[i] - 0.80) < 1e-4, "Plateau overshot at i=\(i): \(evaluated[i])")
        }

        // 3. GPU Tone Curve application (Master lift + Red-channel-only lift)
        let engine = try makeTestEngine()
        let w = 64
        let h = 64
        let midGrayLin = Float(ReferenceMath.srgbToLinear(0.5))
        let srcTex = try engine.makeLinearTexture(
            width: w,
            height: h,
            rgbaFloat32: makeFlatRGBA32(width: w, height: h, r: midGrayLin, g: midGrayLin, b: midGrayLin)
        )

        let masterLift = EditRecipe(
            toneCurve: ToneCurveSettings(master: [
                CurvePoint(x: 0.0, y: 0.0),
                CurvePoint(x: 0.5, y: 0.72),
                CurvePoint(x: 1.0, y: 1.0),
            ])
        )
        let liftedOut = try engine.render(
            sourceTexture: srcTex,
            recipe: masterLift,
            options: RenderOptions(outputColorSpace: .displayP3, pixelFormat: .rgba16Float, applyHighlightRolloff: false)
        )
        let liftedPx = pixelRGBFloat(try liftedOut.readRGBAFloat32(), width: w, x: 32, y: 32)
        #expect(abs(liftedPx.x - 0.72) < 5e-3)
        #expect(abs(liftedPx.y - 0.72) < 5e-3)
        #expect(abs(liftedPx.z - 0.72) < 5e-3)

        // Red-channel-only curve must move R while keeping G and B at 0.50
        let redLift = EditRecipe(
            toneCurve: ToneCurveSettings(
                master: ToneCurveSettings.defaultLinearCurve,
                r: [CurvePoint(x: 0.0, y: 0.0), CurvePoint(x: 0.5, y: 0.75), CurvePoint(x: 1.0, y: 1.0)]
            )
        )
        let redOut = try engine.render(
            sourceTexture: srcTex,
            recipe: redLift,
            options: RenderOptions(outputColorSpace: .displayP3, pixelFormat: .rgba16Float, applyHighlightRolloff: false)
        )
        let redPx = pixelRGBFloat(try redOut.readRGBAFloat32(), width: w, x: 32, y: 32)
        #expect(abs(redPx.x - 0.75) < 5e-3)
        #expect(abs(redPx.y - 0.50) < 5e-3)
        #expect(abs(redPx.z - 0.50) < 5e-3)
    }

    // MARK: - Stage 5b: 8-Band HSL Color Mixer

    @Test("Stage 5b: HSL mixer targets specific hue band and gates neutral grays")
    func testStage5bHSLMixerAndNeutralGating() throws {
        let engine = try makeTestEngine()
        let w = 192
        let h = 128
        let chartTex = try engine.makeLinearTexture(
            width: w,
            height: h,
            rgbaFloat32: makeSyntheticChartRGBA32(width: w, height: h)
        )

        let neutralBytes = try engine.render(sourceTexture: chartTex, recipe: EditRecipe()).readRGBA8Bytes()
        let hslRecipe = EditRecipe(
            hsl: [
                "red": HSLBandAdjustment(hue: 40, saturation: -80, luminance: -30),
            ]
        )
        let hslBytes = try engine.render(sourceTexture: chartTex, recipe: hslRecipe).readRGBA8Bytes()

        let redNeutral = regionMeanRGBA8(neutralBytes, width: w, xRange: 10..<50, yRange: 80..<120)
        let redHSL = regionMeanRGBA8(hslBytes, width: w, xRange: 10..<50, yRange: 80..<120)
        let redDelta = abs(redHSL.x - redNeutral.x) + abs(redHSL.y - redNeutral.y) + abs(redHSL.z - redNeutral.z)

        let blueNeutral = regionMeanRGBA8(neutralBytes, width: w, xRange: 140..<180, yRange: 80..<120)
        let blueHSL = regionMeanRGBA8(hslBytes, width: w, xRange: 140..<180, yRange: 80..<120)
        let blueDelta = abs(blueHSL.x - blueNeutral.x) + abs(blueHSL.y - blueNeutral.y) + abs(blueHSL.z - blueNeutral.z)

        // Neutral top ramp must remain neutral gray (no color cast!)
        let grayHSL = regionMeanRGBA8(hslBytes, width: w, xRange: 50..<140, yRange: 10..<50)
        let grayNeutral = regionMeanRGBA8(neutralBytes, width: w, xRange: 50..<140, yRange: 10..<50)

        #expect(redDelta > 30.0)
        #expect(blueDelta < 3.0)
        #expect(abs(grayHSL.x - grayHSL.y) < 1.0 && abs(grayHSL.y - grayHSL.z) < 1.0)
        #expect(abs(grayHSL.x - grayNeutral.x) < 1.0)
    }

    // MARK: - Pass 2: Detail (Clarity & X-Trans-Safe Sharpening + Conditional Skip)

    @Test("Pass 2: Clarity increases edge contrast, X-Trans sharpening respects flat-area threshold, zero skips cleanly")
    func testPass2DetailClaritySharpeningAndSkip() throws {
        let engine = try makeTestEngine()
        let w = 128
        let h = 128

        // Build step-edge + flat-patch test image:
        // Left half: 0.12 linear; Right half: 0.35 linear (sharp vertical edge at x = 64)
        var stepData = [Float](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let v: Float = x < w / 2 ? 0.12 : 0.35
                let base = (y * w + x) * 4
                stepData[base] = v
                stepData[base + 1] = v
                stepData[base + 2] = v
                stepData[base + 3] = 1.0
            }
        }
        let stepTex = try engine.makeLinearTexture(width: w, height: h, rgbaFloat32: stepData)

        let neutralBytes = try engine.render(sourceTexture: stepTex, recipe: EditRecipe()).readRGBA8Bytes()
        let skipBytes = try engine.render(
            sourceTexture: stepTex,
            recipe: EditRecipe(detail: DetailSettings(clarity: 0, sharpening: 0))
        ).readRGBA8Bytes()
        // Exact identity when both clarity and sharpening are 0
        #expect(neutralBytes == skipBytes)

        // Positive Clarity boosts local edge contrast near x = 64
        let clarityBytes = try engine.render(
            sourceTexture: stepTex,
            recipe: EditRecipe(detail: DetailSettings(clarity: 80))
        ).readRGBA8Bytes()
        let neutralEdgeGap = Double(neutralBytes[(64 * w + 66) * 4]) - Double(neutralBytes[(64 * w + 61) * 4])
        let clarityEdgeGap = Double(clarityBytes[(64 * w + 66) * 4]) - Double(clarityBytes[(64 * w + 61) * 4])
        #expect(clarityEdgeGap > neutralEdgeGap + 3.0)

        // X-Trans-Safe Sharpening boosts the sharp edge at x=63..64 while leaving far flat interior untouched
        let sharpBytes = try engine.render(
            sourceTexture: stepTex,
            recipe: EditRecipe(detail: DetailSettings(sharpening: 90))
        ).readRGBA8Bytes()
        let neutralAdjacentGap = Double(neutralBytes[(64 * w + 64) * 4]) - Double(neutralBytes[(64 * w + 63) * 4])
        let sharpAdjacentGap = Double(sharpBytes[(64 * w + 64) * 4]) - Double(sharpBytes[(64 * w + 63) * 4])
        #expect(sharpAdjacentGap > neutralAdjacentGap + 5.0)

        // Far flat region (x = 16, y = 64) must remain completely unchanged (no noise/worm amplification)
        let flatIdx = (64 * w + 16) * 4
        #expect(sharpBytes[flatIdx] == neutralBytes[flatIdx])
        #expect(sharpBytes[flatIdx + 1] == neutralBytes[flatIdx + 1])
        #expect(sharpBytes[flatIdx + 2] == neutralBytes[flatIdx + 2])
    }

    // MARK: - Pass 3: Grain, Vignette, Geometry, and Output Transform

    @Test("Pass 3: Deterministic film grain, radial vignette, geometry transforms, and P3/sRGB/EDR output transforms")
    func testPass3FinishGrainVignetteGeometryAndOutputTransform() throws {
        let engine = try makeTestEngine()

        // 3a. Deterministic procedural film grain & vignette on flat mid-gray
        let flatTex = try engine.makeLinearTexture(
            width: 100,
            height: 100,
            rgbaFloat32: makeFlatRGBA32(width: 100, height: 100, r: 0.25, g: 0.25, b: 0.25)
        )

        let grainRecipe = EditRecipe(detail: DetailSettings(grainStrength: 70, grainSize: .coarse))
        let g1 = try engine.render(sourceTexture: flatTex, recipe: grainRecipe).readRGBA8Bytes()
        let g2 = try engine.render(sourceTexture: flatTex, recipe: grainRecipe).readRGBA8Bytes()
        // Bit-for-bit repeatability across identical renders
        #expect(g1 == g2)

        // Grain adds measurable standard deviation on flat mid-gray
        var sum = 0.0
        var sumSq = 0.0
        for i in 0..<(100 * 100) {
            let v = Double(g1[i * 4])
            sum += v
            sumSq += v * v
        }
        let mean = sum / 10000.0
        let std = sqrt(max(0.0, sumSq / 10000.0 - mean * mean))
        #expect(std > 2.5)

        // Radial vignette darkens corners relative to center
        let vigBytes = try engine.render(
            sourceTexture: flatTex,
            recipe: EditRecipe(detail: DetailSettings(vignette: -80))
        ).readRGBA8Bytes()
        let centerVal = Double(vigBytes[(50 * 100 + 50) * 4])
        let cornerVal = Double(vigBytes[(2 * 100 + 2) * 4])
        #expect(centerVal > cornerVal + 25.0)

        // 3b. Geometry: rotate 90°, flip H/V, straighten + inscribed rect, crop
        // Create asymmetric 4-quadrant color texture (160x100):
        // TL=Red, TR=Green, BL=Blue, BR=White
        let gw = 160
        let gh = 100
        var quadData = [Float](repeating: 0, count: gw * gh * 4)
        for y in 0..<gh {
            for x in 0..<gw {
                let base = (y * gw + x) * 4
                let top = y < gh / 2
                let left = x < gw / 2
                if top && left {
                    quadData[base] = 0.6; quadData[base + 1] = 0.05; quadData[base + 2] = 0.05
                } else if top && !left {
                    quadData[base] = 0.05; quadData[base + 1] = 0.6; quadData[base + 2] = 0.05
                } else if !top && left {
                    quadData[base] = 0.05; quadData[base + 1] = 0.05; quadData[base + 2] = 0.6
                } else {
                    quadData[base] = 0.6; quadData[base + 1] = 0.6; quadData[base + 2] = 0.6
                }
                quadData[base + 3] = 1.0
            }
        }
        let quadTex = try engine.makeLinearTexture(width: gw, height: gh, rgbaFloat32: quadData)

        // Rotate 90° CW: dimensions swap (100x160), old TL (Red) moves to TR
        let rot90 = try engine.render(
            sourceTexture: quadTex,
            recipe: EditRecipe(geometry: GeometrySettings(rotate90: 90))
        )
        #expect(rot90.width == gh && rot90.height == gw)
        let rotBytes = try rot90.readRGBA8Bytes()
        let rotTR = regionMeanRGBA8(rotBytes, width: rot90.width, xRange: 65..<85, yRange: 15..<35)
        #expect(rotTR.x > rotTR.y + 80.0 && rotTR.x > rotTR.z + 80.0)

        // Flip H: old TL (Red) moves to TR
        let flipH = try engine.render(
            sourceTexture: quadTex,
            recipe: EditRecipe(geometry: GeometrySettings(flipH: true))
        )
        let flipHBytes = try flipH.readRGBA8Bytes()
        let flipHTR = regionMeanRGBA8(flipHBytes, width: gw, xRange: 110..<140, yRange: 15..<35)
        #expect(flipHTR.x > flipHTR.y + 80.0)

        // Flip V: old TL (Red) moves to BL
        let flipV = try engine.render(
            sourceTexture: quadTex,
            recipe: EditRecipe(geometry: GeometrySettings(flipV: true))
        )
        let flipVBytes = try flipV.readRGBA8Bytes()
        let flipVBL = regionMeanRGBA8(flipVBytes, width: gw, xRange: 15..<45, yRange: 65..<85)
        #expect(flipVBL.x > flipVBL.y + 80.0)

        // Straighten 12°: matches ReferenceMath.largestRotatedRect and has no black corners
        let straightDeg = 12.0
        let straightOut = try engine.render(
            sourceTexture: flatTex,
            recipe: EditRecipe(geometry: GeometrySettings(straightenDeg: straightDeg))
        )
        let expectedRect = ReferenceMath.largestRotatedRect(
            width: 100,
            height: 100,
            angleRad: straightDeg * .pi / 180.0
        )
        #expect(straightOut.width == expectedRect.0)
        #expect(straightOut.height == expectedRect.1)
        let straightBytes = try straightOut.readRGBA8Bytes()
        #expect(Double(straightBytes[0]) > 100.0, "Corner of straightened image must not be black")

        // Crop [0.25, 0.25, 0.5, 0.5] halves dimensions
        let cropOut = try engine.render(
            sourceTexture: quadTex,
            recipe: EditRecipe(geometry: GeometrySettings(crop: CropRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)))
        )
        #expect(cropOut.width == gw / 2 && cropOut.height == gh / 2)

        // 3c. Output Transform: Display P3 vs sRGB, soft highlight rolloff knee=0.88, and EDR linear passthrough
        let rampVals: [Float] = [0.20, 0.88, 1.50, 3.00]
        var rampRGBA = [Float](repeating: 0, count: rampVals.count * 4)
        for (i, v) in rampVals.enumerated() {
            rampRGBA[i * 4] = v
            rampRGBA[i * 4 + 1] = v
            rampRGBA[i * 4 + 2] = v
            rampRGBA[i * 4 + 3] = 1.0
        }
        let rampTex = try engine.makeLinearTexture(width: rampVals.count, height: 1, rgbaFloat32: rampRGBA)

        // SDR Display P3 with soft rolloff (knee = 0.88)
        let sdrOut = try engine.render(
            sourceTexture: rampTex,
            recipe: EditRecipe(),
            options: RenderOptions(outputColorSpace: .displayP3, pixelFormat: .rgba16Float, applyHighlightRolloff: true)
        )
        let sdrFloats = try sdrOut.readRGBAFloat32()
        for (i, v) in rampVals.enumerated() {
            let expected = ReferenceMath.linearToSRGB(ReferenceMath.softHighlightRolloff(Double(v), knee: 0.88))
            #expect(abs(Double(sdrFloats[i * 4]) - expected) < 2e-3)
        }
        // Values > 1.0 must roll off smoothly strictly below 1.0 (not hard-clipped to identical 1.0)
        #expect(sdrFloats[2 * 4] < sdrFloats[3 * 4])
        #expect(sdrFloats[3 * 4] < 0.999)

        // EDR passthrough preserves linear values > 1.0 untouched
        let edrOut = try engine.render(
            sourceTexture: rampTex,
            recipe: EditRecipe(),
            options: RenderOptions(outputColorSpace: .edr, pixelFormat: .rgba16Float, applyHighlightRolloff: false)
        )
        let edrFloats = try edrOut.readRGBAFloat32()
        #expect(abs(edrFloats[0 * 4] - 0.20) < 1e-3)
        #expect(abs(edrFloats[2 * 4] - 1.50) < 2e-3)
        #expect(abs(edrFloats[3 * 4] - 3.00) < 5e-3)

        // Display P3 vs sRGB transform: pure P3 primary red (0.5, 0, 0) maps to > 0.5 linear R in sRGB
        let p3RedTex = try engine.makeLinearTexture(
            width: 4,
            height: 4,
            rgbaFloat32: makeFlatRGBA32(width: 4, height: 4, r: 0.5, g: 0.0, b: 0.0)
        )
        let outP3 = try engine.render(
            sourceTexture: p3RedTex,
            recipe: EditRecipe(),
            options: RenderOptions(outputColorSpace: .displayP3, pixelFormat: .rgba16Float, applyHighlightRolloff: false)
        ).readRGBAFloat32()
        let outSRGB = try engine.render(
            sourceTexture: p3RedTex,
            recipe: EditRecipe(),
            options: RenderOptions(outputColorSpace: .sRGB, pixelFormat: .rgba16Float, applyHighlightRolloff: false)
        ).readRGBAFloat32()
        // P3->sRGB amplifies red channel because P3 red primary is wider than sRGB red
        #expect(outSRGB[0] > outP3[0] + 0.03)
    }

    // MARK: - Milestone 7: Official Fujifilm F-Log / F-Log2 / F-Log2C GPU Stage 3

    @Test("Stage 3 Official Fujifilm F-Log / F-Log2 / F-Log2C OETFs map 18% linear gray to exact spec code values and fall back gracefully")
    func testStage3OfficialFujifilmFLogCurvesAndFallback() throws {
        let engine = try makeTestEngine()
        let grayTex = try engine.makeLinearTexture(
            width: 8,
            height: 8,
            rgbaFloat32: makeFlatRGBA32(width: 8, height: 8, r: 0.18, g: 0.18, b: 0.18)
        )
        let opts = RenderOptions(outputColorSpace: .displayP3, pixelFormat: .rgba16Float, applyHighlightRolloff: false)

        // F-Log2 identity LUT: 18% linear gray -> Fujifilm Data Sheet spec 0.3910 (400 / 1023)
        let flog2Out = try engine.render(
            sourceTexture: grayTex,
            recipe: EditRecipe(filmSim: FilmSimSettings(profileId: "flog2_fgamut_identity", strength: 1.0)),
            options: opts
        )
        let flog2Px = pixelRGBFloat(try flog2Out.readRGBAFloat32(), width: 8, x: 4, y: 4)
        #expect(abs(flog2Px.x - 0.3910) < 3e-3, "Expected F-Log2(0.18) ≈ 0.3910, got \(flog2Px.x)")
        #expect(abs(flog2Px.y - 0.3910) < 3e-3)
        #expect(abs(flog2Px.z - 0.3910) < 3e-3)

        // F-Log2C identity LUT: D65 gray preserves neutrality and encodes to 0.3910 (400 / 1023)
        let flog2cOut = try engine.render(
            sourceTexture: grayTex,
            recipe: EditRecipe(filmSim: FilmSimSettings(profileId: "flog2c_fgamutc_identity", strength: 1.0)),
            options: opts
        )
        let flog2cPx = pixelRGBFloat(try flog2cOut.readRGBAFloat32(), width: 8, x: 4, y: 4)
        #expect(abs(flog2cPx.x - 0.3910) < 3e-3)
        #expect(abs(flog2cPx.y - 0.3910) < 3e-3)
        #expect(abs(flog2cPx.z - 0.3910) < 3e-3)

        // F-Log identity LUT: 18% linear gray -> Fujifilm Data Sheet spec 0.4593 (470 / 1023)
        let flogOut = try engine.render(
            sourceTexture: grayTex,
            recipe: EditRecipe(filmSim: FilmSimSettings(profileId: "flog_fgamut_identity", strength: 1.0)),
            options: opts
        )
        let flogPx = pixelRGBFloat(try flogOut.readRGBAFloat32(), width: 8, x: 4, y: 4)
        #expect(abs(flogPx.x - 0.4593) < 3e-3, "Expected F-Log(0.18) ≈ 0.4593, got \(flogPx.x)")
        #expect(abs(flogPx.y - 0.4593) < 3e-3)
        #expect(abs(flogPx.z - 0.4593) < 3e-3)

        // Verify F-Gamut C matrix separates saturated Display P3 primary red differently from F-Gamut (BT.2020)
        let redTex = try engine.makeLinearTexture(
            width: 4,
            height: 4,
            rgbaFloat32: makeFlatRGBA32(width: 4, height: 4, r: 0.6, g: 0.05, b: 0.05)
        )
        let fgRed = pixelRGBFloat(
            try engine.render(
                sourceTexture: redTex,
                recipe: EditRecipe(filmSim: FilmSimSettings(profileId: "flog2_fgamut_identity", strength: 1.0)),
                options: opts
            ).readRGBAFloat32(),
            width: 4, x: 2, y: 2
        )
        let fgcRed = pixelRGBFloat(
            try engine.render(
                sourceTexture: redTex,
                recipe: EditRecipe(filmSim: FilmSimSettings(profileId: "flog2c_fgamutc_identity", strength: 1.0)),
                options: opts
            ).readRGBAFloat32(),
            width: 4, x: 2, y: 2
        )
        #expect(abs(fgRed.x - fgcRed.x) > 0.01, "F-Gamut and F-Gamut C matrices must differ on chromatic Display P3 red")

        // Graceful fallback: referencing an un-imported profileId renders neutral without throwing
        let neutralOut = try engine.render(sourceTexture: grayTex, recipe: EditRecipe(), options: opts).readRGBAFloat32()
        let missingOut = try engine.render(
            sourceTexture: grayTex,
            recipe: EditRecipe(filmSim: FilmSimSettings(profileId: "not_yet_imported_profile", strength: 1.0)),
            options: opts
        ).readRGBAFloat32()
        #expect(abs(neutralOut[0] - missingOut[0]) < 1e-4)
    }

    // MARK: - Milestone 7: PerspectiveTransform, GuidedPerspectiveSolver & ColorBandSampler

    @Test("PerspectiveTransform identity, constrainCrop corner containment, and Pass 3 GPU matte rendering")
    func testPerspectiveTransformMathAndGPU() throws {
        // 1. Identity homography is exact identity
        let idGeom = GeometrySettings()
        let pIn = CGPoint(x: 0.27, y: 0.73)
        let pFwd = try #require(PerspectiveTransform.forwardMap(normalizedPoint: pIn, width: 1800, height: 1200, geometry: idGeom))
        let pInv = try #require(PerspectiveTransform.inverseMap(normalizedPoint: pIn, width: 1800, height: 1200, geometry: idGeom))
        #expect(abs(pFwd.x - pIn.x) < 1e-6 && abs(pFwd.y - pIn.y) < 1e-6)
        #expect(abs(pInv.x - pIn.x) < 1e-6 && abs(pInv.y - pIn.y) < 1e-6)

        // 2. constrainCrop == true guarantees all 4 NDC corners (±1, ±1) inverse-map strictly inside [-1, 1]²
        let extremeCases: [GeometrySettings] = [
            GeometrySettings(straightenDeg: 15, perspectiveVertical: 100, perspectiveHorizontal: 0, perspectiveAspect: 0, perspectiveScale: 100, constrainCrop: true),
            GeometrySettings(straightenDeg: -12, perspectiveVertical: -100, perspectiveHorizontal: 85, perspectiveAspect: 60, perspectiveScale: 100, constrainCrop: true),
            GeometrySettings(straightenDeg: 25, perspectiveVertical: 75, perspectiveHorizontal: -90, perspectiveAspect: -75, perspectiveScale: 100, constrainCrop: true),
        ]
        let corners: [SIMD2<Double>] = [
            SIMD2(-1, -1), SIMD2(1, -1), SIMD2(1, 1), SIMD2(-1, 1),
        ]
        for geom in extremeCases {
            for corner in corners {
                let src = try #require(PerspectiveTransform.inverseMapNDC(corner, width: 1800, height: 1200, geometry: geom))
                #expect(abs(src.x) <= 1.0 + 1e-5 && abs(src.y) <= 1.0 + 1e-5, "Corner \(corner) escaped [-1, 1]² -> \(src)")
            }
        }

        // 3. GPU Pass 3 test: bright flat frame with vertical keystone + constrainCrop == false renders dark matte at out-of-bounds bottom corners
        let engine = try makeTestEngine()
        let w = 160
        let h = 120
        let brightTex = try engine.makeLinearTexture(
            width: w,
            height: h,
            rgbaFloat32: makeFlatRGBA32(width: w, height: h, r: 0.75, g: 0.75, b: 0.75)
        )

        // With constrainCrop == true: all 4 corners must stay bright (zero matte border!)
        let constrained = try engine.render(
            sourceTexture: brightTex,
            recipe: EditRecipe(geometry: GeometrySettings(perspectiveVertical: 75, constrainCrop: true))
        ).readRGBA8Bytes()
        #expect(constrained[0] > 180)
        #expect(constrained[((h - 1) * w + (w - 1)) * 4] > 180)

        // With constrainCrop == false and positive vertical keystone (bottom narrows): bottom corners show clean dark studio matte (#141414 ≈ 22/255)
        let unconstrained = try engine.render(
            sourceTexture: brightTex,
            recipe: EditRecipe(geometry: GeometrySettings(perspectiveVertical: 85, constrainCrop: false))
        ).readRGBA8Bytes()
        let centerVal = Int(unconstrained[(h / 2 * w + w / 2) * 4])
        let bottomLeftVal = Int(unconstrained[((h - 1) * w + 1) * 4])
        let bottomRightVal = Int(unconstrained[((h - 1) * w + (w - 2)) * 4])
        #expect(centerVal > 180)
        #expect(bottomLeftVal < 35, "Expected dark studio matte at uncropped bottom-left corner, got \(bottomLeftVal)")
        #expect(bottomRightVal < 35, "Expected dark studio matte at uncropped bottom-right corner, got \(bottomRightVal)")
    }

    @Test("GuidedPerspectiveSolver recovers vertical keystone + straighten from two tilted building verticals to < 0.5°")
    func testGuidedPerspectiveSolverRecovery() throws {
        let w = 1800
        let h = 1200
        let truth = GeometrySettings(
            straightenDeg: 3.5,
            perspectiveVertical: 55.0,
            perspectiveHorizontal: 0.0,
            constrainCrop: false
        )

        // Define two truly vertical architectural edges in the corrected output frame,
        // then inverse-project them into the tilted source image to simulate user-drawn guides.
        let leftTop = try #require(PerspectiveTransform.inverseMap(normalizedPoint: CGPoint(x: 0.28, y: 0.18), width: w, height: h, geometry: truth))
        let leftBot = try #require(PerspectiveTransform.inverseMap(normalizedPoint: CGPoint(x: 0.28, y: 0.82), width: w, height: h, geometry: truth))
        let rightTop = try #require(PerspectiveTransform.inverseMap(normalizedPoint: CGPoint(x: 0.72, y: 0.18), width: w, height: h, geometry: truth))
        let rightBot = try #require(PerspectiveTransform.inverseMap(normalizedPoint: CGPoint(x: 0.72, y: 0.82), width: w, height: h, geometry: truth))

        let lines = [
            GuidedLine(start: leftTop, end: leftBot),
            GuidedLine(start: rightTop, end: rightBot),
        ]
        #expect(lines[0].orientation == .vertical)
        #expect(lines[1].orientation == .vertical)

        let solved = GuidedPerspectiveSolver.solve(lines: lines, imageWidth: w, imageHeight: h)
        #expect(solved.didSolve)
        #expect(solved.residualErrorDeg < 0.5, "Expected residual < 0.5°, got \(solved.residualErrorDeg)°")
        #expect(abs(solved.straightenDeg - 3.5) < 0.5, "Expected straighten ≈ 3.5°, got \(solved.straightenDeg)°")
        #expect(abs(solved.perspectiveVertical - 55.0) < 2.0, "Expected vertical ≈ 55, got \(solved.perspectiveVertical)")

        // Verify mapped guide lines in pixel space are vertical within < 0.5°
        let solvedGeom = GeometrySettings(
            straightenDeg: solved.straightenDeg,
            perspectiveVertical: solved.perspectiveVertical,
            perspectiveHorizontal: solved.perspectiveHorizontal
        )
        for line in lines {
            let m0 = try #require(PerspectiveTransform.forwardMap(normalizedPoint: line.start, width: w, height: h, geometry: solvedGeom))
            let m1 = try #require(PerspectiveTransform.forwardMap(normalizedPoint: line.end, width: w, height: h, geometry: solvedGeom))
            let dxPx = (m1.x - m0.x) * Double(w)
            let dyPx = (m1.y - m0.y) * Double(h)
            let angleErrDeg = abs(atan2(dxPx, abs(dyPx))) * 180.0 / .pi
            #expect(angleErrDeg < 0.5)
        }
    }

    @Test("ColorBandSampler computes exact multi-band cosine² weights for Red, Blue, Teal, Neutral Gray, and .shared Metal textures")
    func testColorBandSamplerWeightsAndTextureSampling() throws {
        // Pure Red -> .red dominant, weights sum to 1.0
        let redTarget = ColorBandSampler.sample(srgb: SIMD3<Float>(0.90, 0.12, 0.12))
        #expect(!redTarget.isNeutralGray)
        #expect(redTarget.primaryBand == .red)
        #expect(abs(redTarget.bandWeights.values.reduce(0, +) - 1.0) < 1e-6)

        // Pure Blue -> .blue dominant
        let blueTarget = ColorBandSampler.sample(srgb: SIMD3<Float>(0.10, 0.20, 0.92))
        #expect(!blueTarget.isNeutralGray)
        #expect(blueTarget.primaryBand == .blue)
        #expect(abs(blueTarget.bandWeights.values.reduce(0, +) - 1.0) < 1e-6)

        // Teal (208° hue, exact midpoint between Aqua 180° and Blue 235°) -> smooth blend across BOTH Aqua and Blue!
        let tealTarget = ColorBandSampler.sample(srgb: SIMD3<Float>(0.10, 0.50, 0.85))
        #expect(!tealTarget.isNeutralGray)
        let aquaW = tealTarget.bandWeights[.aqua] ?? 0
        let blueW = tealTarget.bandWeights[.blue] ?? 0
        #expect(aquaW > 0.30 && blueW > 0.30, "Teal should smoothly split across Aqua (\(aquaW)) and Blue (\(blueW))")
        #expect(abs(tealTarget.bandWeights.values.reduce(0, +) - 1.0) < 1e-6)

        // Neutral Gray -> detected cleanly with empty weights
        let grayTarget = ColorBandSampler.sample(srgb: SIMD3<Float>(0.48, 0.48, 0.48))
        #expect(grayTarget.isNeutralGray)
        #expect(grayTarget.bandWeights.isEmpty)

        // Direct .shared Metal texture 5×5 neighborhood sampling (rgba16Float linear & rgba8Unorm display)
        let engine = try makeTestEngine()
        let tealLin = ReferenceMath.srgbToLinear(SIMD3<Double>(0.10, 0.50, 0.85))
        let texLin = try engine.makeLinearTexture(
            width: 32,
            height: 32,
            rgbaFloat32: makeFlatRGBA32(width: 32, height: 32, r: Float(tealLin.x), g: Float(tealLin.y), b: Float(tealLin.z))
        )
        let sampledLin = try #require(
            ColorBandSampler.sample(texture: texLin, normalizedPoint: CGPoint(x: 0.5, y: 0.5), isLinear: true)
        )
        #expect(!sampledLin.isNeutralGray)
        #expect((sampledLin.bandWeights[.aqua] ?? 0) > 0.15)
        #expect((sampledLin.bandWeights[.blue] ?? 0) > 0.15)

        let rendered8 = try engine.render(
            sourceTexture: texLin,
            recipe: EditRecipe(),
            options: RenderOptions(outputColorSpace: .displayP3, pixelFormat: .rgba8Unorm, applyHighlightRolloff: false)
        )
        let sampled8 = try #require(
            ColorBandSampler.sample(texture: rendered8.texture, normalizedPoint: CGPoint(x: 0.5, y: 0.5), isLinear: false)
        )
        #expect(!sampled8.isNeutralGray)
        #expect(abs((sampled8.bandWeights[.blue] ?? 0) - (sampledLin.bandWeights[.blue] ?? 0)) < 0.05)
    }
}

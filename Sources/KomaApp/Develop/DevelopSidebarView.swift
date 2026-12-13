import KomaCore
import KomaMetal
import SwiftUI

/// Unified scrollable right Develop sidebar organizing all 8 collapsible studio cards
/// (`specification.md` §6.2) with plain-English tooltips and Milestone 5 delta badges.
struct DevelopSidebarView: View {
    @Bindable var model: StudioModel

    // Card expansion states
    @UIState private var expandHistogram = true
    @UIState private var expandFilmLook = true
    @UIState private var expandLight = true
    @UIState private var expandColor = true
    @UIState private var expandToneCurve = false
    @UIState private var expandHSL = false
    @UIState private var expandDetail = true
    @UIState private var expandCrop = false

    @UIState private var selectedHSLBand: HSLBand = .red

    private var recipe: EditRecipe { model.displayedRecipe }

    var body: some View {
        VStack(spacing: 0) {
            // Top sidebar header with Undo/Redo/Snapshots/Reset actions
            HStack(spacing: 6) {
                Text("DEVELOP")
                    .font(KomaTheme.sectionTitleFont)
                    .tracking(0.8)
                    .foregroundStyle(KomaTheme.textSecondary)

                Spacer()

                Button {
                    model.undo()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 11))
                }
                .buttonStyle(.plain)
                .foregroundStyle(model.canUndo ? KomaTheme.textPrimary : KomaTheme.textMuted)
                .disabled(!model.canUndo)
                .help(model.undoLabel.map { "Undo: \($0) (⌘Z)" } ?? "Undo (⌘Z)")

                Button {
                    model.redo()
                } label: {
                    Image(systemName: "arrow.uturn.forward")
                        .font(.system(size: 11))
                }
                .buttonStyle(.plain)
                .foregroundStyle(model.canRedo ? KomaTheme.textPrimary : KomaTheme.textMuted)
                .disabled(!model.canRedo)
                .help(model.redoLabel.map { "Redo: \($0) (⇧⌘Z)" } ?? "Redo (⇧⌘Z)")

                Divider().frame(height: 12)

                Button {
                    model.showSnapshotSheet = true
                } label: {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 11))
                        .foregroundStyle(KomaTheme.textSecondary)
                }
                .buttonStyle(.plain)
                .disabled(model.activeEntry == nil)
                .help("Manage Snapshots")

                Button {
                    model.showSavePresetSheet = true
                } label: {
                    Image(systemName: "square.and.arrow.down")
                        .font(.system(size: 11))
                        .foregroundStyle(KomaTheme.textSecondary)
                }
                .buttonStyle(.plain)
                .disabled(model.activeEntry == nil)
                .help("Save Recipe as Preset")

                Button {
                    model.resetActiveRecipe()
                } label: {
                    Text("Reset")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(KomaTheme.textSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(KomaTheme.controlBackground, in: RoundedRectangle(cornerRadius: 4))
                }
                .buttonStyle(.plain)
                .disabled(model.activeEntry == nil)
                .help("Reset all adjustments to neutral")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(KomaTheme.panelBackground)
            .overlay(
                Rectangle().frame(height: 1).foregroundStyle(KomaTheme.hairline),
                alignment: .bottom
            )

            // Unified scrollable cards
            ScrollView {
                LazyVStack(spacing: 0) {
                    // 1. Histogram & Camera Info
                    CollapsibleStudioCard(
                        title: "Histogram & Camera",
                        systemImage: "chart.bar.xaxis",
                        isExpanded: $expandHistogram
                    ) {
                        HistogramCameraCardContent(model: model)
                    }

                    // 2. Film Look
                    CollapsibleStudioCard(
                        title: "Film Look",
                        systemImage: "film.stack",
                        hasChanges: hasAnyFieldPrefix(["film_sim.", "white_balance.fuji_wb_", "color.color_chrome", "detail.grain_"]),
                        resetAction: {
                            model.performAtomicEdit(label: "Reset Film Look") { r in
                                r.filmSim = FilmSimSettings()
                                r.whiteBalance.fujiWbR = 0
                                r.whiteBalance.fujiWbB = 0
                                r.color.colorChrome = .off
                                r.detail.grainStrength = 0
                                r.detail.grainSize = .fine
                            }
                        },
                        isExpanded: $expandFilmLook
                    ) {
                        filmLookCardContent
                    }

                    // 3. Light & Tone
                    CollapsibleStudioCard(
                        title: "Light & Tone",
                        systemImage: "sun.max",
                        hasChanges: hasAnyFieldPrefix(["light."]),
                        resetAction: {
                            model.performAtomicEdit(label: "Reset Light & Tone") { r in
                                r.light = LightSettings()
                            }
                        },
                        isExpanded: $expandLight
                    ) {
                        lightCardContent
                    }

                    // 4. Color
                    CollapsibleStudioCard(
                        title: "Color",
                        systemImage: "paintpalette",
                        hasChanges: hasAnyFieldPrefix(["white_balance.temp_shift", "white_balance.tint", "color.vibrance", "color.saturation"]),
                        resetAction: {
                            model.performAtomicEdit(label: "Reset Color") { r in
                                r.whiteBalance.tempShift = 0
                                r.whiteBalance.tint = 0
                                r.color.vibrance = 0
                                r.color.saturation = 0
                            }
                        },
                        isExpanded: $expandColor
                    ) {
                        colorCardContent
                    }

                    // 5. Tone Curve
                    CollapsibleStudioCard(
                        title: "Tone Curve",
                        systemImage: "point.topleft.down.curvedto.point.bottomright.up",
                        hasChanges: hasAnyFieldPrefix(["tone_curve."]),
                        resetAction: {
                            model.performAtomicEdit(label: "Reset Tone Curve") { r in
                                r.toneCurve = ToneCurveSettings()
                            }
                        },
                        isExpanded: $expandToneCurve
                    ) {
                        ToneCurveEditorView(
                            settings: recipe.toneCurve,
                            histogram: model.liveHistogram,
                            isProposalModified: hasAnyFieldPrefix(["tone_curve."]),
                            onChanged: { newCurve in
                                model.updateDisplayedRecipe { $0.toneCurve = newCurve }
                            },
                            onEditingBegan: { model.beginEditSession(label: "Tone Curve") },
                            onEditingEnded: { model.commitEditSession() }
                        )
                    }

                    // 6. HSL Color Mixer
                    CollapsibleStudioCard(
                        title: "HSL Color Mixer",
                        systemImage: "circle.hexagongrid",
                        hasChanges: hasAnyFieldPrefix(["hsl."]),
                        resetAction: {
                            model.performAtomicEdit(label: "Reset HSL Mixer") { r in
                                r.hsl = [:]
                            }
                        },
                        isExpanded: $expandHSL
                    ) {
                        hslCardContent
                    }

                    // 7. Detail & Optics
                    CollapsibleStudioCard(
                        title: "Detail & Optics",
                        systemImage: "sparkles.rectangle.stack",
                        hasChanges: hasAnyFieldPrefix(["detail.clarity", "detail.sharpening", "detail.vignette"]),
                        resetAction: {
                            model.performAtomicEdit(label: "Reset Detail") { r in
                                r.detail.clarity = 0
                                r.detail.sharpening = 0
                                r.detail.vignette = 0
                            }
                        },
                        isExpanded: $expandDetail
                    ) {
                        detailCardContent
                    }

                    // 8. Crop & Straighten
                    CollapsibleStudioCard(
                        title: "Crop & Straighten",
                        systemImage: "crop.rotate",
                        hasChanges: hasAnyFieldPrefix(["geometry."]),
                        resetAction: {
                            model.performAtomicEdit(label: "Reset Geometry") { r in
                                r.geometry = GeometrySettings()
                            }
                        },
                        isExpanded: $expandCrop
                    ) {
                        cropCardContent
                    }
                }
            }
            .disabled(model.activeEntry == nil)
        }
        .frame(width: 318)
        .background(KomaTheme.panelBackground)
        .overlay(
            Rectangle().frame(width: 1).foregroundStyle(KomaTheme.hairline),
            alignment: .leading
        )
    }

    // MARK: - Card 2: Film Look

    private var filmLookCardContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Live Film Simulation Thumbnail Strip
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    if model.activeChangedFields.contains("film_sim.profile_id") {
                        Circle().fill(KomaTheme.amber).frame(width: 5, height: 5)
                    }
                    Text("Film Simulation")
                        .font(KomaTheme.controlLabelFont)
                        .foregroundStyle(KomaTheme.textSecondary)
                    Spacer()
                    if let badge = model.deltaBadge(for: "film_sim.profile_id", formattedDelta: { _, prop in
                        prop.filmSim.profileId?.replacingOccurrences(of: "_", with: " ").capitalized ?? "Neutral"
                    }) {
                        Text(badge.text)
                            .font(.system(size: 9, weight: .bold, design: .rounded))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(KomaTheme.amber, in: Capsule())
                    }
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        filmSimTile(profileId: nil, name: "Neutral", image: model.filmSimPreviews["__none__"])
                        ForEach(model.filmProfiles) { profile in
                            filmSimTile(
                                profileId: profile.profileId,
                                name: shortFilmSimName(profile.name),
                                image: model.filmSimPreviews[profile.profileId]
                            )
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
            .help("3D .cube LUT Film Simulation evaluated via tetrahedral interpolation on GPU.")

            // LUT Strength
            if recipe.filmSim.profileId != nil {
                LabeledSlider(
                    label: "Profile Strength",
                    value: recipe.filmSim.strength * 100.0,
                    range: 0...100,
                    defaultValue: 100,
                    format: { String(format: "%.0f%%", $0) },
                    helpText: "Blends between the neutral linear render (0%) and full 3D LUT Film Simulation (100%).",
                    deltaBadge: numericDeltaBadge("film_sim.strength", suffix: "%", scale: 100.0, decimals: 0) { $0.filmSim.strength },
                    onChanged: { val in
                        model.updateDisplayedRecipe { $0.filmSim.strength = val / 100.0 }
                    },
                    onEditingBegan: { model.beginEditSession(label: "Film Simulation Strength") },
                    onEditingEnded: { model.commitEditSession() }
                )
            }

            // Color Chrome Effect
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    if model.activeChangedFields.contains("color.color_chrome") {
                        Circle().fill(KomaTheme.amber).frame(width: 5, height: 5)
                    }
                    Text("Color Chrome Effect")
                        .font(KomaTheme.controlLabelFont)
                        .foregroundStyle(KomaTheme.textSecondary)
                    Spacer()
                    if let badge = model.deltaBadge(for: "color.color_chrome", formattedDelta: { _, prop in
                        prop.color.colorChrome.rawValue.capitalized
                    }) {
                        Text(badge.text)
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(KomaTheme.amber, in: Capsule())
                    }
                }
                Picker("Color Chrome", selection: Binding(
                    get: { recipe.color.colorChrome },
                    set: { newVal in
                        model.performAtomicEdit(label: "Color Chrome: \(newVal.rawValue.capitalized)") {
                            $0.color.colorChrome = newVal
                        }
                    }
                )) {
                    Text("Off").tag(ColorChromeLevel.off)
                    Text("Weak").tag(ColorChromeLevel.weak)
                    Text("Strong").tag(ColorChromeLevel.strong)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            .help("Fujifilm Color Chrome deepens luminance and richness in highly saturated tones without clipping.")

            // Film Grain Strength + Size
            LabeledSlider(
                label: "Film Grain",
                value: recipe.detail.grainStrength,
                range: 0...100,
                defaultValue: 0,
                format: { String(format: "%.0f", $0) },
                helpText: "Procedural Fujifilm-style luminance-weighted organic film grain (stronger in midtones, softer in highlights).",
                deltaBadge: numericDeltaBadge("detail.grain_strength") { $0.detail.grainStrength },
                onChanged: { val in
                    model.updateDisplayedRecipe { $0.detail.grainStrength = val }
                },
                onEditingBegan: { model.beginEditSession(label: "Film Grain") },
                onEditingEnded: { model.commitEditSession() }
            )

            if recipe.detail.grainStrength > 0.5 {
                HStack {
                    Text("Grain Size")
                        .font(KomaTheme.controlLabelFont)
                        .foregroundStyle(KomaTheme.textSecondary)
                    Spacer()
                    Picker("Grain Size", selection: Binding(
                        get: { recipe.detail.grainSize },
                        set: { newSize in
                            model.performAtomicEdit(label: "Grain Size") { $0.detail.grainSize = newSize }
                        }
                    )) {
                        Text("Fine").tag(GrainSize.fine)
                        Text("Coarse").tag(GrainSize.coarse)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 140)
                }
            }

            Divider().background(KomaTheme.hairline)

            // 2D Fuji WB Shift Grid
            FujiWBGridView(
                redShift: recipe.whiteBalance.fujiWbR,
                blueShift: recipe.whiteBalance.fujiWbB,
                baseRedShift: model.activeProposal != nil ? model.activeRecipe.whiteBalance.fujiWbR : nil,
                baseBlueShift: model.activeProposal != nil ? model.activeRecipe.whiteBalance.fujiWbB : nil,
                isProposalModified: model.activeChangedFields.contains("white_balance.fuji_wb_r")
                    || model.activeChangedFields.contains("white_balance.fuji_wb_b"),
                onChanged: { r, b in
                    model.updateDisplayedRecipe {
                        $0.whiteBalance.fujiWbR = r
                        $0.whiteBalance.fujiWbB = b
                    }
                },
                onEditingBegan: { model.beginEditSession(label: "Fuji WB Shift") },
                onEditingEnded: { model.commitEditSession() }
            )
        }
    }

    private func filmSimTile(profileId: String?, name: String, image: NSImage?) -> some View {
        let isSelected = (recipe.filmSim.profileId?.lowercased() == profileId?.lowercased())
        return Button {
            model.performAtomicEdit(label: "Film Sim: \(name)") { r in
                r.filmSim.profileId = profileId
                if profileId != nil && r.filmSim.strength < 0.05 {
                    r.filmSim.strength = 1.0
                }
            }
        } label: {
            VStack(spacing: 3) {
                ZStack {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color(hex: 0x161616))
                    if let image {
                        Image(nsImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: 68, height: 46)
                            .clipped()
                            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    } else {
                        Image(systemName: "film")
                            .font(.system(size: 14))
                            .foregroundStyle(KomaTheme.textMuted)
                    }
                }
                .frame(width: 68, height: 46)
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(isSelected ? KomaTheme.emerald : KomaTheme.hairline, lineWidth: isSelected ? 2 : 1)
                )

                Text(name)
                    .font(.system(size: 9, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? KomaTheme.emerald : KomaTheme.textSecondary)
                    .lineLimit(1)
                    .frame(width: 68)
            }
        }
        .buttonStyle(.plain)
    }

    private func shortFilmSimName(_ raw: String) -> String {
        raw.replacingOccurrences(of: "Koma ", with: "")
            .replacingOccurrences(of: " (Inspired)", with: "")
            .replacingOccurrences(of: "-Inspired", with: "")
    }

    // MARK: - Card 3: Light & Tone

    private var lightCardContent: some View {
        VStack(spacing: 8) {
            LabeledSlider(
                label: "Exposure",
                value: recipe.light.exposure,
                range: -5.0...5.0,
                defaultValue: 0.0,
                step: 0.05,
                format: { String(format: "%+.2f EV", $0) },
                helpText: "Adjusts overall brightness in linear light (measured in EV stops, preserving highlight headroom).",
                deltaBadge: numericDeltaBadge("light.exposure", suffix: " EV", decimals: 2) { $0.light.exposure },
                onChanged: { v in model.updateDisplayedRecipe { $0.light.exposure = v } },
                onEditingBegan: { model.beginEditSession(label: "Exposure") },
                onEditingEnded: { model.commitEditSession() }
            )
            LabeledSlider(
                label: "Contrast",
                value: recipe.light.contrast,
                range: -100...100,
                defaultValue: 0,
                helpText: "Pivoted S-curve contrast around mid-gray.",
                deltaBadge: numericDeltaBadge("light.contrast") { $0.light.contrast },
                onChanged: { v in model.updateDisplayedRecipe { $0.light.contrast = v } },
                onEditingBegan: { model.beginEditSession(label: "Contrast") },
                onEditingEnded: { model.commitEditSession() }
            )
            LabeledSlider(
                label: "Highlights",
                value: recipe.light.highlights,
                range: -100...100,
                defaultValue: 0,
                helpText: "Recovers bright sky/specular details (negative) or adds sparkle (positive).",
                deltaBadge: numericDeltaBadge("light.highlights") { $0.light.highlights },
                onChanged: { v in model.updateDisplayedRecipe { $0.light.highlights = v } },
                onEditingBegan: { model.beginEditSession(label: "Highlights") },
                onEditingEnded: { model.commitEditSession() }
            )
            LabeledSlider(
                label: "Shadows",
                value: recipe.light.shadows,
                range: -100...100,
                defaultValue: 0,
                helpText: "Lifts detail in dark areas (positive) or deepens shadow drama (negative).",
                deltaBadge: numericDeltaBadge("light.shadows") { $0.light.shadows },
                onChanged: { v in model.updateDisplayedRecipe { $0.light.shadows = v } },
                onEditingBegan: { model.beginEditSession(label: "Shadows") },
                onEditingEnded: { model.commitEditSession() }
            )
            LabeledSlider(
                label: "Whites",
                value: recipe.light.whites,
                range: -100...100,
                defaultValue: 0,
                helpText: "Sets the upper white point of the image.",
                deltaBadge: numericDeltaBadge("light.whites") { $0.light.whites },
                onChanged: { v in model.updateDisplayedRecipe { $0.light.whites = v } },
                onEditingBegan: { model.beginEditSession(label: "Whites") },
                onEditingEnded: { model.commitEditSession() }
            )
            LabeledSlider(
                label: "Blacks",
                value: recipe.light.blacks,
                range: -100...100,
                defaultValue: 0,
                helpText: "Sets the deepest black point or lifts blacks for a matte film look.",
                deltaBadge: numericDeltaBadge("light.blacks") { $0.light.blacks },
                onChanged: { v in model.updateDisplayedRecipe { $0.light.blacks = v } },
                onEditingBegan: { model.beginEditSession(label: "Blacks") },
                onEditingEnded: { model.commitEditSession() }
            )
        }
    }

    // MARK: - Card 4: Color

    private var colorCardContent: some View {
        VStack(spacing: 8) {
            LabeledSlider(
                label: "Temperature",
                value: recipe.whiteBalance.tempShift,
                range: -4000...4000,
                defaultValue: 0,
                step: 25,
                format: { String(format: "%+.0f K", $0) },
                helpText: "Shifts white balance cooler/bluer (negative) or warmer/golden (positive).",
                deltaBadge: numericDeltaBadge("white_balance.temp_shift", suffix: "K") { $0.whiteBalance.tempShift },
                trackGradient: LinearGradient(
                    colors: [Color.blue.opacity(0.65), Color.gray.opacity(0.25), Color.orange.opacity(0.7)],
                    startPoint: .leading,
                    endPoint: .trailing
                ),
                onChanged: { v in model.updateDisplayedRecipe { $0.whiteBalance.tempShift = v } },
                onEditingBegan: { model.beginEditSession(label: "Temperature") },
                onEditingEnded: { model.commitEditSession() }
            )
            LabeledSlider(
                label: "Tint",
                value: recipe.whiteBalance.tint,
                range: -100...100,
                defaultValue: 0,
                helpText: "Adjusts green (negative) vs. magenta (positive) white balance tint.",
                deltaBadge: numericDeltaBadge("white_balance.tint") { $0.whiteBalance.tint },
                trackGradient: LinearGradient(
                    colors: [Color.green.opacity(0.6), Color.gray.opacity(0.25), Color.pink.opacity(0.65)],
                    startPoint: .leading,
                    endPoint: .trailing
                ),
                onChanged: { v in model.updateDisplayedRecipe { $0.whiteBalance.tint = v } },
                onEditingBegan: { model.beginEditSession(label: "Tint") },
                onEditingEnded: { model.commitEditSession() }
            )
            LabeledSlider(
                label: "Vibrance",
                value: recipe.color.vibrance,
                range: -100...100,
                defaultValue: 0,
                helpText: "Boosts muted colors while protecting skin tones and already-saturated hues.",
                deltaBadge: numericDeltaBadge("color.vibrance") { $0.color.vibrance },
                onChanged: { v in model.updateDisplayedRecipe { $0.color.vibrance = v } },
                onEditingBegan: { model.beginEditSession(label: "Vibrance") },
                onEditingEnded: { model.commitEditSession() }
            )
            LabeledSlider(
                label: "Saturation",
                value: recipe.color.saturation,
                range: -100...100,
                defaultValue: 0,
                helpText: "Uniformly increases or decreases color intensity across all hues.",
                deltaBadge: numericDeltaBadge("color.saturation") { $0.color.saturation },
                onChanged: { v in model.updateDisplayedRecipe { $0.color.saturation = v } },
                onEditingBegan: { model.beginEditSession(label: "Saturation") },
                onEditingEnded: { model.commitEditSession() }
            )
        }
    }

    // MARK: - Card 6: HSL Color Mixer

    private var hslCardContent: some View {
        let bandKey = selectedHSLBand.rawValue
        let adj = recipe.hsl[bandKey] ?? HSLBandAdjustment()

        return VStack(alignment: .leading, spacing: 10) {
            // 8 Hue Pills
            HStack(spacing: 4) {
                ForEach(HSLBand.allCases, id: \.self) { band in
                    let isSelected = (band == selectedHSLBand)
                    let isEdited = !(recipe.hsl[band.rawValue]?.isNeutral ?? true)
                    let isProposed = hasAnyFieldPrefix(["hsl.\(band.rawValue)."])

                    Button {
                        selectedHSLBand = band
                    } label: {
                        VStack(spacing: 3) {
                            Circle()
                                .fill(hslSwatchColor(band))
                                .frame(width: isSelected ? 18 : 14, height: isSelected ? 18 : 14)
                                .overlay(
                                    Circle().stroke(isSelected ? Color.white : Color.clear, lineWidth: 1.5)
                                )
                            Circle()
                                .fill(isProposed ? KomaTheme.amber : (isEdited ? KomaTheme.emerald : Color.clear))
                                .frame(width: 4, height: 4)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: 5)
                                .fill(isSelected ? KomaTheme.controlBackground : Color.clear)
                        )
                    }
                    .buttonStyle(.plain)
                    .help(band.rawValue.capitalized)
                }
            }

            HStack {
                Text(selectedHSLBand.rawValue.capitalized)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(hslSwatchColor(selectedHSLBand))
                Spacer()
                if !adj.isNeutral {
                    Button("Reset Band") {
                        model.performAtomicEdit(label: "Reset HSL \(selectedHSLBand.rawValue.capitalized)") { r in
                            r.hsl.removeValue(forKey: bandKey)
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10))
                    .foregroundStyle(KomaTheme.textMuted)
                }
            }

            LabeledSlider(
                label: "Hue",
                value: adj.hue,
                range: -100...100,
                defaultValue: 0,
                helpText: "Shifts the tint of \(selectedHSLBand.rawValue) tones toward neighboring hues.",
                deltaBadge: numericDeltaBadge("hsl.\(bandKey).hue") { $0.hsl[bandKey]?.hue ?? 0 },
                onChanged: { v in updateHSL(band: bandKey) { $0.hue = v } },
                onEditingBegan: { model.beginEditSession(label: "HSL \(selectedHSLBand.rawValue.capitalized) Hue") },
                onEditingEnded: { model.commitEditSession() }
            )
            LabeledSlider(
                label: "Saturation",
                value: adj.saturation,
                range: -100...100,
                defaultValue: 0,
                helpText: "Adjusts color intensity specifically for \(selectedHSLBand.rawValue) hues.",
                deltaBadge: numericDeltaBadge("hsl.\(bandKey).saturation") { $0.hsl[bandKey]?.saturation ?? 0 },
                onChanged: { v in updateHSL(band: bandKey) { $0.saturation = v } },
                onEditingBegan: { model.beginEditSession(label: "HSL \(selectedHSLBand.rawValue.capitalized) Saturation") },
                onEditingEnded: { model.commitEditSession() }
            )
            LabeledSlider(
                label: "Luminance",
                value: adj.luminance,
                range: -100...100,
                defaultValue: 0,
                helpText: "Brightens or darkens \(selectedHSLBand.rawValue) hues (e.g., darkening blue skies).",
                deltaBadge: numericDeltaBadge("hsl.\(bandKey).luminance") { $0.hsl[bandKey]?.luminance ?? 0 },
                onChanged: { v in updateHSL(band: bandKey) { $0.luminance = v } },
                onEditingBegan: { model.beginEditSession(label: "HSL \(selectedHSLBand.rawValue.capitalized) Luminance") },
                onEditingEnded: { model.commitEditSession() }
            )
        }
    }

    private func updateHSL(band: String, _ mutate: (inout HSLBandAdjustment) -> Void) {
        model.updateDisplayedRecipe { r in
            var adj = r.hsl[band] ?? HSLBandAdjustment()
            mutate(&adj)
            if adj.isNeutral {
                r.hsl.removeValue(forKey: band)
            } else {
                r.hsl[band] = adj
            }
        }
    }

    private func hslSwatchColor(_ band: HSLBand) -> Color {
        switch band {
        case .red: return Color(hex: 0xE5484D)
        case .orange: return Color(hex: 0xF76B15)
        case .yellow: return Color(hex: 0xF5D90A)
        case .green: return Color(hex: 0x46A758)
        case .aqua: return Color(hex: 0x12A594)
        case .blue: return Color(hex: 0x0090FF)
        case .purple: return Color(hex: 0x8E4EC6)
        case .magenta: return Color(hex: 0xD6409F)
        }
    }

    // MARK: - Card 7: Detail & Optics

    private var detailCardContent: some View {
        VStack(spacing: 8) {
            LabeledSlider(
                label: "Clarity",
                value: recipe.detail.clarity,
                range: -100...100,
                defaultValue: 0,
                helpText: "Edge-aware midtone local contrast via bilateral GPU filter.",
                deltaBadge: numericDeltaBadge("detail.clarity") { $0.detail.clarity },
                onChanged: { v in model.updateDisplayedRecipe { $0.detail.clarity = v } },
                onEditingBegan: { model.beginEditSession(label: "Clarity") },
                onEditingEnded: { model.commitEditSession() }
            )
            LabeledSlider(
                label: "Sharpening",
                value: recipe.detail.sharpening,
                range: 0...100,
                defaultValue: 0,
                format: { String(format: "%.0f", $0) },
                helpText: "Luminance-only X-Trans-safe sharpening with edge threshold to prevent Fujifilm worm artifacts.",
                deltaBadge: numericDeltaBadge("detail.sharpening") { $0.detail.sharpening },
                onChanged: { v in model.updateDisplayedRecipe { $0.detail.sharpening = v } },
                onEditingBegan: { model.beginEditSession(label: "Sharpening") },
                onEditingEnded: { model.commitEditSession() }
            )
            LabeledSlider(
                label: "Vignette",
                value: recipe.detail.vignette,
                range: -100...100,
                defaultValue: 0,
                helpText: "Darkens (negative) or brightens (positive) the corners to draw focus to the center.",
                deltaBadge: numericDeltaBadge("detail.vignette") { $0.detail.vignette },
                onChanged: { v in model.updateDisplayedRecipe { $0.detail.vignette = v } },
                onEditingBegan: { model.beginEditSession(label: "Vignette") },
                onEditingEnded: { model.commitEditSession() }
            )

            Divider().background(KomaTheme.hairline)

            Toggle(isOn: Binding(
                get: { model.lensCorrectionEnabled },
                set: { model.setLensCorrection($0) }
            )) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("RAW Lens Correction")
                        .font(KomaTheme.controlLabelFont)
                        .foregroundStyle(KomaTheme.textPrimary)
                    Text("Applies embedded Fujifilm distortion & CA profile")
                        .font(.system(size: 9))
                        .foregroundStyle(KomaTheme.textMuted)
                }
            }
            .toggleStyle(.switch)
            .controlSize(.mini)
            .disabled(model.activeEntry?.fileType != .raw)
            .help("Uses Apple CIRAWFilter's built-in lens profile for Fujifilm X-mount lenses.")
        }
    }

    // MARK: - Card 8: Crop & Straighten

    private var cropCardContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                model.toggleCropMode()
            } label: {
                HStack {
                    Image(systemName: "crop")
                    Text(model.isCropMode ? "Finish Crop Overlay (C)" : "Edit Crop Overlay (C)")
                        .font(.system(size: 11, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .foregroundStyle(model.isCropMode ? Color.black : KomaTheme.textPrimary)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(model.isCropMode ? KomaTheme.emerald : KomaTheme.controlBackground)
                )
            }
            .buttonStyle(.plain)

            // Aspect ratio pills
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 56), spacing: 5)], spacing: 5) {
                ForEach(CropAspectPreset.allCases) { preset in
                    StudioPillButton(
                        title: preset.rawValue,
                        isActive: model.cropAspectPreset == preset,
                        activeColor: KomaTheme.emerald
                    ) {
                        model.cropAspectPreset = preset
                        if !model.isCropMode {
                            model.toggleCropMode()
                        }
                        applyAspectRatioPreset(preset)
                    }
                }
            }

            LabeledSlider(
                label: "Straighten",
                value: recipe.geometry.straightenDeg,
                range: -45...45,
                defaultValue: 0,
                step: 0.25,
                format: { String(format: "%+.1f°", $0) },
                helpText: "Rotates the horizon with automatic inscribed crop to avoid blank corners.",
                deltaBadge: numericDeltaBadge("geometry.straighten_deg", suffix: "°", decimals: 1) { $0.geometry.straightenDeg },
                onChanged: { v in model.updateDisplayedRecipe { $0.geometry.straightenDeg = v } },
                onEditingBegan: { model.beginEditSession(label: "Straighten") },
                onEditingEnded: { model.commitEditSession() }
            )

            // Rotate 90° & Flip buttons
            HStack(spacing: 6) {
                geomButton(icon: "rotate.left", label: "−90°") {
                    model.performAtomicEdit(label: "Rotate 90° CCW") { r in
                        r.geometry.rotate90 = (r.geometry.rotate90 + 270) % 360
                    }
                }
                geomButton(icon: "rotate.right", label: "+90°") {
                    model.performAtomicEdit(label: "Rotate 90° CW") { r in
                        r.geometry.rotate90 = (r.geometry.rotate90 + 90) % 360
                    }
                }
                geomButton(icon: "arrow.left.and.right.righttriangle.left.righttriangle.right", label: "Flip H", active: recipe.geometry.flipH) {
                    model.performAtomicEdit(label: "Flip Horizontal") { r in
                        r.geometry.flipH.toggle()
                    }
                }
                geomButton(icon: "arrow.up.and.down.righttriangle.up.righttriangle.down", label: "Flip V", active: recipe.geometry.flipV) {
                    model.performAtomicEdit(label: "Flip Vertical") { r in
                        r.geometry.flipV.toggle()
                    }
                }
            }
        }
    }

    private func geomButton(icon: String, label: String, active: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: icon)
                    .font(.system(size: 11))
                Text(label)
                    .font(.system(size: 9, weight: .medium))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 5)
            .foregroundStyle(active ? Color.black : KomaTheme.textPrimary)
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(active ? KomaTheme.emerald : KomaTheme.controlBackground)
            )
        }
        .buttonStyle(.plain)
    }

    private func applyAspectRatioPreset(_ preset: CropAspectPreset) {
        guard let source = model.activeSourceDecoded else { return }
        let dims = MetalRenderEngine.outputDimensions(
            sourceWidth: source.nativeWidth,
            sourceHeight: source.nativeHeight,
            geometry: GeometrySettings(
                crop: .full,
                straightenDeg: recipe.geometry.straightenDeg,
                rotate90: recipe.geometry.rotate90,
                flipH: recipe.geometry.flipH,
                flipV: recipe.geometry.flipV
            )
        )
        let imgAspect = Double(dims.width) / Double(max(1, dims.height))
        guard let targetAspect = preset.numericRatio(imageAspect: imgAspect) else { return }

        let normW: Double
        let normH: Double
        if targetAspect >= imgAspect {
            normW = 1.0
            normH = imgAspect / targetAspect
        } else {
            normH = 1.0
            normW = targetAspect / imgAspect
        }
        let centered = CropRect(
            x: (1.0 - normW) * 0.5,
            y: (1.0 - normH) * 0.5,
            width: normW,
            height: normH
        )
        model.performAtomicEdit(label: "Crop \(preset.rawValue)") { r in
            r.geometry.crop = centered
        }
    }

    // MARK: - Delta Badge Helpers

    private func hasAnyFieldPrefix(_ prefixes: [String]) -> Bool {
        guard !model.activeChangedFields.isEmpty else { return false }
        for field in model.activeChangedFields {
            for prefix in prefixes {
                if field == prefix || field.hasPrefix(prefix) {
                    return true
                }
            }
        }
        return false
    }

    private func numericDeltaBadge(
        _ fieldKey: String,
        suffix: String = "",
        scale: Double = 1.0,
        decimals: Int = 0,
        extract: (EditRecipe) -> Double
    ) -> ControlDeltaBadge? {
        model.deltaBadge(for: fieldKey) { base, prop in
            let delta = (extract(prop) - extract(base)) * scale
            guard abs(delta) > 1e-4 else { return nil }
            let fmt = "%+.\(decimals)f\(suffix)"
            return String(format: fmt, delta)
        }
    }
}

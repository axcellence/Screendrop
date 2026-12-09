//
//  AnnotationEditorModel.swift
//  Screendrop
//

import AppKit
import ImageIO
import Observation
import SwiftUI

/// The editor window's model.
///
/// Annotations themselves live in `engine` - the ported drawing-app editor - which owns the
/// document, the selection and the pointer state machine. This type keeps the things that are
/// Screendrop's rather than the engine's: the image being edited, the background recipe, crop, zoom
/// and the inspector's current style.
@MainActor
@Observable
final class AnnotationEditorModel {
    /// The shape engine. Not observable itself, so `revision` stands in for it.
    @ObservationIgnored let engine = AnnoEditor()
    /// Bumped on every engine change. Views read this to pick up edits the engine made.
    private(set) var revision = 0

    /// The display/history image being edited. Used to match the preview item
    /// and to locate the sidecar document.
    var sourceURL: URL?
    /// The untouched image the annotations are rendered on top of. When
    /// re-editing an existing document this is the preserved base image;
    /// otherwise it is the same as `sourceURL`.
    var baseImageURL: URL?
    var previewImage: NSImage?
    /// The preview image's pixels, for the canvas's redaction passes to sample.
    @ObservationIgnored private(set) var previewCGImage: CGImage?
    /// Whether the currently displayed `previewImage` is a downscaled copy of
    /// the source (low-resolution preview preference). Exports are unaffected.
    var isPreviewDownscaled = false
    var imageSize: CGSize = .zero

    var selectedTool: AnnotationTool = .rectangle
    var selectedSwatch: AnnotationSwatch = .red
    var strokeWidth: CGFloat = 4
    /// Whether new outlines and lines are hand-drawn rather than clean.
    var isHandDrawn = true
    /// The highlighter's own colour and size, kept apart from the pen's so switching between the
    /// two never drags a thin red pen setting onto a highlight or the reverse.
    var markerSwatch: AnnotationSwatch = .markerYellow
    var markerWidth: CGFloat = 24
    var redactionDensity: CGFloat = 0.55
    var backgroundSettings = AnnotationBackgroundSettings()
    var appliedBackgroundPresetID: AnnotationBackgroundPreset.ID?
    /// A fill shown on the canvas while the pointer rests on it in the
    /// background picker. Never saved or exported; picking it writes the
    /// settings.
    var previewBackground: AnnotationBackgroundStyle?
    var errorMessage: String?
    var isSmartRedacting = false
    var smartRedactionMessage: String?

    // MARK: Crop
    /// Whether the modal crop overlay is currently active.
    var isCropping = false
    /// The working crop selection in image pixels (top-left origin), on
    /// whole pixels. Only meaningful while `isCropping` is true.
    var cropPixelRect: CGRect = .zero
    /// The crop drag in progress (AnnotationEditorCrop.swift).
    var cropDrag: CropDrag?
    /// The aspect-ratio constraint applied while cropping.
    var cropAspect: CropAspectRatio = .freeform

    // MARK: Canvas growth
    /// Where the annotations sat when the last gesture or text edit ended. The canvas grows to
    /// hold these rather than the live shapes, so it never resizes under the pointer.
    private(set) var committedAnnotationExtents: [AnnotationInkExtent] = []
    @ObservationIgnored private var measuredShapes: [AnnoShape] = []
    @ObservationIgnored private var isBeginningInteraction = false
    @ObservationIgnored private var matchedEdgeColorCache: (url: URL, color: CGColor)?

    // MARK: Zoom & pan
    /// The rendered camera and active gesture are committed as one value.
    var canvasViewport = AnnotationCanvasViewport()
    /// Bumped when the viewport has been placed where the image already shows
    /// and should now animate to the fit; the canvas runs that animation.
    var canvasRevealID = 0
    /// While cropping, the image is fit with this much breathing room (in
    /// points) on every side so the crop resize handles - which are centered on
    /// the crop edges - never spill outside the interactive canvas bounds.
    static let cropHandleMargin: CGFloat = 26

    // Text style defaults (applied to new text, updated when selecting existing text)
    var textFontFamily: AnnoFontFamily = .handwriting
    var textFontSize: CGFloat = 48
    var textIsBold = true
    var textIsItalic = false
    var textIsUnderline = false
    var textAlignment: NSTextAlignment = .left

    /// A full snapshot of the editor's image state, captured before a crop so
    /// the operation can be undone/redone.
    private struct CropSnapshot {
        var baseImageURL: URL?
        var imageSize: CGSize
        var shapes: [AnnoShape]
        var bindings: [ArrowBinding]
    }

    private var cropUndoStack: [CropSnapshot] = []
    private var cropRedoStack: [CropSnapshot] = []
    private var ownedCropURLs: Set<URL> = []

    /// Longest-edge cap (in pixels) for the downscaled editing preview.
    private let previewImageMaxPixelSize: CGFloat = 2880
    @ObservationIgnored private var wallpaperCacheLease: BoundedCGImageCache.Lease?
    @ObservationIgnored private var smartRedactionTask: Task<Void, Never>?
    private var smartRedactionGeneration = UUID()

    init() {
        engine.onChange = { [weak self] in
            guard let self else { return }
            revision &+= 1
            settleCanvasExtents()
        }
    }

    // MARK: - Engine surface

    var shapes: [AnnoShape] { engine.shapes }
    var bindings: [ArrowBinding] { engine.document.bindings }
    var hasAnnotations: Bool { !engine.shapes.isEmpty }
    var selectionCount: Int { engine.selectedIds.count }
    var editingTextID: AnnoShapeID? { engine.editingTextId }

    var isTransformingExistingAnnotation: Bool {
        switch engine.interaction {
        case .translating, .resizing, .rotating, .draggingArrowHandle: true
        default: false
        }
    }

    /// Whether the drag in progress is an Option-drag carrying copies away.
    var isCopyingAnnotation: Bool {
        if case .translating(_, _, let copy) = engine.interaction { return copy != .none }
        return false
    }

    private var selectedShape: AnnoShape? {
        engine.selectedIds.count == 1 ? engine.selectedShapes.first : nil
    }

    var inspectedTool: AnnotationTool? {
        selectedShape?.tool
            ?? engine.selectedShapes.first?.tool
            ?? (selectedTool.createsAnnotation ? selectedTool : nil)
    }

    var isColorStyleAvailable: Bool { isStyleAvailable { $0.supportsColorStyle } }
    var isStrokeStyleAvailable: Bool { isStyleAvailable { $0.supportsStrokeStyle } }
    var isHandDrawnStyleAvailable: Bool { isStyleAvailable { $0.supportsHandDrawnStyle } }

    /// Whether the inspector is showing the highlighter's colour and size rather than the pen's.
    var isMarkerStyleActive: Bool { inspectedTool == .marker }
    var activeSwatch: AnnotationSwatch { isMarkerStyleActive ? markerSwatch : selectedSwatch }
    var activeStrokeWidth: CGFloat { isMarkerStyleActive ? markerWidth : strokeWidth }
    var isRedactionStyleAvailable: Bool { isStyleAvailable { $0.supportsRedactionDensityStyle } }

    var hasInspectorStyleControls: Bool {
        isTextStyleAvailable || isColorStyleAvailable || isStrokeStyleAvailable || isRedactionStyleAvailable
    }

    private func isStyleAvailable(_ supportsStyle: (AnnotationTool) -> Bool) -> Bool {
        let selected = engine.selectedShapes
        if selected.isEmpty {
            return inspectedTool.map(supportsStyle) ?? false
        }
        return selected.contains { supportsStyle($0.tool) }
    }

    // MARK: - Loading

    func load(url: URL?, dismiss: DismissAction) {
        cancelSmartRedaction()
        guard let url else {
            dismiss()
            return
        }

        wallpaperCacheLease = AnnotationBackgroundRenderer.beginWallpaperUse()
        removeOwnedCropFiles()
        applyAnnotationPreset()
        resetZoom()
        sourceURL = url

        let document = ScreenshotHistoryStore.shared.loadEditDocument(for: url)
        AnnoImageAssets.shared.registerContents(of: ScreenshotHistoryStore.assetsDirectoryURL(for: url))
        let candidateBaseURL = ScreenshotHistoryStore.baseImageURL(for: url)
        let renderSourceURL: URL
        // Background-only and crop-only edits still have a preserved base.
        // Reopening their composite would bake the previous styling into the
        // image and apply it again. Legacy v1 shapes remain raster-only.
        if let document, document.version >= 2,
           FileManager.default.fileExists(atPath: candidateBaseURL.path) {
            renderSourceURL = candidateBaseURL
            backgroundSettings = document.backgroundSettings
            appliedBackgroundPresetID = nil
        } else {
            renderSourceURL = url
            let presetStore = AnnotationBackgroundPresetStore.shared
            let activePreset = presetStore.activePreset
            backgroundSettings = document?.backgroundSettings ?? activePreset?.settings ?? AnnotationBackgroundSettings()
            appliedBackgroundPresetID = document == nil ? activePreset?.id : nil
        }

        baseImageURL = renderSourceURL
        imageSize = ScreenshotImageLoader.imageSize(at: renderSourceURL) ?? .zero
        previewImage = makePreviewImage(from: renderSourceURL)
        previewCGImage = previewImage?.cgImage(forProposedRect: nil, context: nil, hints: nil)

        engine.viewport = AnnoViewport(imageFrame: .zero, imageSize: imageSize)
        engine.replaceDocument(
            shapes: document?.shapes ?? [],
            bindings: document?.bindings ?? []
        )
        engine.tool = selectedTool

        isCropping = false
        cropPixelRect = .zero
        cropDrag = nil
        cropAspect = .freeform
        cropUndoStack = []
        cropRedoStack = []
        RedactionImageProcessor.removeAllCachedPreviewImages()
        errorMessage = nil
        smartRedactionMessage = nil

        if previewImage == nil || imageSize == .zero {
            errorMessage = "Unable to load screenshot."
        }

        markSaved()
    }

    private func makePreviewImage(from url: URL) -> NSImage? {
        if ScreendropPreferences.lowResolutionEditorPreview {
            isPreviewDownscaled = max(imageSize.width, imageSize.height) > previewImageMaxPixelSize
            return ScreenshotImageLoader.downsampledImage(at: url, maxPixelSize: previewImageMaxPixelSize)
        } else {
            isPreviewDownscaled = false
            return ScreenshotImageLoader.fullResolutionImage(at: url)
        }
    }

    func releaseEditorResources() {
        cancelSmartRedaction()
        wallpaperCacheLease = nil
        // A closed SwiftUI scene can outlive its window. Release decoded
        // pixels and edit history now instead of waiting for model deinit.
        // Pictures decode again for any other editor still drawing them.
        AnnoImageAssets.shared.releaseDecoded()
        savedSnapshot = nil
        sourceURL = nil
        baseImageURL = nil
        previewImage = nil
        previewCGImage = nil
        imageSize = .zero
        isPreviewDownscaled = false
        isCropping = false
        cropUndoStack.removeAll()
        cropRedoStack.removeAll()
        engine.replaceDocument(shapes: [])
        removeOwnedCropFiles()
        RedactionImageProcessor.removeAllCachedPreviewImages()
    }

    /// Renders the composite, writes the `.screendrop` sidecar, and repoints
    /// the editor at the preserved base image so continued edits don't re-bake
    /// annotations onto an already-composited picture. Returns nil when there
    /// is nothing to persist.
    ///
    /// This is the only thing that puts annotations on disk, so every route
    /// out of the editor - Done, Save, Upload, the close prompt - goes
    /// through it.
    private(set) var isCommitting = false

    @discardableResult
    func commitEdits() async throws -> URL? {
        guard !isCommitting else { throw CocoaError(.userCancelled) }
        guard let sourceURL = self.sourceURL else { return nil }
        isCommitting = true
        defer { isCommitting = false }
        var committedSnapshot = currentSnapshot()

        let baseURL = self.baseImageURL ?? sourceURL
        let shapes = self.shapes
        let bindings = self.bindings
        let backgroundSettings = self.backgroundSettings
        let hasContent = !shapes.isEmpty || backgroundSettings.hasRenderableContent || self.isCropped
        let hadDocument = ScreenshotHistoryStore.shared.hasEditDocument(for: sourceURL)

        // Nothing drawn and nothing previously saved: there is no work to lose.
        guard hasContent || hadDocument else {
            self.markSaved()
            return nil
        }

        let resultURL: URL
        if hasContent {
            let annotatedURL = try await AnnotationRenderer.renderToTemporaryFileInBackground(
                sourceURL: baseURL,
                shapes: shapes,
                backgroundSettings: backgroundSettings
            )
            let document = AnnotationDocument(
                shapes: shapes,
                bindings: bindings,
                background: backgroundSettings
            )
            resultURL = try ScreenshotHistoryStore.shared.commitAnnotations(
                displayURL: sourceURL,
                baseURL: baseURL,
                renderedURL: annotatedURL,
                document: document
            )
            self.baseImageURL = ScreenshotHistoryStore.baseImageURL(for: resultURL)
        } else {
            // All annotations were cleared on a previously-edited image:
            // restore the untouched original.
            resultURL = try ScreenshotHistoryStore.shared.removeAnnotations(displayURL: sourceURL)
            self.baseImageURL = resultURL
        }

        committedSnapshot.baseImageURL = self.baseImageURL
        savedSnapshot = committedSnapshot
        return resultURL
    }

    // MARK: - Unsaved changes

    /// Everything a commit would persist. The crop rides along as the base
    /// image URL, since cropping replaces the image the annotations render on
    /// rather than adding anything to the document.
    private struct EditSnapshot: Equatable {
        var baseImageURL: URL?
        var shapes: [AnnoShape]
        var bindings: [ArrowBinding]
        var background: StoredBackground
    }

    private var savedSnapshot: EditSnapshot?

    private func currentSnapshot() -> EditSnapshot {
        EditSnapshot(
            baseImageURL: baseImageURL,
            shapes: shapes,
            bindings: bindings,
            background: StoredBackground(backgroundSettings)
        )
    }

    /// Whether closing now would throw work away. The baseline is taken at the
    /// end of `load` rather than from an empty document, so a background
    /// preset applied automatically on open is not mistaken for a user edit.
    var hasUnsavedChanges: Bool {
        // The engine isn't observable; touching `revision` is what makes this
        // recompute when a shape is drawn, moved, or deleted.
        _ = revision
        guard sourceURL != nil, let savedSnapshot else { return false }
        return currentSnapshot() != savedSnapshot
    }

    /// Re-baselines after a successful commit, and at the end of a load.
    func markSaved() {
        savedSnapshot = currentSnapshot()
    }

    // MARK: - Pointer

    /// Keep the engine's camera in step with where the canvas is drawing the image.
    func updateViewport(imageFrame: CGRect) {
        engine.viewport = AnnoViewport(imageFrame: imageFrame, imageSize: imageSize)
    }

    private func pointer(at location: CGPoint) -> PointerInfo {
        let flags = NSEvent.modifierFlags
        let screenPoint = Vec(location)
        return PointerInfo(
            screenPoint: screenPoint,
            pagePoint: engine.screenToPage(screenPoint),
            shift: flags.contains(.shift),
            alt: flags.contains(.option),
            command: flags.contains(.command)
        )
    }

    func beginInteraction(at location: CGPoint, imageFrame: CGRect) {
        guard !isCropping else { return }
        updateViewport(imageFrame: imageFrame)
        // Every tool works anywhere: the canvas grows to hold what is drawn
        // outside it once the gesture ends. A press that commits text waits
        // too, so the canvas does not resize under the drag it starts.
        isBeginningInteraction = true
        engine.pointerDown(pointer(at: location))
        isBeginningInteraction = false
        selectedTool = engine.tool
        syncStyleFromSelection()
    }

    func updateInteraction(to location: CGPoint, imageFrame: CGRect) {
        guard !isCropping else { return }
        updateViewport(imageFrame: imageFrame)
        engine.pointerMove(pointer(at: location))
        selectedTool = engine.tool
    }

    func endInteraction(at location: CGPoint, imageFrame: CGRect) {
        guard !isCropping else { return }
        updateViewport(imageFrame: imageFrame)
        engine.pointerUp(pointer(at: location))
        selectedTool = engine.tool
        syncStyleFromSelection()
    }

    func hoveredAnnotation(at location: CGPoint, imageFrame: CGRect) -> AnnoShape? {
        updateViewport(imageFrame: imageFrame)
        return engine.hitShape(at: engine.screenToPage(Vec(location)))
    }

    /// Whether a selection handle sits under the pointer, so the canvas can show a resize cursor.
    func hoveredHandle(at location: CGPoint, imageFrame: CGRect) -> AnnoSelectionHandle? {
        updateViewport(imageFrame: imageFrame)
        return engine.handle(at: Vec(location))
    }

    // MARK: - Tools and style

    func selectTool(_ tool: AnnotationTool) {
        selectedTool = tool
        engine.tool = tool
        saveAnnotationPreset()
    }

    func setSwatch(_ swatch: AnnotationSwatch) {
        if isMarkerStyleActive {
            markerSwatch = swatch
            engine.currentMarkerSwatch = swatch
        } else {
            selectedSwatch = swatch
            engine.currentSwatch = swatch
        }
        saveAnnotationPreset()

        engine.applyStyleToSelection { shape in
            switch shape.kind {
            case var .geo(p): p.swatch = swatch; shape.kind = .geo(p)
            case var .draw(p): p.swatch = swatch; shape.kind = .draw(p)
            case var .arrow(p): p.swatch = swatch; shape.kind = .arrow(p)
            case var .text(p): p.swatch = swatch; shape.kind = .text(p)
            case var .numbered(p): p.swatch = swatch; shape.kind = .numbered(p)
            case .redaction, .highlight, .image: break
            }
        }
    }

    func setStrokeWidth(_ width: CGFloat) {
        if isMarkerStyleActive {
            markerWidth = width
            engine.currentMarkerWidth = Double(width)
        } else {
            strokeWidth = width
            engine.currentStrokeWidth = Double(width)
        }
        saveAnnotationPreset()

        let pageWidth = engine.pageStrokeWidth(Double(width))
        engine.applyStyleToSelection { shape in
            switch shape.kind {
            case var .geo(p): p.strokeWidth = pageWidth; shape.kind = .geo(p)
            case var .draw(p): p.strokeWidth = pageWidth; shape.kind = .draw(p)
            case var .arrow(p): p.strokeWidth = pageWidth; shape.kind = .arrow(p)
            default: break
            }
        }
    }

    /// Switch outlines and lines between hand-drawn and clean, for new shapes and the selection.
    func setHandDrawn(_ handDrawn: Bool) {
        isHandDrawn = handDrawn
        let dash: DashStyle = handDrawn ? .draw : .solid
        engine.currentDash = dash
        saveAnnotationPreset()

        engine.applyStyleToSelection { shape in
            switch shape.kind {
            case var .geo(p): p.dash = dash; shape.kind = .geo(p)
            case var .arrow(p): p.dash = dash; shape.kind = .arrow(p)
            default: break
            }
        }
    }

    func setRedactionDensity(_ density: CGFloat) {
        redactionDensity = density
        engine.currentRedactionDensity = Double(density)
        saveAnnotationPreset()

        engine.applyStyleToSelection { shape in
            if case var .redaction(p) = shape.kind {
                p.density = Double(density)
                shape.kind = .redaction(p)
            }
        }
    }

    /// Pull the inspector's values from whatever is selected, so selecting a shape shows its style.
    private func syncStyleFromSelection() {
        guard let shape = selectedShape else { return }
        if shape.isMarker {
            if let swatch = shape.swatch {
                markerSwatch = swatch
                engine.currentMarkerSwatch = swatch
            }
            if shape.strokeWidth > 0 {
                markerWidth = CGFloat(engine.sliderStrokeWidth(shape.strokeWidth))
                engine.currentMarkerWidth = Double(markerWidth)
            }
        } else {
            if let swatch = shape.swatch, shape.tool.supportsColorStyle {
                selectedSwatch = swatch
                engine.currentSwatch = swatch
            }
            if shape.tool.supportsStrokeStyle, shape.strokeWidth > 0 {
                strokeWidth = CGFloat(engine.sliderStrokeWidth(shape.strokeWidth))
                engine.currentStrokeWidth = Double(strokeWidth)
            }
        }
        if shape.tool.supportsHandDrawnStyle {
            let dash = shape.geoProps?.dash ?? shape.arrowProps?.dash ?? .solid
            isHandDrawn = dash == .draw
            engine.currentDash = isHandDrawn ? .draw : .solid
        }
        if let props = shape.redactionProps {
            redactionDensity = CGFloat(props.density)
            engine.currentRedactionDensity = props.density
        }
        if let props = shape.textProps {
            textFontFamily = props.fontFamily
            textFontSize = CGFloat(props.fontSize)
            textIsBold = props.isBold
            textIsItalic = props.isItalic
            textIsUnderline = props.isUnderline
            textAlignment = props.align.nsTextAlignment
        }
    }

    // MARK: - Editing commands

    func deleteSelectedAnnotation() {
        engine.deleteSelected()
    }

    func selectAllAnnotations() {
        selectedTool = .select
        engine.selectAll()
    }

    func nudgeSelection(dx: CGFloat, dy: CGFloat) {
        engine.nudgeSelected(dx: Double(dx), dy: Double(dy))
    }

    func commitTextEditing() {
        engine.stopEditingText()
    }

    func setText(_ text: String, for id: AnnoShapeID) {
        engine.updateEditingText(id, to: text)
    }

    func undo() {
        guard !isCropping else { return }
        if engine.canUndo {
            engine.undo()
            return
        }
        undoCrop()
    }

    func redo() {
        guard !isCropping else { return }
        if engine.canRedo {
            engine.redo()
            return
        }
        redoCrop()
    }

    // MARK: - Smart redaction

    func smartRedact(using tool: AnnotationTool) {
        guard tool.isRedactionTool,
              !isSmartRedacting,
              let recognitionURL = baseImageURL ?? sourceURL else {
            return
        }

        let loadedSourceURL = sourceURL
        isSmartRedacting = true
        smartRedactionMessage = nil

        let generation = UUID()
        smartRedactionGeneration = generation
        smartRedactionTask = Task { @MainActor [weak self] in
            let regions = await SmartRedactionRecognizer.sensitiveRegions(at: recognitionURL)

            guard !Task.isCancelled, let self, self.smartRedactionGeneration == generation else { return }
            self.smartRedactionTask = nil
            self.isSmartRedacting = false
            guard self.sourceURL == loadedSourceURL,
                  self.baseImageURL == recognitionURL || self.sourceURL == recognitionURL else { return }

            self.applySmartRedactionRegions(regions, tool: tool)
        }
    }

    private func cancelSmartRedaction() {
        smartRedactionGeneration = UUID()
        smartRedactionTask?.cancel()
        smartRedactionTask = nil
        isSmartRedacting = false
    }

    private func applySmartRedactionRegions(_ regions: [SmartRedactionRegion], tool: AnnotationTool) {
        // Recognition reports normalized rects; page space is image pixels.
        let renderable = regions.compactMap { region -> AnnoShape? in
            let rect = CGRect(
                x: region.bounds.minX * imageSize.width,
                y: region.bounds.minY * imageSize.height,
                width: region.bounds.width * imageSize.width,
                height: region.bounds.height * imageSize.height
            )
            guard rect.width >= 2, rect.height >= 2 else { return nil }
            var props = RedactionProps()
            props.kind = tool == .blur ? .blur : .pixelate
            props.density = Double(redactionDensity)
            props.w = Double(rect.width)
            props.h = Double(rect.height)
            return AnnoShape(x: Double(rect.minX), y: Double(rect.minY), kind: .redaction(props))
        }

        guard !renderable.isEmpty else {
            smartRedactionMessage = "No sensitive text found."
            return
        }

        engine.markUndo()
        for shape in renderable { engine.document.add(shape) }
        engine.selectedIds = Set(renderable.map(\.id))
        selectedTool = tool
        engine.tool = tool
        engine.notifyChanged()
        smartRedactionMessage = "Added \(renderable.count) redaction\(renderable.count == 1 ? "" : "s")."
    }

    // MARK: - Bounds

    func annotationBounds(for imageFrame: CGRect, boundaryFrame: CGRect) -> CGRect {
        guard imageFrame.width > 0, imageFrame.height > 0 else {
            return CGRect(x: 0, y: 0, width: 1, height: 1)
        }
        return CGRect(
            x: (boundaryFrame.minX - imageFrame.minX) / imageFrame.width,
            y: (boundaryFrame.minY - imageFrame.minY) / imageFrame.height,
            width: boundaryFrame.width / imageFrame.width,
            height: boundaryFrame.height / imageFrame.height
        )
    }

    // MARK: - Presets

    /// The tool chosen in Settings, Select unless changed, or the last one
    /// picked when the setting asks for that.
    private static func startingTool(lastUsed: AnnotationTool) -> AnnotationTool {
        let choice = UserDefaults.standard.string(forKey: ScreendropPreferences.annotationStartingToolKey)
            ?? AnnotationTool.select.rawValue
        if choice == ScreendropPreferences.startingToolLastUsed { return lastUsed }
        return AnnotationTool(rawValue: choice) ?? .select
    }

    private func applyAnnotationPreset() {
        let preset = AnnotationPresetStore.load()
        selectedTool = Self.startingTool(lastUsed: preset.selectedTool)
        selectedSwatch = preset.swatch
        strokeWidth = CGFloat(preset.strokeWidth)
        isHandDrawn = preset.resolvedIsHandDrawn
        markerSwatch = preset.resolvedMarkerSwatch
        markerWidth = CGFloat(preset.resolvedMarkerWidth)
        redactionDensity = CGFloat(preset.redactionDensity)
        textFontFamily = preset.resolvedTextFontFamily
        textFontSize = CGFloat(preset.textFontSize)
        textIsBold = preset.textIsBold
        textIsItalic = preset.textIsItalic
        textIsUnderline = preset.textIsUnderline
        textAlignment = preset.textAlignment

        engine.tool = selectedTool
        engine.currentSwatch = selectedSwatch
        engine.currentStrokeWidth = Double(strokeWidth)
        engine.currentDash = isHandDrawn ? .draw : .solid
        engine.currentMarkerSwatch = markerSwatch
        engine.currentMarkerWidth = Double(markerWidth)
        engine.currentRedactionDensity = Double(redactionDensity)
        engine.currentFontFamily = textFontFamily
        engine.currentTextFontSize = Double(textFontSize)
        engine.currentTextIsBold = textIsBold
        engine.currentTextIsItalic = textIsItalic
        engine.currentTextIsUnderline = textIsUnderline
        engine.currentTextAlign = TextAlign(textAlignment)
    }

    func saveAnnotationPreset() {
        let customSwatch = AnnotationSwatch.allCases.contains(selectedSwatch) ? nil : CodableSwatch(swatch: selectedSwatch)
        let preset = AnnotationStylePreset(
            selectedToolRawValue: selectedTool.rawValue,
            swatchID: selectedSwatch.id,
            customSwatch: customSwatch,
            strokeWidth: Double(strokeWidth),
            redactionDensity: Double(redactionDensity),
            textFontName: textFontFamily.rawValue,
            textFontSize: Double(textFontSize),
            textIsBold: textIsBold,
            textIsItalic: textIsItalic,
            textIsUnderline: textIsUnderline,
            textAlignmentRawValue: textAlignment.rawValue,
            isHandDrawn: isHandDrawn,
            markerSwatch: CodableSwatch(swatch: markerSwatch),
            markerWidth: Double(markerWidth),
            textFontFamily: textFontFamily.rawValue
        )
        AnnotationPresetStore.save(preset)
    }

    /// Applies the complete reusable background recipe to this editor.
    func applyBackgroundPreset(_ preset: AnnotationBackgroundPreset) {
        let extensionFill = backgroundSettings.extensionFill
        backgroundSettings = preset.settings
        backgroundSettings.extensionFill = extensionFill
        appliedBackgroundPresetID = preset.id
    }
}

// MARK: - Crop

extension AnnotationEditorModel {
    /// Whether the image has been cropped in this editing session (and can be undone).
    var isCropped: Bool { !cropUndoStack.isEmpty }

    /// Bake the crop into a new full-resolution base image, move the shapes with it, and exit crop
    /// mode. Page space is image pixels, so a crop is a translation plus a scale on every shape.
    func applyCrop() {
        guard isCropping else { return }

        let crop = imageSize.width > 0 && imageSize.height > 0
            ? CGRect(
                x: cropPixelRect.minX / imageSize.width,
                y: cropPixelRect.minY / imageSize.height,
                width: cropPixelRect.width / imageSize.width,
                height: cropPixelRect.height / imageSize.height
            ).intersection(CropGeometry.unit)
            : .zero
        // Leaving starts from what is on screen: the whole image, or after a
        // crop, the box it was cut from.
        let shownImageFrame = displayedImageFrame
        var revealFrom = shownImageFrame
        defer {
            isCropping = false
            cropDrag = nil
            // The fading box settles on the whole (new) image.
            cropPixelRect = cropBounds
            cropAspect = .freeform
            revealCanvasLeavingCrop(imageAt: revealFrom)
        }

        guard !crop.isEmpty, crop != CropGeometry.unit else { return }

        guard let baseURL = baseImageURL,
              let result = AnnotationImageCropper.crop(url: baseURL, normalizedRect: crop) else {
            errorMessage = "Unable to crop the image."
            return
        }

        guard let snapshot = currentCropSnapshot() else {
            try? FileManager.default.removeItem(at: result.url)
            errorMessage = "Unable to preserve the image for crop undo."
            return
        }

        let oldImageSize = imageSize
        let usedCrop = result.normalizedRect
        let newImageSize = result.pixelSize

        let offsetX = Double(usedCrop.minX * oldImageSize.width)
        let offsetY = Double(usedCrop.minY * oldImageSize.height)
        let scaleX = usedCrop.width > 0 ? Double(newImageSize.width) / Double(usedCrop.width * oldImageSize.width) : 1
        let scaleY = usedCrop.height > 0 ? Double(newImageSize.height) / Double(usedCrop.height * oldImageSize.height) : 1
        let uniform = (scaleX + scaleY) / 2

        let moved = engine.shapes.map { shape -> AnnoShape in
            var shape = shape
            shape.x = (shape.x - offsetX) * scaleX
            shape.y = (shape.y - offsetY) * scaleY
            scaleShapeContents(&shape, sx: scaleX, sy: scaleY, uniform: uniform)
            return shape
        }

        baseImageURL = result.url
        ownedCropURLs.insert(result.url)
        imageSize = newImageSize
        previewImage = makePreviewImage(from: result.url)
        previewCGImage = previewImage?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        engine.viewport = AnnoViewport(imageFrame: engine.viewport.imageFrame, imageSize: imageSize)
        engine.replaceDocument(shapes: moved, bindings: engine.document.bindings)

        cropUndoStack.append(snapshot)
        cropRedoStack.removeAll()

        revealFrom = shownImageFrame.map { frame in
            CGRect(x: frame.minX + usedCrop.minX * frame.width,
                   y: frame.minY + usedCrop.minY * frame.height,
                   width: usedCrop.width * frame.width,
                   height: usedCrop.height * frame.height)
        }
        errorMessage = nil
    }

    /// Scale a shape's own dimensions, so a crop that changes the image's resolution keeps
    /// annotations the same size relative to the picture.
    private func scaleShapeContents(_ shape: inout AnnoShape, sx: Double, sy: Double, uniform: Double) {
        switch shape.kind {
        case var .geo(p):
            p.w *= sx; p.h *= sy
            p.strokeWidth *= uniform
            p.cornerRadius *= uniform
            shape.kind = .geo(p)
        case var .redaction(p):
            p.w *= sx; p.h *= sy
            shape.kind = .redaction(p)
        case var .highlight(p):
            p.w *= sx; p.h *= sy
            shape.kind = .highlight(p)
        case var .numbered(p):
            p.diameter *= uniform
            shape.kind = .numbered(p)
        case var .draw(p):
            p.points = p.points.map { Vec($0.x * sx, $0.y * sy, $0.z) }
            p.strokeWidth *= uniform
            shape.kind = .draw(p)
        case var .arrow(p):
            p.start = Vec(p.start.x * sx, p.start.y * sy)
            p.end = Vec(p.end.x * sx, p.end.y * sy)
            p.bend *= uniform
            p.strokeWidth *= uniform
            shape.kind = .arrow(p)
        case var .text(p):
            p.fontSize *= uniform
            p.w *= sx
            shape.kind = .text(p)
        case var .image(p):
            p.w *= uniform
            p.h *= uniform
            shape.kind = .image(p)
        }
    }

    private func undoCrop() {
        guard let previous = cropUndoStack.last else { return }
        guard let current = currentCropSnapshot() else {
            errorMessage = "Unable to preserve the image for crop redo."
            return
        }
        cropUndoStack.removeLast()
        cropRedoStack.append(current)
        restore(previous)
    }

    private func redoCrop() {
        guard let next = cropRedoStack.last else { return }
        guard let current = currentCropSnapshot() else {
            errorMessage = "Unable to preserve the image for crop undo."
            return
        }
        cropRedoStack.removeLast()
        cropUndoStack.append(current)
        restore(next)
    }

    private func currentCropSnapshot() -> CropSnapshot? {
        let stableBaseURL: URL?
        if let baseImageURL {
            guard let snapshotURL = stableCropSnapshotURL(for: baseImageURL) else { return nil }
            stableBaseURL = snapshotURL
        } else {
            stableBaseURL = nil
        }

        return CropSnapshot(
            baseImageURL: stableBaseURL,
            imageSize: imageSize,
            shapes: engine.shapes,
            bindings: engine.document.bindings
        )
    }

    /// Crop history must never point at a History display URL, because annotation commits can
    /// replace that file while this editor stays open.
    private func stableCropSnapshotURL(for url: URL) -> URL? {
        if ownedCropURLs.contains(url) { return url }

        let fileExtension = url.pathExtension.isEmpty ? "png" : url.pathExtension
        let destinationURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("Screendrop_CropSnapshot_\(UUID().uuidString.prefix(8))")
            .appendingPathExtension(fileExtension)

        do {
            try FileManager.default.copyItem(at: url, to: destinationURL)
            ownedCropURLs.insert(destinationURL)
            return destinationURL
        } catch {
            try? FileManager.default.removeItem(at: destinationURL)
            return nil
        }
    }

    private func restore(_ snapshot: CropSnapshot) {
        baseImageURL = snapshot.baseImageURL
        imageSize = snapshot.imageSize
        previewImage = snapshot.baseImageURL.flatMap(makePreviewImage(from:))
        previewCGImage = previewImage?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        engine.viewport = AnnoViewport(imageFrame: engine.viewport.imageFrame, imageSize: imageSize)
        engine.replaceDocument(shapes: snapshot.shapes, bindings: snapshot.bindings)
        resetZoom()
    }

    private func removeOwnedCropFiles() {
        for url in ownedCropURLs {
            try? FileManager.default.removeItem(at: url)
        }
        ownedCropURLs.removeAll()
    }

}

// MARK: - Background preview

extension AnnotationEditorModel {
    /// Shows or clears a hovered fill. Leaving one fill can arrive after
    /// entering the next, so only the fill being left is cleared.
    func previewBackground(_ background: AnnotationBackgroundStyle, isHovering: Bool) {
        if isHovering {
            previewBackground = background
        } else if previewBackground == background {
            previewBackground = nil
        }
    }

    /// The fill the canvas draws. A preview only swaps one fill for another:
    /// adding or removing the background would resize the canvas under the
    /// pointer, so those wait for the click.
    var displayedBackgroundStyle: AnnotationBackgroundStyle {
        guard let previewBackground, previewBackground != .none,
              backgroundSettings.style != .none
        else { return backgroundSettings.style }
        return previewBackground
    }
}

// MARK: - Canvas growth

extension AnnotationEditorModel {
    /// The canvas as the export will lay it out, grown for annotations drawn outside it.
    var canvasLayout: AnnotationBackgroundLayout {
        AnnotationBackgroundLayout.make(
            contentSize: imageSize,
            settings: backgroundSettings,
            annotationExtents: committedAnnotationExtents
        )
    }

    /// The screenshot's edge colour, or white when its edge is busy or see-through: what fills
    /// grown space when there is no background and no colour has been picked.
    var matchedEdgeColor: CGColor {
        guard let url = baseImageURL ?? sourceURL else { return AnnotationEdgeColor.fallback }
        if let cached = matchedEdgeColorCache, cached.url == url { return cached.color }
        // The full-resolution image, as the exporter samples it, so the two agree exactly.
        let color = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
            .flatMap { CGImageSourceCreateImageAtIndex($0, 0, [kCGImageSourceShouldCache: false] as CFDictionary) }
            .map(AnnotationEdgeColor.match) ?? AnnotationEdgeColor.fallback
        matchedEdgeColorCache = (url, color)
        return color
    }

    /// What the grown space shows when there is no background, or `nil` when there is none to fill.
    var extensionFillColor: CGColor? {
        guard backgroundSettings.style == .none, canvasLayout.isGrown else { return nil }
        return backgroundSettings.extensionFill?.nsColor.cgColor ?? matchedEdgeColor
    }

    /// Takes the shapes' new extent once nothing is being dragged, so the canvas resizes when the
    /// pointer lets go. Typing is the exception: the canvas grows with the text, keystroke by
    /// keystroke, so a note never runs out of sight. Undo, delete, paste, nudges and loading all
    /// land here too.
    func settleCanvasExtents() {
        guard !isBeginningInteraction, case .idle = engine.interaction else { return }
        let shapes = engine.shapes
        guard shapes != measuredShapes else { return }
        measuredShapes = shapes
        let extents = AnnotationCanvasGrowth.extents(of: shapes)
        guard extents != committedAnnotationExtents else { return }

        let oldLayout = canvasLayout
        let newLayout = AnnotationBackgroundLayout.make(
            contentSize: imageSize,
            settings: backgroundSettings,
            annotationExtents: extents
        )
        guard newLayout.canvasSize != oldLayout.canvasSize || newLayout.imageRect != oldLayout.imageRect else {
            committedAnnotationExtents = extents
            return
        }

        // A zoomed or panned view keeps the screenshot where it is; a fitted one refits.
        if !canvasViewport.isFitting, var layout = canvasViewport.layout,
           oldLayout.canvasSize.width > 0, newLayout.canvasSize.width > 0 {
            let frame = canvasViewport.frame
            let scale = frame.width / oldLayout.canvasSize.width
            let imageOrigin = CGPoint(
                x: frame.minX + oldLayout.imageRect.minX * scale,
                y: frame.minY + oldLayout.imageRect.minY * scale
            )
            layout.canvasSize = newLayout.canvasSize
            canvasViewport.show(CGRect(
                x: imageOrigin.x - newLayout.imageRect.minX * scale,
                y: imageOrigin.y - newLayout.imageRect.minY * scale,
                width: newLayout.canvasSize.width * scale,
                height: newLayout.canvasSize.height * scale
            ), in: layout)
            committedAnnotationExtents = extents
        } else {
            withAnimation(.canvasMoveIfAllowed) {
                committedAnnotationExtents = extents
            }
        }
    }
}

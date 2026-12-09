//
//  AnnotationEditorClipboard.swift
//  Screendrop
//
//  Copy, cut, paste and duplicate for annotations. Copied shapes go on the pasteboard as an
//  `AnnoClip`, so they paste into this editor or any other one; any text among them goes on as
//  plain text too, for pasting elsewhere.
//

import AppKit

extension NSPasteboard.PasteboardType {
    static let screendropAnnotations = NSPasteboard.PasteboardType("com.fayazahmed.Screendrop.annotations")
}

extension AnnotationEditorModel {
    /// Puts the selection on the general pasteboard. Returns false when nothing is selected, so
    /// the key can do whatever it would have.
    @discardableResult
    func copySelectedAnnotations() -> Bool {
        guard canEditAnnotations, let clip = engine.selectionClip(),
              let data = try? JSONEncoder().encode(clip) else { return false }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setData(data, forType: .screendropAnnotations)
        let text = clip.shapes.compactMap { $0.textProps?.text }.filter { !$0.isEmpty }
        if !text.isEmpty {
            pasteboard.setString(text.joined(separator: "\n"), forType: .string)
        }
        return true
    }

    @discardableResult
    func cutSelectedAnnotations() -> Bool {
        guard copySelectedAnnotations() else { return false }
        engine.deleteSelected()
        return true
    }

    /// Pastes copied annotations if the pasteboard holds any, otherwise pictures.
    @discardableResult
    func paste(from pasteboard: NSPasteboard) -> Bool {
        if let data = pasteboard.data(forType: .screendropAnnotations) {
            guard canEditAnnotations, let clip = try? JSONDecoder().decode(AnnoClip.self, from: data) else {
                return false
            }
            insert(clip)
            return true
        }
        return insertImages(from: pasteboard)
    }

    /// Copies the selection beside itself, leaving the pasteboard alone.
    @discardableResult
    func duplicateSelectedAnnotations() -> Bool {
        guard canEditAnnotations, let clip = engine.selectionClip() else { return false }
        insert(clip)
        return true
    }

    private var canEditAnnotations: Bool {
        !isCropping && !isCommitting
    }

    private func insert(_ clip: AnnoClip) {
        engine.paste(clip, offset: engine.pasteOffset(for: clip))
        selectedTool = .select
    }
}

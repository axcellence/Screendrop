//
//  AnnoEditorDuplicate.swift
//  Screendrop
//
//  Copies of shapes: Option-drag, Duplicate, and copy and paste.
//

import Foundation

/// Shapes lifted out of a document, with the arrow bindings among them. An arrow bound to a shape
/// that was left behind keeps where its end was drawn instead, so a copy never reaches back to it.
struct AnnoClip: Codable {
    var shapes: [AnnoShape]
    var bindings: [ArrowBinding]
}

extension AnnoEditor {
    /// The selection as a clip, in paint order. Nil when nothing is selected.
    func selectionClip() -> AnnoClip? {
        let ids = selectedIds
        guard !ids.isEmpty else { return nil }
        let shapes = document.shapes.filter { ids.contains($0.id) }.map { shape -> AnnoShape in
            guard var props = shape.arrowProps, let info = document.arrowInfo(shape.id) else { return shape }
            let bound = document.arrowBindings(shape.id)
            if let start = bound.start, !ids.contains(start.toId) { props.start = info.start.handle }
            if let end = bound.end, !ids.contains(end.toId) { props.end = info.end.handle }
            var copy = shape
            copy.kind = .arrow(props)
            return copy
        }
        let bindings = document.bindings.filter { ids.contains($0.arrowId) && ids.contains($0.toId) }
        return AnnoClip(shapes: shapes, bindings: bindings)
    }

    /// Adds a copy of `clip`, moved by `offset`, as one undoable step and selects it.
    func paste(_ clip: AnnoClip, offset: Vec) {
        guard !clip.shapes.isEmpty else { return }
        stopEditingText()
        markUndo()
        let ids = addCopies(of: clip, offset: offset)
        tool = .select
        selectedIds = ids
        notifyChanged()
    }

    /// Where `clip` should land so its copy doesn't sit exactly on a shape already there: in place
    /// when the spot is free, as after a cut or in another editor, otherwise stepped down and right
    /// until it is, so repeated pastes fan out.
    func pasteOffset(for clip: AnnoClip) -> Vec {
        let step = pageDistance(forScreen: 16)
        let occupied = document.shapes.map { Vec($0.x, $0.y) }
        func isTaken(_ offset: Vec) -> Bool {
            clip.shapes.contains { shape in
                occupied.contains { abs($0.x - shape.x - offset.x) < 0.5 && abs($0.y - shape.y - offset.y) < 0.5 }
            }
        }
        var offset = Vec(0, 0)
        for _ in 0..<100 where isTaken(offset) {
            offset = Vec(offset.x + step, offset.y + step)
        }
        return offset
    }

    /// Copies the selection where it stands and selects the copies, for an Option-drag to carry
    /// away. The caller has already marked the undo step.
    func duplicateSelectionInPlace() {
        guard let clip = selectionClip() else { return }
        selectedIds = addCopies(of: clip, offset: Vec(0, 0))
    }

    /// Adds `clip`'s shapes on top of the document under fresh IDs. Numbered callouts carry on
    /// from the highest number already used, in their original order, so steps never repeat.
    private func addCopies(of clip: AnnoClip, offset: Vec) -> Set<AnnoShapeID> {
        var newIds: [AnnoShapeID: AnnoShapeID] = [:]
        for shape in clip.shapes { newIds[shape.id] = AnnoShapeID() }

        var nextNumber = nextNumberedValue
        var numbers: [AnnoShapeID: Int] = [:]
        let numbered = clip.shapes
            .compactMap { shape in shape.numberedProps.map { (shape.id, $0.value) } }
            .sorted { $0.1 < $1.1 }
        for (id, _) in numbered {
            numbers[id] = nextNumber
            nextNumber += 1
        }

        for shape in clip.shapes {
            var copy = shape
            copy.id = newIds[shape.id]!
            copy.x += offset.x
            copy.y += offset.y
            if var props = copy.numberedProps, let number = numbers[shape.id] {
                props.value = number
                copy.kind = .numbered(props)
            }
            document.add(copy)
        }
        for binding in clip.bindings {
            guard let arrowId = newIds[binding.arrowId], let toId = newIds[binding.toId] else { continue }
            var copy = binding
            copy.arrowId = arrowId
            copy.toId = toId
            document.setBinding(copy)
        }
        return Set(newIds.values)
    }
}

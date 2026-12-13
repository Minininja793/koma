import Foundation

public struct UndoEntry: Equatable, Sendable {
    public let label: String
    public let before: EditRecipe
    public let after: EditRecipe

    public init(label: String, before: EditRecipe, after: EditRecipe) {
        self.label = label
        self.before = before
        self.after = after
    }
}

public final class UndoStack: @unchecked Sendable {
    public let maxDepth: Int

    private let lock = NSLock()
    private var undoEntries: [UndoEntry] = []
    private var redoEntries: [UndoEntry] = []

    public init(maxDepth: Int = 100) {
        self.maxDepth = max(1, maxDepth)
    }

    public var canUndo: Bool {
        lock.withLock { !undoEntries.isEmpty }
    }

    public var canRedo: Bool {
        lock.withLock { !redoEntries.isEmpty }
    }

    public var undoLabel: String? {
        lock.withLock { undoEntries.last?.label }
    }

    public var redoLabel: String? {
        lock.withLock { redoEntries.last?.label }
    }

    public func push(label: String, before: EditRecipe, after: EditRecipe) {
        guard before != after else { return }
        lock.withLock {
            undoEntries.append(UndoEntry(label: label, before: before, after: after))
            if undoEntries.count > maxDepth {
                undoEntries.removeFirst(undoEntries.count - maxDepth)
            }
            redoEntries.removeAll()
        }
    }

    public func undo() -> UndoEntry? {
        lock.withLock {
            guard let entry = undoEntries.popLast() else { return nil }
            redoEntries.append(entry)
            return entry
        }
    }

    public func redo() -> UndoEntry? {
        lock.withLock {
            guard let entry = redoEntries.popLast() else { return nil }
            undoEntries.append(entry)
            return entry
        }
    }

    public func clear() {
        lock.withLock {
            undoEntries.removeAll()
            redoEntries.removeAll()
        }
    }
}

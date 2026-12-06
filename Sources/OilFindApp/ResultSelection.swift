import Foundation
import OilFindCore

/// Pure selection state for result rows, supporting single, range (Shift), and toggle (Cmd) selection.
struct ResultSelectionState: Equatable {
    private(set) var selectedRows = IndexSet()
    private(set) var focusedRow: Int?
    private(set) var anchorRow: Int?

    var isEmpty: Bool { selectedRows.isEmpty }
    var count: Int { selectedRows.count }

    mutating func clear() {
        selectedRows.removeAll()
        focusedRow = nil
        anchorRow = nil
    }

    mutating func selectSingle(_ row: Int, count: Int) {
        guard count > 0 else { clear(); return }
        let target = min(max(0, row), count - 1)
        selectedRows = IndexSet(integer: target)
        focusedRow = target
        anchorRow = target
    }

    mutating func extendRange(to row: Int, count: Int) {
        guard count > 0 else { clear(); return }
        let target = min(max(0, row), count - 1)
        let anchor = min(max(0, anchorRow ?? focusedRow ?? 0), count - 1)
        selectedRows = IndexSet(integersIn: min(anchor, target)...max(anchor, target))
        focusedRow = target
        anchorRow = anchor
    }

    mutating func toggle(_ row: Int, count: Int) {
        guard count > 0, row >= 0, row < count else { return }
        if selectedRows.contains(row) {
            selectedRows.remove(row)
            if selectedRows.isEmpty {
                focusedRow = nil
                anchorRow = nil
            } else if focusedRow == row || anchorRow == row {
                let replacement = nearest(in: selectedRows, to: row)
                if focusedRow == row { focusedRow = replacement }
                if anchorRow == row { anchorRow = replacement }
            }
        } else {
            selectedRows.insert(row)
            focusedRow = row
            anchorRow = row
        }
    }

    /// Reconciles selection against a refreshed row list using resolved surviving indices.
    mutating func reconcile(survivingRows: IndexSet, resolvedFocused: Int?, resolvedAnchor: Int?,
                            fallbackRow: Int, count: Int) {
        guard count > 0 else { clear(); return }
        let valid = survivingRows.filteredIndexSet { $0 >= 0 && $0 < count }
        if valid.isEmpty {
            selectSingle(fallbackRow, count: count)
            return
        }
        selectedRows = valid
        if let resolvedFocused, valid.contains(resolvedFocused) {
            focusedRow = resolvedFocused
        } else {
            focusedRow = valid.contains(fallbackRow) ? fallbackRow : nearest(in: valid, to: fallbackRow)
        }
        if let resolvedAnchor, valid.contains(resolvedAnchor) {
            anchorRow = resolvedAnchor
        } else {
            anchorRow = focusedRow
        }
    }

    private func nearest(in set: IndexSet, to target: Int) -> Int? {
        guard !set.isEmpty else { return nil }
        if let greater = set.integerGreaterThanOrEqualTo(target),
           let less = set.integerLessThan(target) {
            return (greater - target) <= (target - less) ? greater : less
        }
        return set.integerGreaterThanOrEqualTo(target) ?? set.integerLessThan(target)
    }
}

enum ResultRowIdentity {
    case additional(String)
    case file(sourceID: String, store: IndexStore, id: UInt32, path: String)

    func resolve(in result: SearchPresentation) -> Int? {
        switch self {
        case .additional(let id):
            return result.index(additionalID: id)
        case .file(let sourceID, let store, let id, let path):
            return result.index(sourceID: sourceID, store: store, id: id, path: path)
        }
    }
}

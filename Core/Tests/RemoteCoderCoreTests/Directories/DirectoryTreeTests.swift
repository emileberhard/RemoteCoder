import Foundation
import Testing
@testable import RemoteCoderCore

struct DirectoryTreeTests {
    private func rootTree() -> DirectoryTree {
        var root = DirectoryItem(path: "~")
        root.isExpanded = true
        root.children = .loaded([DirectoryItem(path: "/home/a"), DirectoryItem(path: "/home/b")])
        return DirectoryTree(root: root)
    }

    @Test func visibleRowsSkipsCollapsedBranchesAndIndentsNestedChildren() {
        var tree = rootTree()
        var nested = DirectoryItem(path: "/home/a")
        nested.isExpanded = true
        nested.children = .loaded([DirectoryItem(path: "/home/a/child")])
        tree.setExpanded(true, at: "/home/a")
        tree.setChildren(nested.children, at: "/home/a")

        let rows = tree.visibleRows()

        #expect(rows.map(\.item.path) == ["~", "/home/a", "/home/a/child", "/home/b"])
        #expect(rows.map(\.level) == [0, 0, 1, 0])
    }

    @Test func visibleRowsOmitsChildrenOfAnUnexpandedItemEvenWhenLoaded() {
        var tree = rootTree()
        var nested = DirectoryItem(path: "/home/a")
        nested.children = .loaded([DirectoryItem(path: "/home/a/child")])
        tree.setChildren(nested.children, at: "/home/a")

        let rows = tree.visibleRows()

        #expect(rows.map(\.item.path) == ["~", "/home/a", "/home/b"])
    }
}

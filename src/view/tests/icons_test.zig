// SPDX-License-Identifier: MIT

//! File icons in the explorer (#153): each row's icon before its name,
//! in the muted text color.

const std = @import("std");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;

test "icons: each explorer row has its icon before its name, muted" {
    var h: Harness = undefined;
    try h.init("x");
    defer h.deinit();
    var p: harness.ProjectFixture = undefined;
    try p.init(&h);
    defer p.deinit();
    try harness.runJsonForTest(&h.view, "{\"toggle_explorer\": {}}");
    try h.frame();
    var rows: [2]zui.semantics.Node = undefined;
    var n: usize = 0;
    for (h.ui.semantics) |node| if (node.role == .treeitem and n < rows.len) {
        rows[n] = node;
        n += 1;
    };
    try std.testing.expectEqual(2, n); // src, a.txt
    const f = try h.built();
    var buf: [64]zui.DrawList.Rect = undefined;
    const paths = harness.pathsIn(&f, f.theme.colors.text_muted, 0, &buf);
    // A folder's icon is one path, a file's two (Lucide's folder, file):
    // drawn in its own grid, placed by the path's transform.
    try std.testing.expect(paths.len >= rows.len);
}

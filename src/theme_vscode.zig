// SPDX-License-Identifier: MIT

//! swala's default theme pair (#213): VS Code's Dark Modern and Light
//! Modern window colors, with Dark+ and Light+ token colors, taken from
//! VS Code's `extensions/theme-defaults/themes/` (dark_modern.json,
//! dark_plus.json, dark_vs.json, light_modern.json, light_plus.json,
//! light_vs.json; MIT, Copyright (c) Microsoft Corporation; the notice is
//! in licenses/vscode-themes.txt) and mapped onto zui's theme tokens.
//! swala follows VS Code's colors; it isn't VS Code.
//!
//! Raised to pass swala's contrast check and zui's audit (4.5:1 text,
//! 3:1 edges), mixed toward white on dark and black on light:
//! - dark: descriptionForeground #9d9d9d to #a7a7a7; the accent is
//!   textLink.foreground #4daafc raised to #54acfc (focusBorder #0078d4
//!   reads 3.6:1), black on it; borders #2b2b2b to #6b6b6b; scrollbars
//!   opaque, #797979 and #9e9e9e.
//! - light: borders #e5e5e5 to #8e8e8e; editorError.foreground #e51400
//!   to #d31100; editorWarning.foreground #bf8803 to #b07d02; scrollbars
//!   opaque, #8f8f8f and #6e6e6e.

const std = @import("std");
const zui = @import("zui");

const C = zui.Color;

fn syntax(base: zui.Theme, s: anytype) zui.Theme {
    var t = base;
    inline for (comptime std.meta.fieldNames(@TypeOf(s))) |n| {
        const v = @field(s, n);
        var st: zui.Theme.TokenStyle = .{ .color = v.color };
        if (@hasField(@TypeOf(v), "bold")) st.bold = v.bold;
        if (@hasField(@TypeOf(v), "italic")) st.italic = v.italic;
        t.syntax.set(@field(zui.Theme.Syntax, n), st);
    }
    return t;
}

/// Dark Modern, Dark+'s tokens.
pub const dark: zui.Theme = blk: {
    var t = zui.Theme.dark;
    t.colors.background = .hex(0x1f1f1f); // editor.background
    t.colors.surface = .hex(0x181818); // sideBar, statusBar, titleBar
    t.colors.text = .hex(0xcccccc); // foreground
    t.colors.text_muted = .hex(0xa7a7a7); // descriptionForeground #9d9d9d, raised
    t.colors.accent = .hex(0x54acfc); // textLink.foreground #4daafc, raised (focusBorder #0078d4 reads 3.6:1)
    t.colors.caret = .hex(0xaeafad); // editorCursor.foreground
    t.colors.selection = .hex(0x264f78); // editor.selectionBackground
    t.colors.selection_unfocused = .hex(0x3a3d41); // editor.inactiveSelectionBackground
    t.colors.border = .hex(0x6b6b6b); // panel/sideBar border #2b2b2b, raised to 3:1
    t.colors.control = .hex(0x313131); // input.background
    t.colors.control_hover = .hex(0x3c3c3c); // button.secondaryHoverBackground
    t.colors.on_accent = .hex(0x000000); // on the raised accent
    t.colors.scrollbar = .hex(0x797979); // scrollbarSlider.background, opaque
    t.colors.scrollbar_hot = .hex(0x9e9e9e); // scrollbarSlider.hoverBackground #646464b3, raised
    t.colors.invalid = .hex(0xf85149); // errorForeground
    t.colors.warning = .hex(0xcca700); // editorWarning.foreground
    break :blk syntax(t, .{
        .keyword = .{ .color = C.hex(0x569cd6) },
        .function = .{ .color = C.hex(0xdcdcaa) },
        .type = .{ .color = C.hex(0x4ec9b0) },
        .variable = .{ .color = C.hex(0x9cdcfe) },
        .constant = .{ .color = C.hex(0x4fc1ff) },
        .string = .{ .color = C.hex(0xce9178) },
        .number = .{ .color = C.hex(0xb5cea8) },
        .comment = .{ .color = C.hex(0x6a9955) },
        .operator = .{ .color = C.hex(0xd4d4d4) },
        .punctuation = .{ .color = C.hex(0xcccccc) },
        .property = .{ .color = C.hex(0x9cdcfe) },
        .tag = .{ .color = C.hex(0x569cd6) },
        .attribute = .{ .color = C.hex(0x9cdcfe) },
        .namespace = .{ .color = C.hex(0x4ec9b0) },
        .macro = .{ .color = C.hex(0x569cd6) },
        .escape = .{ .color = C.hex(0xd7ba7d) },
        .label = .{ .color = C.hex(0xc8c8c8) },
        .@"error" = .{ .color = C.hex(0xf44747) },
        .heading = .{ .color = C.hex(0x569cd6), .bold = true },
        .emphasis = .{ .color = C.hex(0xcccccc), .italic = true },
        .strong = .{ .color = C.hex(0xcccccc), .bold = true },
        .link = .{ .color = C.hex(0x4daafc) },
        .literal = .{ .color = C.hex(0xce9178) },
    });
};

/// Light Modern, Light+'s tokens.
pub const light: zui.Theme = blk: {
    var t = zui.Theme.light;
    t.colors.background = .hex(0xffffff);
    t.colors.surface = .hex(0xf8f8f8);
    t.colors.text = .hex(0x3b3b3b);
    t.colors.text_muted = .hex(0x616161);
    t.colors.accent = .hex(0x005fb8);
    t.colors.caret = .hex(0x000000);
    t.colors.selection = .hex(0xadd6ff);
    t.colors.selection_unfocused = .hex(0xe5ebf1);
    t.colors.border = .hex(0x8e8e8e); // #e5e5e5, raised to 3:1
    t.colors.control = .hex(0xffffff);
    t.colors.control_hover = .hex(0xf2f2f2);
    t.colors.on_accent = .hex(0xffffff);
    t.colors.scrollbar = .hex(0x8f8f8f); // #64646466, opaque and raised
    t.colors.scrollbar_hot = .hex(0x6e6e6e); // #646464b3, opaque
    t.colors.invalid = .hex(0xd31100); // editorError.foreground #e51400, raised
    t.colors.warning = .hex(0xb07d02); // editorWarning.foreground #bf8803, raised
    break :blk syntax(t, .{
        .keyword = .{ .color = C.hex(0x0000ff) },
        .function = .{ .color = C.hex(0x795e26) },
        .type = .{ .color = C.hex(0x267f99) },
        .variable = .{ .color = C.hex(0x001080) },
        .constant = .{ .color = C.hex(0x0070c1) },
        .string = .{ .color = C.hex(0xa31515) },
        .number = .{ .color = C.hex(0x098658) },
        .comment = .{ .color = C.hex(0x008000) },
        .operator = .{ .color = C.hex(0x000000) },
        .punctuation = .{ .color = C.hex(0x3b3b3b) },
        .property = .{ .color = C.hex(0x001080) },
        .tag = .{ .color = C.hex(0x800000) },
        .attribute = .{ .color = C.hex(0xe50000) },
        .namespace = .{ .color = C.hex(0x267f99) },
        .macro = .{ .color = C.hex(0x0000ff) },
        .escape = .{ .color = C.hex(0xee0000) },
        .label = .{ .color = C.hex(0x000000) },
        .@"error" = .{ .color = C.hex(0xcd3131) },
        .heading = .{ .color = C.hex(0x800000), .bold = true },
        .emphasis = .{ .color = C.hex(0x3b3b3b), .italic = true },
        .strong = .{ .color = C.hex(0x3b3b3b), .bold = true },
        .link = .{ .color = C.hex(0x005fb8) },
        .literal = .{ .color = C.hex(0x800000) },
    });
};

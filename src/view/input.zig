// SPDX-License-Identifier: MIT

//! The frame's input and what runs from it (#124, out of view.zig): keys
//! and text through the keymap (`takeEvents`), a keymap action run
//! (`act`), and the bars, panels, palette, prompt and dialogs around the
//! text with what is chosen in them (`buildChrome`).

const tabs = @import("tabs.zig");
const binary_page = @import("binary_page.zig");
const std = @import("std");
const prefix = @import("palette_prefix.zig");
const hot_exit = @import("../hot_exit.zig");
const zui = @import("zui");
const Editor = @import("../Editor.zig");
const commands = @import("../commands.zig");
const keymap = @import("../keymap.zig");
const menu_bar = @import("../menu_bar.zig");
const problems_panel = @import("../problems_panel.zig");
const prompt = @import("../prompt.zig");
const view_mod = @import("../view.zig");
const lsp_info = @import("lsp_info.zig");
const formatting = @import("formatting.zig");
const stage = @import("stage.zig");
const groups = @import("groups.zig");
const Buffer = Editor.Buffer;
const ProjectPanel = @import("../project_panel.zig").ProjectPanel;
const Prompt = prompt.Prompt;
const PromptKind = prompt.Kind;
const View = view_mod.View;
const log = std.log.scoped(.swala);

/// The frame's keys, text and presses, in order: the keymap's actions
/// run, text typed, a press on the text placed; true when the
/// text or its selections changed.
pub fn takeEvents(v: *View, f: *zui.Ui.Frame, click_id: zui.Id) !bool {
    try pumpWindows(v, f);
    var moved = false;
    // Modifiers as they were when the left button went down, in event
    // order (Alt can be released in the same frame as the click).
    var press_mods = v.mods;
    // A key the keymap took (an action, or part of a chord) types
    // nothing: its text event, right after it, is dropped. Text with
    // no key right before it (an input method's) always types.
    var took = false;
    // The scale event coordinates are in: last frame's, until a
    // resize in this frame changes it.
    // The output's scale (a resize event's), not the zoomed one.
    var pointer_scale = v.geometry.outputScale();
    // The "Save Changes?" dialog, open since last frame, is modal: its
    // keys are its own (zui's widgets and its Escape), none for the
    // text, the bar or the panels behind it.
    // Keys recorded on the Keyboard Shortcuts page (#583) are its own too.
    const dialog_keys = v.close_dialog or (v.recording_keys and v.settings_shown);
    // A Ctrl+hover card's word and files go once Ctrl isn't held, the
    // pointer anywhere (#484 review).
    defer if (!v.ctrl_down and (v.preview_word != null or v.def_preview != null)) @import("hover.zig").endPreview(v);
    for (f.events, 0..) |e, ei| {
        // Ctrl held (#402's preview): seen whoever draws this frame's tip.
        if (e == .key) v.ctrl_down = if (e.key.sym == .control_left or e.key.sym == .control_right) e.key.pressed else e.key.mods.ctrl;
        if (dialog_keys and (e == .key or e == .text or e == .preedit or e == .paste)) {
            if (e == .key) v.trackMods(e.key);
            continue;
        }
        const drop_text = took;
        took = false;
        // Ctrl let go, or a key without it, ends a Ctrl+Tab walk (#142).
        if (v.mru_walk != null and e == .key and ((!e.key.pressed and (e.key.sym == .control_left or e.key.sym == .control_right)) or (e.key.pressed and !e.key.mods.ctrl))) v.endTabWalk();
        // Tab, while it moves the focus (#148): from the text, as F6.
        if (v.tab_moves_focus and e == .key and e.key.pressed and e.key.sym == .tab and !e.key.mods.ctrl and !e.key.mods.alt and !e.key.mods.super and f.targets[ei] == click_id) {
            if (nextRegion(v, f, click_id, f.targets[ei], e.key.mods.shift)) |id| f.focusAfter(id, ei);
            took = true;
            continue;
        }
        // F6 and Shift+F6 (#140): the next or previous region.
        if (e == .key and e.key.pressed and e.key.sym == .f6 and !e.key.mods.ctrl and !e.key.mods.alt) {
            if (nextRegion(v, f, click_id, f.targets[ei], e.key.mods.shift)) |id| f.focusAfter(id, ei);
            took = true;
            continue;
        }
        // Escape in the diff view (#24): closed, the keys back on the text.
        if (e == .key and e.key.pressed and e.key.sym == .escape and v.diff_view.shown and f.targets[ei] == v.diff_view.list_id and !f.escape_taken) {
            f.escape_taken = true;
            v.diff_view.shown = false;
            f.focusAfter(click_id, ei);
            continue;
        }
        // Escape in Review Changes (#156): closed, the keys on the text.
        if (e == .key and e.key.pressed and e.key.sym == .escape and v.review.shown and f.targets[ei] == v.review.list_id and !f.escape_taken) {
            f.escape_taken = true;
            v.review.shown = false;
            f.focusAfter(click_id, ei);
            continue;
        }
        // Escape in the side bar: back to the text, the bar kept (#488:
        // Search's fields and results too).
        if (e == .key and e.key.pressed and e.key.sym == .escape and ((v.explorer.shown and f.targets[ei] == v.explorer.list_id) or (v.project.open and v.project.holds(f.targets[ei]))) and !f.escape_taken) {
            f.escape_taken = true;
            f.focusAfter(click_id, ei);
            continue;
        }
        // Keys and text for the find bar's fields are theirs, but for
        // bindings that aren't about editing text (save, find next,
        // ...): those still run.
        // A paste the text asked for (Ctrl+V before the bar opened) is
        // still the text's.
        // The terminal (#93): keys are the shell's (Escape and Ctrl+K
        // too), but for swala's own (`terminalPasses`); Ctrl+Shift+V
        // pastes; the wheel scrolls back.
        // A press held on the terminal ends where it's let go, on the
        // grid or not.
        // A button the program has (mouse reporting) is let go there too.
        // Motion is the program's when it asked for it.
        if (v.terminals.grid_id != .none) {
            const k = if (pointer_scale > 0) v.geometry.outputScale() / pointer_scale else 1;
            switch (e) {
                .pointer_button => |pb| if (!pb.pressed) {
                    if (v.terminals.mouse_held != null) _ = v.terminals.report(.release, termButton(pb.button), pb.x * k, pb.y * k, pb.mods);
                },
                .pointer_motion => |pm| _ = v.terminals.report(.motion, null, pm.x * k, pm.y * k, v.mods),
                else => {},
            }
        }
        if (e == .pointer_button and !e.pointer_button.pressed and e.pointer_button.button == .left and v.terminals.drag != null) try v.terminals.release(f);
        // An event for another split of the shown tab (#585): that split
        // takes the keys first, so it's the grid from here on.
        // The wheel over one scrolls it and leaves the keys where they are.
        // ponytail: a program there that took the mouse doesn't get it.
        if (v.terminals.grid_id != .none and f.targets.len == f.events.len and f.targets[ei] != v.terminals.grid_id) if (v.terminals.splitOf(f.targets[ei])) |i| {
            if (e == .scroll) {
                v.terminals.list.items[i].screen.scroll(@intFromFloat(@round(e.scroll.steps_y * 3)));
                continue;
            }
            v.terminals.focusSplit(i);
        };
        // Right presses go to the grid's context region (`right_id`).
        const on_term = v.terminals.grid_id != .none and f.targets.len == f.events.len and (f.targets[ei] == v.terminals.grid_id or (v.terminals.right_id != .none and f.targets[ei] == v.terminals.right_id));
        // A clipboard read answered goes to what asked, wherever the
        // focus is now: a terminal's Ctrl+Shift+V (only into that
        // terminal: one opened, closed or moved to since doesn't get
        // it, a newline would run it), then the text's Ctrl+V.
        if (e == .paste) if (v.terminal_paste) |asked| {
            v.terminal_paste = null;
            const t = v.terminals.current();
            if (t != null and t.?.number == asked) if (try f.paste()) |text| v.terminals.paste(text);
            if (!v.pasteWaits()) continue;
        };
        if (on_term) switch (e) {
            .key => |k| {
                v.trackMods(k);
                if (!k.pressed) continue;
                // Copy, paste and the menu's keys aren't chords' strokes:
                // one held before them is the shell's, first.
                const menu_key = !k.mods.ctrl and !k.mods.alt and !k.mods.super and ((k.sym == .menu and !k.mods.shift) or (k.sym == .f10 and k.mods.shift));
                if (((k.sym == .c or k.sym == .v) and k.mods.ctrl and k.mods.shift or menu_key) and v.keymap.pending.len > 0) {
                    const held = v.keymap.pending;
                    v.keymap.reset();
                    for (held.slice()) |st| _ = v.terminals.key(st.key, .{ .ctrl = st.ctrl, .shift = st.shift, .alt = st.alt }, f.sources);
                }
                // The terminal's menu's keys (#487), not the shell's, while
                // the menu can open (zui's contextMenu opens it); a
                // full-screen program's otherwise.
                if (menu_key) if (v.terminals.current()) |t| if (!t.screen.mouseWanted() and !t.screen.altScreen()) {
                    took = true;
                    continue;
                };
                if (k.sym == .c and k.mods.ctrl and k.mods.shift) {
                    _ = try v.terminals.copy(f);
                    took = true;
                    continue;
                }
                if (k.sym == .v and k.mods.ctrl and k.mods.shift) {
                    if (try f.paste()) |text| v.terminals.paste(text) else v.terminal_paste = if (v.terminals.current()) |t| t.number else null;
                    took = true;
                    continue;
                }
                // Alt+Left/Right move between a split tab's terminals
                // (#585), as VS Code; elsewhere they're the shell's.
                // ponytail: not rebindable until the keymap has a
                // terminal context (a when clause).
                if (k.mods.alt and !k.mods.ctrl and !k.mods.shift and !k.mods.super and (k.sym == .left or k.sym == .right) and v.keymap.pending.len == 0) {
                    if (v.terminals.stepSplit(k.sym == .left)) {
                        // What comes after this key this frame is the
                        // new split's too.
                        f.focusAfter(v.terminals.current().?.id, ei);
                        took = true;
                        continue;
                    }
                }
                // Strokes held for a chord before this key: the shell's
                // if it comes to nothing of swala's.
                const held = v.keymap.pending;
                const result = v.keymap.press(k);
                // A chord broken by this key: its strokes the shell's,
                // whatever the key comes to.
                const dropped = if (v.keymap.broke) held.slice() else held.slice()[0..0];
                // Ctrl+F (#491): find over the grid, but a full-screen
                // program's (less, vim) on its screen.
                if (result == .action and result.action == .open_find) if (v.terminals.current()) |t| if (!t.screen.altScreen()) {
                    took = true;
                    v.keymap.reset();
                    for (dropped) |st| _ = v.terminals.key(st.key, .{ .ctrl = st.ctrl, .shift = st.shift, .alt = st.alt }, f.sources);
                    try v.terminals.showFind(f, ei);
                    continue;
                };
                switch (result) {
                    .action => |a| if (terminalPasses(a)) {
                        took = true;
                        for (dropped) |st| _ = v.terminals.key(st.key, .{ .ctrl = st.ctrl, .shift = st.shift, .alt = st.alt }, f.sources);
                        // Over the terminal, the tabs are the terminals'
                        // (one alone: the panel's, #369).
                        if (a == .next_tab or a == .previous_tab) {
                            v.keymap.reset();
                            if (v.terminals.tabCount() > 1) v.terminals.cycle(a == .previous_tab) else @import("dock.zig").cycleFrom(v, f, a == .previous_tab, ei);
                            continue;
                        }
                        // The terminal's own zoom (#398), not the text's.
                        if (a == .zoom_in or a == .zoom_out or a == .zoom_reset) {
                            if (!(a == .zoom_reset and k.repeat)) terminalZoom(v, a);
                            continue;
                        }
                        if (try v.act(f, a, k, ei)) moved = true;
                        continue;
                    },
                    // A chord that can still come to one of those (Ctrl+K
                    // Ctrl+T, the theme picker): held.
                    // ponytail: a chord whose strokes type text ("a b")
                    // isn't held here, its text the shell's: holding it
                    // would need each stroke's text event kept to give
                    // back. Such a chord runs from the editor only.
                    .pending => if (v.keymap.pendingLeadsTo(terminalPasses) and !typesAny(v.keymap.pending.slice())) {
                        took = true;
                        for (dropped) |st| _ = v.terminals.key(st.key, .{ .ctrl = st.ctrl, .shift = st.shift, .alt = st.alt }, f.sources);
                        continue;
                    },
                    .none => {},
                }
                v.keymap.reset();
                for (held.slice()) |st| _ = v.terminals.key(st.key, .{ .ctrl = st.ctrl, .shift = st.shift, .alt = st.alt }, f.sources);
                // Keys with a sequence of their own: sent, and what they'd
                // type not sent again.
                took = v.terminals.key(k.sym, k.mods, f.sources);
                continue;
            },
            .text => |t| {
                if (drop_text) continue;
                v.terminals.send(t.slice());
                continue;
            },
            // The text's paste asked before the terminal took the focus:
            // on to the text, below.
            .paste => if (!v.pasteWaits()) continue,
            .scroll => |sc| {
                // The program's when it took the mouse (but with Shift):
                // a wheel press per notch, at the pointer.
                const at = f.pointer orelse zui.Event.Point{ .x = 0, .y = 0 };
                const notches: usize = @intFromFloat(@max(1, @abs(@round(sc.steps_y))));
                const up = sc.steps_y < 0;
                var told = false;
                if (sc.steps_y != 0) for (0..notches) |_| {
                    if (v.terminals.report(.press, if (up) .wheel_up else .wheel_down, at.x, at.y, v.mods)) told = true;
                };
                // Ctrl+wheel: the terminal's zoom (#398).
                if (!told and v.mods.ctrl) {
                    if (sc.steps_y < 0 or sc.y < 0) terminalZoom(v, .zoom_in) else if (sc.steps_y > 0 or sc.y > 0) terminalZoom(v, .zoom_out);
                    continue;
                }
                if (!told) v.terminals.wheel(sc.steps_y);
                continue;
            },
            // Presses select (and Ctrl+click opens a link); a middle
            // click pastes the primary selection.
            .pointer_button => |pb| {
                const k = if (pointer_scale > 0) v.geometry.outputScale() / pointer_scale else 1;
                // The program's when it took the mouse (Shift: swala's).
                if (pb.pressed) if (termButton(pb.button)) |b| if (v.terminals.report(.press, b, pb.x * k, pb.y * k, pb.mods)) continue;
                switch (pb.button) {
                    .left => if (pb.pressed) v.terminals.press(pb.x * k, pb.y * k, pb.time, pb.mods, f.system.double_click_ms orelse 400),
                    .middle => if (pb.pressed) if (try f.pastePrimary()) |text| v.terminals.paste(text),
                    // Its menu while the program has the mouse (#487).
                    .right => if (pb.pressed and pb.mods.shift) v.terminals.openShiftMenu(f, pb.x, pb.y),
                    else => {},
                }
            },
            .preedit => continue,
            else => {},
        };
        // A plugin's grid (#235): Escape hides the panel (the keys back to
        // the text), a key the keymap binds is swala's, the rest the
        // plugin's.
        const on_grid = v.plugin_panels.grid_id != .none and f.targets.len == f.events.len and f.targets[ei] == v.plugin_panels.grid_id;
        if (on_grid and v.plugin_panels.shown != null) switch (e) {
            .key => |k| {
                v.trackMods(k);
                if (!k.pressed) continue;
                if (k.sym == .escape and !f.escape_taken) {
                    @import("dock.zig").hide(v);
                    f.escape_taken = true;
                    f.focusAfter(click_id, ei);
                    continue;
                }
                switch (v.keymap.press(k)) {
                    .action => |a| {
                        took = true;
                        if (try v.act(f, a, k, ei)) moved = true;
                    },
                    .pending => took = true,
                    .none => if (@import("plugin_panel.zig").keyCode(k.sym)) |code| {
                        _ = v.plugin_panels.key(code, @import("plugin_panel.zig").modBits(k.mods), f.time_ms);
                    },
                }
                continue;
            },
            .text => |t| {
                // A key the keymap took types nothing, as on the text.
                if (drop_text) continue;
                var it = (std.unicode.Utf8View.init(t.slice()) catch continue).iterator();
                while (it.nextCodepoint()) |cp| _ = v.plugin_panels.key(cp, 0, f.time_ms);
                continue;
            },
            // A paste the text asked for before the grid took the keys
            // is still the text's.
            .preedit => continue,
            .paste => if (!v.pasteWaits()) continue,
            // A press on the grid, in order with its keys.
            .pointer_button => |pb| if (pb.pressed and pb.button == .left) {
                const k = if (pointer_scale > 0) v.geometry.outputScale() / pointer_scale else 1;
                v.plugin_panels.click(pb.x * k, pb.y * k, f.time_ms);
            },
            else => {},
        };
        const bar_event = e == .key or e == .text or e == .preedit or (e == .paste and !v.pasteWaits());
        // A panel turned off: what was sent to its grid is the text's.
        if (bar_event and !on_grid) if (@import("../find_bar.zig").FindBar.took(f, ei, click_id)) {
            if (e == .key) {
                v.trackMods(e.key);
                // Escape closes the bar here, so what's typed after
                // it in this frame goes to the text.
                // With the palette open, Escape is its (it closes);
                // else it closes the bar or panel that has the keys.
                if (e.key.pressed and e.key.sym == .escape and !v.palette_open and !v.prompt.open and !v.menu_up and !f.escape_taken) {
                    // The bar's own: zui closes it, after what came
                    // before in the frame (and takes the Escape).
                    if (v.find_bar.find.revealed and v.find_bar.place(f, f.targets[ei]) != null) {
                        f.focusAfter(click_id, ei);
                        continue;
                    }
                    // A panel's filter with text (#491): emptied first.
                    if (v.problems.out_filter.escape(f.targets[ei]) or v.problems.console_filter.escape(f.targets[ei])) {
                        f.escape_taken = true;
                        continue;
                    }
                    // The terminal's find bar's (#491): zui closes it,
                    // the grid given its keys back.
                    if (v.terminals.find.revealed and v.terminals.findOwns(f, f.targets[ei])) continue;
                    // Anywhere in the bottom panel (#369) but the
                    // terminal's grid (the shell's): it hides.
                    if (@import("dock.zig").holdsKeys(v, f, ei) and f.targets[ei] != v.terminals.grid_id and !v.hoverOpen() and !@import("composer.zig").takesEscape(v, f.targets[ei])) {
                        @import("dock.zig").hide(v);
                        f.escape_taken = true;
                        f.focusAfter(click_id, ei);
                        continue;
                    }
                    if (v.find_bar.find.revealed) {
                        v.find_bar.find.revealed = false;
                        f.escape_taken = true;
                        f.focusAfter(click_id, ei);
                        continue;
                    }
                }
                if (e.key.pressed) switch (v.keymap.press(e.key)) {
                    .action => |a| if (v.find_bar.passes(f, a, ei) or @import("rebase_list.zig").passes(v, f, a, ei)) {
                        if (try v.act(f, a, e.key, ei)) moved = true;
                    },
                    else => {},
                };
            }
            continue;
        };
        switch (e) {
            .key => |k| {
                v.trackMods(k);
                // Escape in the text closes a notice first (VS Code's
                // hides its notifications so); the next one is the
                // keymap's.
                // Signature help shown (#262): Escape hides it alone.
                if (k.pressed and k.sym == .escape and !f.escape_taken) if (v.servers) |sv| if (sv.signature.doc != null) {
                    try sv.dismissSignature();
                    f.escape_taken = true;
                    took = true;
                    continue;
                };
                // A hover popup open takes Escape (closing), not the text.
                if (k.pressed and k.sym == .escape and v.hoverOpen() and !f.escape_taken) {
                    took = true;
                    continue;
                }
                // A change's old lines shown in place (#419).
                if (k.pressed and k.sym == .escape and v.change_block != null and !v.palette_open and !f.escape_taken) {
                    v.change_block = null;
                    f.escape_taken = true;
                    took = true;
                    continue;
                }
                if (k.pressed and k.sym == .escape and v.notice.revealed and !v.palette_open and !f.escape_taken) {
                    v.notice.revealed = false;
                    f.escape_taken = true;
                    took = true;
                    continue;
                }
                // The completion popup's keys (#226), before the text's.
                if (try @import("completion.zig").key(v, k)) {
                    took = true;
                    moved = true;
                    if (k.sym == .escape) f.escape_taken = true;
                    continue;
                }
                // A snippet's tab stops (#558), before Vim's and the keymap's.
                if (try @import("snippeting.zig").key(v, k)) {
                    took = true;
                    moved = true;
                    continue;
                }
                // Vim's keys before the keymap's (#144).
                if (k.pressed and v.options.vim_mode and !textHidden(v)) if (vimKey(v, k)) |in| if (v.vim.takes(in)) {
                    const effect = try vimFeed(v, in);
                    if (effect != .pass) {
                        took = true;
                        moved = true;
                        if (k.sym == .escape) f.escape_taken = true;
                        try vimEffect(v, f, effect);
                        continue;
                    }
                };
                if (k.pressed) switch (v.keymap.press(k)) {
                    .action => |a| {
                        took = true;
                        // Insert mode's Enter and Backspace, kept for `.`.
                        if (v.options.vim_mode and (k.sym == .enter or k.sym == .backspace) and @as(u8, @bitCast(k.mods)) == 0) try v.vim.typedKey(if (k.sym == .enter) .enter else .backspace);
                        // The Welcome page shows: no text to edit.
                        if (textHidden(v) and editsText(a)) continue;
                        // Escape did something here (collapsed the
                        // carets): a toast over it stays.
                        if (k.sym == .escape) f.escape_taken = true;
                        if (try v.act(f, a, k, ei)) moved = true;
                    },
                    .pending => took = true,
                    .none => {},
                };
            },
            .text => |t| {
                if (drop_text or textHidden(v)) continue;
                // Vim's normal and visual modes: characters are commands.
                if (v.options.vim_mode and (v.vim.mode != .insert or v.vim.line_kind != 0)) {
                    var it = (std.unicode.Utf8View.init(t.slice()) catch continue).iterator();
                    while (it.nextCodepoint()) |c| try vimEffect(v, f, try vimFeed(v, .{ .char = c }));
                    moved = true;
                    continue;
                }
                if (v.options.vim_mode) try v.vim.typed(t.slice());
                try v.run(.{ .insert = .{ .text = t.slice() } });
                try @import("completion.zig").typed(v, t.slice());
                try lsp_info.typed(v, t.slice());
                moved = true;
            },
            .preedit => |p| if (!std.meta.eql(p, v.preedit)) {
                v.preedit = p;
                moved = true; // composing shows the caret
            },
            // Only text coming back answers the Ctrl+V: a paste event
            // for a read the selection changed under starts another.
            .paste => if (v.snippet_pending != null) {
                // A snippet waiting for `$CLIPBOARD` (#558): its default when none.
                _ = try @import("snippeting.zig").pasted(v, try f.paste());
                moved = true;
            } else if (v.paste_wanted) if (try f.paste()) |text| {
                v.paste_wanted = false;
                try v.run(.{ .insert = .{ .text = text } });
                moved = true;
            },
            .resize => |r| pointer_scale = r.scale,
            .keyboard_leave => {
                v.mods = .{};
                v.ctrl_down = false; // let go elsewhere, unseen
                v.preedit = .{};
                v.keymap.reset(); // a chord doesn't wait across focus changes
            },
            .pointer_button => |p| if (p.pressed and p.button == .left) {
                // The click's own modifiers too (#441): Alt's key events
                // may have gone elsewhere (the menu bar takes Alt).
                press_mods = v.mods;
                press_mods.alt = press_mods.alt or p.mods.alt;
                press_mods.shift = press_mods.shift or p.mods.shift;
                press_mods.ctrl = press_mods.ctrl or p.mods.ctrl;
                if (ei < f.targets.len and f.targets[ei] == click_id) {
                    // Into last frame's pixels, where the text was drawn.
                    const k = if (pointer_scale > 0) v.geometry.outputScale() / pointer_scale else 1;
                    try v.press(f, .{ .x = p.x * k, .y = p.y * k }, press_mods, p.time);
                    moved = true;
                }
            },
            else => {},
        }
    }
    return moved;
}

/// A key as vim reads it (#144): named keys and Ctrl+R; characters come
/// as text. Null: the keymap's (with Ctrl, Alt or Super).
fn vimKey(v: *const View, k: zui.Event.Key) ?@import("../vim.zig").Input {
    if (k.mods.ctrl and !k.mods.alt and !k.mods.super and !k.mods.shift and k.sym == .r and v.vim.mode != .insert) return .redo;
    if (k.mods.ctrl or k.mods.alt or k.mods.super) return null;
    return switch (k.sym) {
        .escape => .escape,
        .enter => .enter,
        .backspace => .backspace,
        .left => .left,
        .right => .right,
        .up => .up,
        .down => .down,
        .home => .home,
        .end => .end,
        else => null,
    };
}

/// A key or character to Vim (#144); a refusal (#557 review: `gc` with
/// no comment marker) said as a toast, not out of the frame.
fn vimFeed(v: *View, in: @import("../vim.zig").Input) Editor.Error!@import("../vim.zig").Effect {
    return v.vim.feed(v.editor, Buffer.local, in) catch |e| {
        const why = Editor.refusal(e) orelse return e;
        _ = v.toasts.show(why, .{});
        return .none;
    };
}

/// What vim left for the view: save, quit, the clipboard, a message.
fn vimEffect(v: *View, f: *zui.Ui.Frame, effect: @import("../vim.zig").Effect) !void {
    switch (effect) {
        .none, .pass => {},
        .save => v.save(),
        .quit => try vimQuit(v, f),
        .save_quit => {
            v.save();
            try vimQuit(v, f);
        },
        .copy => |text| _ = try f.copy(text),
        .paste => if (try f.paste()) |text| {
            try v.run(.{ .insert = .{ .text = text } });
        } else {
            v.paste_wanted = true;
        },
        .message => |m| v.say(.info, "{s}", .{m}),
    }
}

/// `:q`: as the menu's Quit (unsaved work kept or asked about).
fn vimQuit(v: *View, f: *zui.Ui.Frame) !void {
    if ((try v.changedDocs(f.arena)).len == 0 or try hot_exit.keep(v, f.arena)) v.close(f) else {
        v.callOff();
        v.close_dialog = true;
    }
}

/// Does what a key bound to `a` asks (key `k`); true when the
/// selection moved.
/// `ei`: the key's event.
pub fn act(v: *View, f: *zui.Ui.Frame, a: keymap.Action, k: zui.Event.Key, ei: usize) !bool {
    // Menus come here too, not only keys (review of #413).
    if (textHidden(v) and editsText(a)) return false;
    // Ctrl+PageUp/Down with a control of the dock's keys: its tabs
    // (#369), not the editor's.
    if ((a == .next_tab or a == .previous_tab) and @import("dock.zig").holdsKeys(v, f, ei)) {
        @import("dock.zig").cycleFrom(v, f, a == .previous_tab, ei);
        return true;
    }
    // A split's keys moved by a binding: what comes after it this frame
    // is the new split's too, as Alt+Left's (#593 review).
    if (a == .focus_next_terminal_split or a == .focus_previous_terminal_split) {
        if (v.terminals.stepSplit(a == .focus_previous_terminal_split)) {
            v.terminals.focus_grid = true;
            f.focusAfter(v.terminals.current().?.id, ei);
        }
        return true;
    }
    switch (a) {
        .command => |bound| {
            // A line break bound to a key is the document's (#17).
            var cmd = bound;
            if (cmd == .insert and std.mem.eql(u8, cmd.insert.text, "\n")) if (v.document) |d| {
                cmd.insert.text = d.eol.text();
            };
            // A selection command with no pattern asks for one; what's
            // typed after the shortcut goes to its field.
            if (PromptKind.of(cmd)) |kind| {
                if (k.repeat) return false;
                v.palette_open = false;
                v.prompt.show(kind);
                // The chord's last key types its letter right after:
                // not the field's.
                const own_text = !k.mods.ctrl and !k.mods.alt and !k.mods.super and ei + 1 < f.events.len and f.events[ei + 1] == .text;
                f.focusAfter(Prompt.fieldId(f), if (own_text) ei + 1 else ei);
                try zui.widgets.textInputSelectAll(f, Prompt.fieldId(f)); // the last pattern, typed over
                return false;
            }
            if (Editor.summarizes(cmd)) {
                if (k.repeat) return false; // held, a sort or split runs once
                _ = v.runLocalSummary(f.arena, cmd) catch |e| if (Editor.refusal(e) == null) return e;
                return true;
            }
            try v.run(cmd);
            return true;
        },
        .copy => try v.copy(f, false),
        .cut => {
            try v.copy(f, true);
            return true;
        },
        .option => |o| {
            // Checked when bound (keymap.json).
            v.setOption(o.name, o.value) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            };
        },
        .paste => if (try f.paste()) |text| {
            try v.run(.{ .insert = .{ .text = text } });
            return true;
        } else {
            v.paste_wanted = true;
        },
        .open_find, .open_replace => {
            v.palette_open = false; // from the palette's field: the bar instead
            // What's typed after the shortcut goes to the query.
            try v.find_bar.show(f, v.editor, a == .open_replace, ei);
        },
        .open_project_search => if (v.hasProject()) {
            v.palette_open = false;
            // In the side bar (#488): the view in its place hidden.
            @import("places.zig").clearFor(v, .search);
            try v.project.show(v.editor.gpa, v.editor);
            // What's typed after the shortcut goes to the query.
            f.focusAfter(ProjectPanel.queryId(f), ei);
        },
        .open_palette => {
            if (!v.palette_open) v.palette_return = f.input.?.focused;
            try v.openPalette(.commands);
            f.focusAfter(zui.widgets.paletteFieldId(f, view_mod.palette_src, 0), ei);
        },
        // A command's (#482): as its entry says.
        else => {
            const s = commands.find(@tagName(a)).?;
            if (k.repeat and !s.repeats) return false; // held, most run once
            if (s.opens_palette and !v.palette_open) v.palette_return = f.input.?.focused;
            if (s.key) |run_key| try run_key(v, s.name) else _ = try s.run(v, .{ .arena = f.arena, .author = Buffer.local, .name = s.name, .args = .empty });
            // What's typed after its key goes to the palette it opened,
            // but a chord's last key's own letter (Ctrl+K P's p).
            if (s.opens_palette and v.palette_open) {
                const own_text = !k.mods.ctrl and !k.mods.alt and !k.mods.super and ei + 1 < f.events.len and f.events[ei + 1] == .text;
                f.focusAfter(zui.widgets.paletteFieldId(f, view_mod.palette_src, 0), if (own_text) ei + 1 else ei);
            }
            if (s.redraw) f.redrawIn(0);
            return s.moves;
        },
    }
    return false;
}

/// The command palette, while open: the commands that need no
/// arguments, with their shortcuts; true when it ran one.
/// Quick open's list (#118): the files under the project's root, as
/// project search walks them (ignore rules apply), again each time it
/// opens.
// ponytail: walked on the frame that opens it (48 ms on angular's 11,729
// files); a walk on a worker thread, the list filling in, past that.
pub fn listProjectFiles(v: *View) !void {
    const gpa = v.editor.gpa;
    // Nothing points into the arena while it's reset and walked into
    // (a walk that fails leaves no list).
    v.project_files = &.{};
    if (v.files_arena) |*a| _ = a.reset(.retain_capacity) else v.files_arena = .init(gpa);
    v.project_files = try walkProject(v, v.files_arena.?.allocator()) orelse &.{};
}

/// The project's files (ignore rules apply), sorted, in `a`; null when
/// its folder couldn't be read (not the same as none there).
pub fn walkProject(v: *View, a: std.mem.Allocator) !?[]const []const u8 {
    // Project search's Io: set where swala searches (main, tests).
    const io = (v.project.background orelse return null).io;
    var root = std.Io.Dir.cwd().openDir(io, v.project.root, .{ .iterate = true }) catch |e| {
        log.warn("{s} not read: {t}", .{ v.project.root, e });
        return null;
    };
    defer root.close(io);
    return try @import("../project/walk.zig").files(a, io, root, .{}, null);
}

/// Opens the palette listing `mode`'s items: from one list to the
/// other, its own from an empty query.
pub fn openPalette(v: *View, mode: view_mod.PaletteMode) !void {
    // The box (#347): its query becomes the list's prefix, anew if it
    // was open on another list (its caret at the end).
    if (prefix.isBox(mode)) {
        if (mode == .workspace_symbols) v.ws_query_hash = null;
        if (!v.palette_open) v.palette_walked = false;
        if (v.palette_open) {
            if (prefix.isBox(v.palette_mode) and prefix.modeOf(v.palette_query.items) == mode) return;
            v.palette_restart = true;
        }
        v.palette_query.clearRetainingCapacity();
        try v.palette_query.appendSlice(v.editor.gpa, prefix.of(mode).prefix);
        v.palette_mode = mode;
        v.palette_open = true;
        v.symbols_fresh = mode == .symbols;
        try walkOnce(v);
        return;
    }
    if (mode != v.palette_mode) v.palette_query.clearRetainingCapacity();
    v.palette_mode = mode;
    if (mode == .files) try v.listProjectFiles();
    v.palette_open = true;
}

/// Quick open (the `quick_open` command): the palette of the project's
/// files.
pub fn quickOpen(v: *View) Editor.Error!void {
    v.openPalette(.files) catch return error.OutOfMemory;
}

/// Opens `rel`, a path from the project's root, in a tab.
pub fn openProjectFile(v: *View, f: *zui.Ui.Frame, rel: []const u8) !bool {
    const root = v.project.root;
    const path = if (std.mem.eql(u8, root, ".")) rel else try std.fmt.allocPrint(f.arena, "{s}/{s}", .{ root, rel });
    return try v.openFile(path);
}

/// View › Explorer (the `toggle_explorer` command): the side bar shown,
/// the tree read again, or hidden.
pub fn toggleExplorer(v: *View) Editor.Error!void {
    // No folder: shown on its Open Folder page (`explorer_empty`).
    // Another view in its side bar: the explorer instead (#497: only
    // its own side bar's).
    if (!v.explorer.shown) @import("places.zig").clearFor(v, .explorer);
    const io = if (v.project.background) |bg| bg.io else null;
    v.explorer.toggle(v.editor.gpa, io, v.project.root) catch return error.OutOfMemory;
}

/// Ctrl+Shift+E (#145): the explorer shown (in Source Control's place)
/// and given the keys; shown already, only the keys.
/// The explorer shown in the side bar (the views in its place hidden).
pub fn showExplorer(v: *View) Editor.Error!bool {
    if (!v.hasProject()) return false;
    if (!v.explorer.shown) try toggleExplorer(v);
    return v.explorer.shown;
}

/// New File in the explorer (#355): a name field under the selected
/// folder; slashes make folders.
pub fn newFileInExplorer(v: *View) Editor.Error!void {
    if (try showExplorer(v)) try v.explorer.startNew(v.editor.gpa, .file);
}

/// New Folder in the explorer (#355).
pub fn newFolderInExplorer(v: *View) Editor.Error!void {
    if (try showExplorer(v)) try v.explorer.startNew(v.editor.gpa, .folder);
}

/// The explorer's tree read again from the disk (#355).
pub fn refreshExplorer(v: *View) Editor.Error!void {
    if (!try showExplorer(v)) return;
    try v.explorer.refresh(v.editor.gpa, if (v.project.background) |bg| bg.io else null, v.project.root);
}

/// Every folder of the explorer closed (#355).
pub fn collapseExplorer(v: *View) Editor.Error!void {
    if (try showExplorer(v)) try v.explorer.collapseAll(v.editor.gpa);
}

pub fn focusExplorer(v: *View) Editor.Error!void {
    // No folder: its Open Folder page's button (#606 review).
    if (!v.explorer.shown) try toggleExplorer(v);
    v.explorer.focus_list = true;
}

/// Ctrl+Shift+M (#145): the problems panel open and given the keys.
/// The caret to the first line of the next change against HEAD (#23),
/// or the one before (`back`), wrapping round, as VS Code's Alt+F5.
pub fn goToChange(v: *View, back: bool) !void {
    const hunks = v.git_marks.hunks;
    if (hunks.len == 0) return;
    const b = &v.editor.buffer;
    const line = b.text.lineOf((try v.editor.selectionsOf(Buffer.local)).caret(b, 0)) orelse return;
    const count = v.lines.count();
    var pick: ?usize = null;
    for (hunks, 0..) |h, k| {
        const at = @min(h.b, count -| 1);
        if (back) {
            if (at < line) pick = k;
        } else if (at > line) {
            pick = k;
            break;
        }
    }
    const k = pick orelse if (back) hunks.len - 1 else 0;
    const start = v.lines.start(@min(hunks[k].b, count -| 1));
    try v.run(.{ .select = .{ .tail = start, .head = start } });
}

/// The diff view (#24), at the change on the caret's line or after it.
pub fn openDiff(v: *View) void {
    const b = &v.editor.buffer;
    const caret = (v.editor.selectionsOf(Buffer.local) catch return).caret(b, 0);
    v.diff_view.open(@intCast(b.text.lineOf(caret) orelse 0));
}

/// Review Changes (#156): every changed file against HEAD.
pub fn reviewChanges(v: *View) void {
    v.review.open();
    v.scm.stale = true; // its files from a fresh status
}

/// Revert Change (#156): in Review Changes the selected row's change,
/// in the diff view its selected row's, else the one at the caret's
/// line: back to HEAD's lines, one undo step, unsaved.
pub fn revertChange(v: *View) !void {
    if (v.review.shown) return @import("review.zig").revertSelected(v);
    if (textHidden(v)) return v.say(.info, "No file shown to roll back.", .{});
    const m = &v.git_marks;
    if (!marksShown(v)) {
        v.say(.info, "Still comparing with HEAD; try again in a moment.", .{});
        return;
    }
    const k = (if (v.diff_view.shown) v.diff_view.selected_hunk else hunkAtCaret(v)) orelse m.hunks.len;
    if (k >= m.hunks.len) {
        v.say(.info, "No change against HEAD here.", .{});
        return;
    }
    const h = m.hunks[k];
    try revertHunk(v, m.baseLines(h.a, h.a_len), h);
}

/// Roll back lines (#417): in the change `h` (HEAD→text), HEAD's removed
/// lines in `head` back and the text's added lines in `work` gone, the
/// others kept as they are; one undo step.
pub fn revertLines(v: *View, h: @import("../git/diff.zig").Hunk, head: []const u32, work: []const u32) !void {
    if (textHidden(v)) return v.say(.info, "No file shown to roll back.", .{});
    const m = &v.git_marks;
    if (!marksShown(v)) {
        v.say(.info, "Still comparing with HEAD; try again in a moment.", .{});
        return;
    }
    const gpa = v.editor.gpa;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // HEAD's lines of the change split once, then picked in the order
    // given; the work lines picked through a set: linear in the change
    // (#469).
    var old: std.ArrayList([]const u8) = .empty;
    {
        const span = m.baseLines(h.a, h.a_len);
        var at: usize = 0;
        while (at < span.len) {
            const end = if (std.mem.indexOfScalarPos(u8, span, at, '\n')) |e| e + 1 else span.len;
            try old.append(a, span[at..end]);
            at = end;
        }
    }
    var base: std.ArrayList([]const u8) = .empty;
    for (head) |n| try base.append(a, if (n >= h.a and n - h.a < old.items.len) old.items[n - h.a] else m.baseLines(n, 1));
    var picked: std.AutoHashMapUnmanaged(u32, void) = .empty;
    for (work) |n| try picked.put(a, n, {});
    var kept: std.ArrayList([]const u8) = .empty;
    const count = v.lines.count();
    const len = v.editor.buffer.len();
    for (h.b..h.b + h.b_len) |i| {
        if (picked.contains(@intCast(i))) continue;
        const from = v.lines.start(@intCast(i));
        const to = if (i + 1 < count) v.lines.start(@intCast(i + 1)) else len;
        try kept.append(a, v.editor.buffer.text.copy(from, try a.alloc(u8, to - from)));
    }
    try revertHunk(v, try @import("../staging.zig").linesBack(a, base.items, kept.items), h);
}

/// Whether the HEAD marks are for the document shown as it is: its
/// path as well as its count of changes (another file shown in the same
/// frame can have the same count, #469).
fn marksShown(v: *View) bool {
    const m = &v.git_marks;
    if (!m.current(v.editor.buffer.changes)) return false;
    const d = v.document orelse return false;
    return !d.isUntitled() and std.mem.eql(u8, m.path.items, d.path) and m.owner == v.openingSerial();
}

/// Roll back file (#415, `revert_file`): the whole text back to HEAD's,
/// one undo step, unsaved.
pub fn revertFile(v: *View) !void {
    return revertFileAs(v, Buffer.local);
}

/// `revertFile` by `author`: its selection and undo history, not the
/// person's (#469).
pub fn revertFileAs(v: *View, author: Buffer.Author) !void {
    // The person's roll back acts on the text they see (#469).
    if (author == Buffer.local and textHidden(v)) return v.say(.info, "No file shown to roll back.", .{});
    const m = &v.git_marks;
    if (!marksShown(v)) {
        v.say(.info, "Still comparing with HEAD; try again in a moment.", .{});
        return;
    }
    const base = m.base orelse {
        v.say(.info, "{s}: nothing to roll back to.", .{@TypeOf(m.*).why(m.kind)});
        return;
    };
    // A file new to the repository (#486): rolled back is deleted.
    if (m.kind == .untracked or m.kind == .added) return rollBackNew(v, author);
    if (m.hunks.len == 0) {
        v.say(.info, "No changes against HEAD.", .{});
        return;
    }
    if (author == Buffer.local) v.trailing = null;
    const e = v.editor;
    // Only what differs replaced: other authors' carets and marks
    // outside it stay where they are.
    const old = try e.buffer.text.dupe(e.gpa, 0, e.buffer.len());
    defer e.gpa.free(old);
    const d = @import("../format.zig").smallestEdit(old, base) orelse return;
    e.run(author, .{ .select = .{ .tail = d.from, .head = d.to } }) catch |err| return skipConflict(err);
    e.run(author, .{ .insert = .{ .text = d.text } }) catch |err| return skipConflict(err);
    e.run(author, .{ .select = .{ .tail = d.from, .head = d.from } }) catch |err| return skipConflict(err);
}

/// Roll back of a file not in HEAD: an untracked one deleted, asked
/// first in Source Control's "Roll Back Changes?"; the person's alone
/// (it deletes a file). One staged as new is left to unstage first.
fn rollBackNew(v: *View, author: Buffer.Author) !void {
    const doc = v.document orelse return;
    const name = std.fs.path.basename(doc.path);
    if (author != Buffer.local) return v.say(.info, "{s} is new: rolling it back deletes it, so only from the window.", .{name});
    if (v.git_marks.kind == .added) return v.say(.info, "{s} is staged as a new file: unstage it first, then Roll back deletes it.", .{name});
    if (doc.modified()) return v.say(.info, "Save or undo your edits to {s} first.", .{name});
    const io = if (v.files) |fs| fs.io else return;
    var c = (@import("../staging.zig").Ctx.open(v.editor.gpa, io, doc.path) catch null) orelse
        return v.say(.info, "{s}: its folder isn't in the repository's work tree.", .{name});
    defer c.deinit();
    // Asked about by its place in the work tree, not the path it was
    // opened by (a linked folder's needn't end with `c.rel`).
    const tree = c.repo.work_tree orelse return;
    const full = try std.fs.path.join(v.editor.gpa, &.{ tree, c.rel });
    defer v.editor.gpa.free(full);
    try @import("scm_actions.zig").askOne(v, full, c.rel, 'U');
}

fn skipConflict(err: anyerror) !void {
    if (err == error.Conflict) return;
    return @as(@import("../Editor.zig").Error, @errorCast(err));
}

/// The change against HEAD on the caret's line.
pub fn hunkAtCaret(v: *View) ?u32 {
    const b = &v.editor.buffer;
    const caret = (v.editor.selectionsOf(Buffer.local) catch return null).caret(b, 0);
    const line = b.text.lineOf(caret) orelse return null;
    const count = v.lines.count();
    for (v.git_marks.hunks, 0..) |h, k| {
        const first = if (h.b_len == 0) @min(h.b, count -| 1) else h.b;
        const last = if (h.b_len == 0) first + 1 else h.b + h.b_len;
        if (line >= first and line < last) return @intCast(k);
    }
    return null;
}

/// Lines `h.b .. h.b + h.b_len` of the text shown made `was` (HEAD's
/// lines `h.a ..`): one edit, the caret at its start.
pub fn revertHunk(v: *View, was: []const u8, h: @import("../git/diff.zig").Hunk) !void {
    const count = v.lines.count();
    const len = v.editor.buffer.len();
    const from = if (h.b < count) v.lines.start(h.b) else len;
    const to = if (h.b + h.b_len < count) v.lines.start(h.b + h.b_len) else len;
    try v.run(.{ .select = .{ .tail = from, .head = to } });
    try v.run(.{ .insert = .{ .text = was } });
    try v.run(.{ .select = .{ .tail = from, .head = from } });
}

/// What the change at the caret's line was (#23): `showChangeAt`.
pub fn showChange(v: *View) void {
    const b = &v.editor.buffer;
    const caret = (v.editor.selectionsOf(Buffer.local) catch return).caret(b, 0);
    const line = b.text.lineOf(caret) orelse return;
    const count = v.lines.count();
    for (v.git_marks.hunks, 0..) |h, k| {
        const first = if (h.b_len == 0) @min(h.b, count -| 1) else h.b;
        const last = if (h.b_len == 0) first + 1 else h.b + h.b_len;
        if (line >= first and line < last) {
            // In place (#419), and said, as before.
            @import("change_block.zig").open(v, @intCast(k));
            return showChangeAt(v, @intCast(k));
        }
    }
    v.say(.info, "No change against HEAD on line {d}.", .{line + 1});
}

/// Change `k` against HEAD in words, with HEAD's text of its lines, in a
/// notice (read out as it appears).
pub fn showChangeAt(v: *View, k: u32) void {
    const m = &v.git_marks;
    if (k >= m.hunks.len) return;
    const h = m.hunks[k];
    var buf: [240]u8 = undefined;
    const was = oneLine(&buf, m.baseLines(h.a, h.a_len));
    if (h.a_len == 0) {
        v.say(.info, "Lines {d} to {d} added since HEAD.", .{ h.b + 1, h.b + h.b_len });
    } else if (h.b_len == 0) {
        v.say(.info, "{s} deleted since HEAD at line {d}, was: {s}", .{ if (h.a_len == 1) "A line" else "Lines", @min(h.b + 1, v.lines.count()), was });
    } else v.say(.info, "Line {d}{s} changed since HEAD, was: {s}", .{ h.b + 1, if (h.b_len > 1) " on" else "", was });
}

/// `text`'s lines joined by " / ", cut to fit `buf` (with "…").
fn oneLine(buf: []u8, text: []const u8) []const u8 {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
    var first = true;
    while (it.next()) |l| {
        const sep: []const u8 = if (first) "" else " / ";
        first = false;
        for ([_][]const u8{ sep, l }) |part| for (part) |c| {
            if (n + 3 >= buf.len) {
                @memcpy(buf[n..][0..3], "…");
                return buf[0 .. n + 3];
            }
            buf[n] = c;
            n += 1;
        };
    }
    return buf[0..n];
}

/// The shown file's concealed values (#220) shown, or hidden again.
pub fn toggleConceal(v: *View) void {
    v.editor.values_shown = !v.editor.values_shown;
}

/// Tab moves the focus between regions, or types a tab again (#148),
/// said in a toast.
pub fn toggleTabMovesFocus(v: *View) void {
    v.tab_moves_focus = !v.tab_moves_focus;
    _ = v.toasts.show(if (v.tab_moves_focus) "Tab moves the focus" else "Tab types a tab", .{});
}

/// The keys a keyboard or screen reader user needs (#148), in a notice
/// (read out as it appears), with the keys bound now.
pub fn showAccessibilityHelp(v: *View) void {
    var b: [2][32]u8 = undefined;
    const km = &v.keymap;
    v.say(.info, "Accessibility help: F6 and Shift+F6 move between the text, the panels, the status bar and the side bar. {s} opens the command palette. {s}: Tab {s}. Escape closes this.", .{
        km.shortcut(&b[0], "open_palette") orelse "The View menu",
        km.shortcut(&b[1], "toggle_tab_moves_focus") orelse "Toggle Tab Key Moves Focus",
        if (v.tab_moves_focus) "now moves the focus; again, it types a tab" else "now types a tab; pressed, it moves the focus instead",
    });
}

/// The text's zoom levels (#88), as VS Code's and GNOME's: 10% steps.
const zoom_min = 50;
const zoom_max = 300;
const zoom_step = 10;

/// The text one step bigger (Ctrl+=, Ctrl+wheel up).
pub fn zoomIn(v: *View) void {
    setZoom(v, @min(zoom_max, v.zoom + zoom_step));
}

/// The text one step smaller (Ctrl+-, Ctrl+wheel down).
pub fn zoomOut(v: *View) void {
    setZoom(v, @max(zoom_min, v.zoom -| zoom_step));
}

/// The text back to `font_size` (Ctrl+0).
pub fn zoomReset(v: *View) void {
    setZoom(v, 100);
}

/// The whole window one step bigger (Ctrl+Shift+=, #191): zui builds
/// every frame at it (`Ui.zoom`), panels, popups and the settings
/// window too.
pub fn windowZoomIn(v: *View) void {
    setWindowZoom(v, @min(zoom_max, v.window_zoom + zoom_step));
}

/// The whole window one step smaller (Ctrl+Shift+-).
pub fn windowZoomOut(v: *View) void {
    setWindowZoom(v, @max(zoom_min, v.window_zoom -| zoom_step));
}

/// The whole window back to `window_zoom` (Ctrl+Shift+0).
pub fn windowZoomReset(v: *View) void {
    setWindowZoom(v, v.options.window_zoom);
}

fn setWindowZoom(v: *View, percent: u16) void {
    v.window_zoom = percent;
    var buf: [16]u8 = undefined;
    _ = v.toasts.show(std.fmt.bufPrint(&buf, "Window {d}%", .{percent}) catch unreachable, .{});
}

/// The zoom at `percent`, said in a toast (a status for screen readers).
/// The terminal's zoom a step (`zoom_in`, `zoom_out`) or back
/// (`zoom_reset`), said as the text's is (#398).
pub fn terminalZoom(v: *View, a: @import("../keymap.zig").Action) void {
    v.terminal_zoom = switch (a) {
        .zoom_in => @min(zoom_max, v.terminal_zoom + zoom_step),
        .zoom_out => @max(zoom_min, v.terminal_zoom -| zoom_step),
        else => 100,
    };
    var buf: [24]u8 = undefined;
    _ = v.toasts.show(std.fmt.bufPrint(&buf, "Terminal {d}%", .{v.terminal_zoom}) catch unreachable, .{});
}

fn setZoom(v: *View, percent: u16) void {
    v.zoom = percent;
    var buf: [16]u8 = undefined;
    _ = v.toasts.show(std.fmt.bufPrint(&buf, "Text {d}%", .{percent}) catch unreachable, .{});
}

pub fn focusProblems(v: *View) Editor.Error!void {
    @import("dock.zig").show(v, .problems);
}

/// View › Source Control (the `toggle_source_control` command, #168):
/// the repository's changes in the side bar, in the explorer's place,
/// or hidden.
pub fn toggleSourceControl(v: *View) Editor.Error!void {
    if (v.scm.shown) {
        v.scm.shown = false;
        return;
    }
    if (!v.hasProject()) return;
    @import("places.zig").clearFor(v, .source_control);
    v.scm.shown = true;
    v.scm.stale = true;
}

/// What a missing file dialog needs, said after "no file dialog": the
/// portal on Linux; Windows always has one (#615).
pub const portal_hint = if (@import("builtin").os.tag == .linux) " (xdg-desktop-portal)" else "";

/// Whether the desktop has a file dialog to open files with (Linux: the
/// FileChooser portal, with a session bus; Windows: its own, #615).
fn canOpen(f: *const zui.Ui.Frame) bool {
    const os = @import("builtin").os.tag;
    return (os == .linux or os == .windows) and f.desktop != null;
}

/// File › New: an untitled file in a new tab (the `new_file` command).
pub fn newFile(v: *View) Editor.Error!void {
    const fs = v.files orelse return;
    const o = fs.untitled() catch return error.OutOfMemory;
    v.showOpen(o) catch return error.OutOfMemory;
}

/// File › Open… (the `open_file` command): the dialog is asked for in
/// the frame (`openChosen`).
pub fn openFile_(v: *View) Editor.Error!void {
    v.open_wanted = .files;
}

/// Whether a folder is open as the project (#122: none until one is
/// named or opened); without one, says how to open one.
pub fn hasProject(v: *View) bool {
    if (v.project.root.len > 0) return true;
    var buf: [64]u8 = undefined;
    const key = v.keymap.shortcut(&buf, "open_folder") orelse "File › Open Folder…";
    v.say(.info, "No folder is open: open one ({s}) to search it, list its files or see its tree.", .{key});
    return false;
}

/// Whether `a` acts on the text shown (typing, selections, the
/// clipboard), not the window.
/// No text shows to act on (a page, the empty group, a binary file's
/// page): editing commands do nothing, from keys, menus or the palette.
pub fn textHidden(v: *const View) bool {
    return v.pageShown() or tabs.emptyShown(v) or binary_page.shown(v) or @import("notebook_view.zig").shown(v) or @import("image_view.zig").shown(v);
}

pub fn editsText(a: keymap.Action) bool {
    return switch (a) {
        .command => |c| c != .find and c != .next_problem and c != .previous_problem,
        .cut, .copy, .paste => true,
        .option, .open_find, .open_replace, .open_palette, .open_project_search => false,
        else => commands.find(@tagName(a)).?.edits_text,
    };
}

/// File › Open Folder… (the `open_folder` command): the folder dialog,
/// asked for in the frame (`openChosen`); the folder chosen is the
/// project (`setProject`).
pub fn openFolder(v: *View) Editor.Error!void {
    v.open_wanted = .folder;
}

/// Asks the folder dialog for a folder to open in a new window (#552).
pub fn openFolderInNewWindow(v: *View) Editor.Error!void {
    v.open_wanted = .folder_window;
}

/// Whether a new window can start here: Linux, and main set a launcher.
pub fn canStartWindows(v: *const View) bool {
    return @import("../new_window.zig").supported and v.window_launcher != null;
}

/// Another swala window with nothing open, its failure said.
pub fn newWindow(v: *View) Editor.Error!void {
    if (try newWindowFor(v, null)) |why| sayNoWindow(v, why);
}

/// A new window's failure, said the same way from every path.
pub fn sayNoWindow(v: *View, why: []const u8) void {
    v.say(.warning, "Couldn't open a new window: {s}.", .{why});
}

/// Starts a new window on `folder` (absolute, or inside the folder open;
/// null: the Welcome tab). Returns why not: no launcher, not a folder,
/// the folder this window has open, swala not started.
// ponytail: only this window's folder is refused; another swala with
// the same folder shares its session and hot-exit backups (one's sweep
// can delete the other's) until #551's story 2 focuses that window.
/// Why no window can start at all.
pub const cant = "this system can't open new swala windows yet";

pub fn newWindowFor(v: *View, folder: ?[]const u8) error{OutOfMemory}!?[]const u8 {
    const nw = @import("../new_window.zig");
    const launcher = v.window_launcher orelse return cant;
    if (!nw.supported) return cant;
    const fs = v.files orelse return "swala isn't set up to start it here";
    var arena: std.heap.ArenaAllocator = .init(v.editor.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var real: ?[]const u8 = null;
    if (folder) |f0| {
        const f = if (std.fs.path.isAbsolute(f0) or v.project.root.len == 0) f0 else try std.fs.path.join(a, &.{ v.project.root, f0 });
        var dir = std.Io.Dir.cwd().openDir(fs.io, f, .{}) catch return "that isn't a folder swala can open";
        defer dir.close(fs.io);
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const n = dir.realPathFile(fs.io, ".", &buf) catch return "that isn't a folder swala can open";
        real = try a.dupe(u8, buf[0..n]);
        if (@import("file_menu.zig").realRootOf(v)) |mine| if (std.mem.eql(u8, mine, real.?)) return "that folder is open in this window";
    }
    var none: std.process.Environ.Map = .init(a);
    const from = if (fs.env) |e| &e.process else &none;
    // Past `max_waiting`, at once, without a token.
    if (v.window_waits.items.len >= nw.max_waiting) {
        var env = try nw.environ(a, from);
        defer env.deinit();
        return startWith(launcher, try nw.argv(a, env.get("APPIMAGE"), real), &env);
    }
    // Else started in a frame once zui has a launch token for it
    // (z-ui#1040), so its window comes to the front. The wait's own
    // arena holds what it starts with.
    const gpa = v.editor.gpa;
    try v.window_waits.ensureUnusedCapacity(gpa, 1);
    const w = try gpa.create(nw.Waiting);
    w.arena = .init(gpa);
    errdefer {
        w.arena.deinit();
        gpa.destroy(w);
    }
    const wa = w.arena.allocator();
    w.env = try nw.environ(wa, from);
    w.argv = try nw.argv(wa, w.env.get("APPIMAGE"), if (real) |r| try wa.dupe(u8, r) else null);
    w.request = null;
    w.asked_ms = 0;
    v.window_waits.appendAssumeCapacity(w);
    return null;
}

fn startWith(launcher: @import("../new_window.zig").Launcher, args: []const []const u8, env: *const std.process.Environ.Map) error{OutOfMemory}!?[]const u8 {
    launcher.start(args, env) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Unsupported => cant,
        error.SpawnFailed => "swala couldn't be started again",
    };
    return null;
}

/// Each frame: windows waiting for their launch token (z-ui#1040)
/// asked for one, started with it once it comes, without it when none
/// can be made or after `token_ms`; a failure said.
pub fn pumpWindows(v: *View, f: *zui.Ui.Frame) error{OutOfMemory}!void {
    const nw = @import("../new_window.zig");
    var i: usize = 0;
    while (i < v.window_waits.items.len) {
        const w = v.window_waits.items[i];
        var go = false;
        if (w.request == null) {
            if (f.launchToken()) |r| {
                w.request = r;
                w.asked_ms = f.time_ms;
            } else go = true;
        } else {
            for (f.launch_tokens) |ans| if (ans.request == w.request.?) {
                go = true;
                if (ans.token) |t| try w.env.put(t.kind.env(), t.text());
            };
            if (!go and f.time_ms - w.asked_ms >= nw.token_ms) go = true;
        }
        if (!go) {
            f.redrawIn(nw.token_ms);
            i += 1;
            continue;
        }
        _ = v.window_waits.orderedRemove(i);
        defer {
            w.env.deinit();
            w.arena.deinit();
            v.editor.gpa.destroy(w);
        }
        const why = if (v.window_launcher) |l| try startWith(l, w.argv, &w.env) else cant;
        if (why) |y| sayNoWindow(v, y);
    }
}

/// Makes the folder `path` (absolute) the project: project search
/// stops, quick open lists it next time, the explorer (shown) reads it,
/// the language servers start again in it. Its caller closes the tabs first (`switchFolder`).
/// Whether any of `strokes` types text over the terminal.
fn typesAny(strokes: anytype) bool {
    for (strokes) |st| if (@import("../terminal/keys.zig").typesText(st.key, st.ctrl, st.alt)) return true;
    return false;
}

pub fn setProject(v: *View, sources: ?*zui.Sources, path: []const u8) error{OutOfMemory}!void {
    const gpa = v.editor.gpa;
    const owned = try gpa.dupe(u8, path);
    // No folder (Close Folder, #636): servers start in the working
    // folder, as at a start with none.
    // ponytail: the working folder, not the file's; per-file roots
    // (the nearest build file) would be better.
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const server_root = if (path.len > 0) owned else if (v.files) |fs| (if (std.Io.Dir.cwd().realPathFile(fs.io, ".", &cwd_buf)) |n| cwd_buf[0..n] else |_| "/") else "/";
    if (v.servers) |s| s.setRoot(sources, server_root) catch |e| {
        gpa.free(owned);
        return e;
    };
    v.project.stop(gpa);
    // What was cut or copied names a path in the old folder (#556
    // review): pasted in this one it'd be another file.
    if (v.file_menu.clip) |c| {
        gpa.free(c);
        v.file_menu.clip = null;
    }
    // Runs are the old folder's too (#571 review).
    @import("runnables.zig").forget(v);
    // A session is the old folder's: ended, so another folder's
    // breakpoints never go to its program (#325 review).
    if (v.debugging) |d| {
        d.restart_after = false; // no restart in the new folder (#326 review)
        try d.session.stop(true);
        // What it said and answered stays with its folder (#327 review),
        // what it says while it ends too (#484 review).
        d.session.console_muted = true;
        d.session.forgetEvaluations();
        d.console.clear(@import("../debug/Session.zig").console_channel);
        v.terminals.keepRun(.debugger, null);
        v.terminals.keepRun(.agent, null);
    }
    v.palette_open = false; // quick open lists the old folder's files
    v.explorer.cancelNew(gpa); // its parent was the old folder's (#379 review)
    if (v.project_root) |r| gpa.free(r);
    v.project_root = owned;
    v.project.root = owned;
    if (owned.len > 0) v.noteRecent(.folder, owned);
    // Its tree shown, read again (#164: a folder opened is plain to see).
    v.explorer.hide();
    v.scm.shown = false;
    v.scm.forget();
    v.branches.close(gpa); // its rows were the old folder's (#469)
    v.remotes.close(gpa);
    v.stashes.forget(); // a Drop Stash? asked about the old folder's (#478 review)
    v.review.forget(); // the old folder's stash, or its files
    v.review.stale = true;
    v.outline_shown = false;
    v.debug_shown = false;
    v.composer_shown = false;
    v.plugins_shown = false;
    v.project.open = false;
    if (owned.len == 0) return; // no tree to show (#636)
    const io = if (v.project.background) |bg| bg.io else null;
    try v.explorer.toggle(gpa, io, owned);
}

/// Asks the desktop's open dialog (`open_wanted`), and opens each file
/// an answer (`Frame.chosen`) names in a tab, the last shown. Without a
/// dialog, or when it fails, the window says so.
pub fn openChosen(v: *View, f: *zui.Ui.Frame) !void {
    if (v.open_dialog) |asked| for (f.chosen) |c| if (c.id == asked) {
        v.open_dialog = null;
        const folder = v.open_kind != .files;
        switch (c.result) {
            .chosen => if (v.open_kind == .folder_window) {
                if (c.paths.len > 0) if (try newWindowFor(v, c.paths[0])) |why| sayNoWindow(v, why);
            } else if (folder) {
                if (c.paths.len > 0) try v.switchFolder(f, c.paths[0]);
            } else for (c.paths) |path| {
                _ = try v.openFile(path);
            },
            .cancelled => {},
            .failed => v.say(.warning, "{s}: the file dialog failed, or chose a place that isn't a local folder.", .{nothing(folder)}),
        }
    };
    const kind = v.open_wanted orelse return;
    // One dialog at a time: the same one asked again while it's up is
    // that one; the other kind waits for its answer.
    if (v.open_dialog != null) {
        if (kind == v.open_kind) v.open_wanted = null;
        return;
    }
    v.open_wanted = null;
    const folder = kind != .files;
    const id = (if (folder) f.chooseFile(.folder, .{ .title = if (kind == .folder_window) "Open Folder in New Window" else "Open Folder" }) else f.chooseFile(.open, .{ .title = "Open", .multiple = true })) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoPortal => {
            v.say(.warning, "{s}: this desktop has no file dialog" ++ portal_hint ++ ". Pass {s} to swala on its command line instead.", .{ nothing(folder), if (folder) "the folder" else "files" });
            return;
        },
        error.InvalidOptions => {
            log.err("the open dialog refused swala's options", .{});
            v.say(.warning, "{s}: the file dialog couldn't open.", .{nothing(folder)});
            return;
        },
    };
    v.open_dialog = id;
    v.open_kind = kind;
}

fn nothing(folder: bool) []const u8 {
    return if (folder) "No folder opened" else "Nothing opened";
}

pub fn buildPalette(v: *View, f: *zui.Ui.Frame) !bool {
    // Go to Line's peek (#347): set again below while it's typed.
    v.peek_line = null;
    if (!v.palette_open) {
        // Closed over a theme's preview some other way than Enter or
        // Escape (another bar opening): the theme before back.
        if (v.theme_pick.active) {
            v.theme_pick.active = false;
            v.theme_pick.event = .cancel;
            v.palette_mode = .commands;
        }
        // Built closed too: it gives the focus back when it closes.
        _ = try zui.widgets.palette(f, view_mod.palette_src, &v.palette_open, v.editor.gpa, &v.palette_query, &.{}, .{});
        // A `?` row chosen last frame: the box on its list.
        if (v.palette_reopen) |m| {
            v.palette_reopen = null;
            try v.openPalette(m);
        }
        return false;
    }
    if (prefix.isBox(v.palette_mode)) try boxFrame(v, f);
    if (v.palette_mode == .themes) {
        try @import("theme_pick.zig").buildThemePalette(v, f);
        return false;
    }
    if (v.theme_pick.active) {
        // Another list opened over it (fonts too): the theme before back.
        v.theme_pick.active = false;
        v.theme_pick.event = .cancel;
    }
    switch (v.palette_mode) {
        .themes => unreachable, // above
        .commands => {},
        .line => return @import("go_to_line.zig").build(v, f),
        .help => return @import("palette_prefix.zig").buildHelp(v, f),
        .pipe => return @import("piping.zig").build(v, f),
        .fonts => {
            try @import("font_pick.zig").build(v, f);
            return false;
        },
        .symbols, .workspace_symbols => return lsp_info.buildPalette(v, f),
        .worktrees => {
            try @import("worktrees.zig").buildPalette(v, f);
            return false;
        },
        .line_history => {
            try @import("line_history.zig").buildPalette(v, f);
            return false;
        },
        .file_history => {
            try @import("file_history.zig").buildPalette(v, f);
            return false;
        },
        .snippets => {
            try @import("snippeting.zig").buildPalette(v, f);
            return false;
        },
        .typescript => {
            try @import("ts_version.zig").buildPalette(v, f);
            return false;
        },
        .panel_position => {
            const Position = @import("../config.zig").PanelPosition;
            const names = [_][]const u8{ "Bottom", "Left", "Right" };
            var items: [names.len]zui.widgets.PaletteItem = undefined;
            const now = @backingInt(v.dock.position);
            for (names, &items, 0..) |n, *it, i| it.* = .{ .label = n, .detail = if (i == now) "Current" else "" };
            const chosen = try zui.widgets.palette(f, view_mod.palette_src, &v.palette_open, v.editor.gpa, &v.palette_query, &items, .{ .label = "Panel Position", .placeholder = "Select where the panel is", .return_focus = v.palette_return, .initial = now }) orelse return false;
            v.movePanel(@as(Position, @fromBackingInt(@intCast(chosen))));
            f.redrawIn(0); // this frame was laid out the old way
            return false;
        },
        .launch => {
            try @import("debugging.zig").buildPalette(v, f);
            return false;
        },
        .tasks => {
            try @import("tasks.zig").buildPalette(v, f);
            return false;
        },
        .move_view => {
            const places = @import("places.zig");
            var items: [places.order.len]zui.widgets.PaletteItem = undefined;
            var ids: [places.order.len]places.ViewId = undefined;
            var n: usize = 0;
            // The Composer only while one is on.
            for (places.order) |id| if (id != .composer or @import("composer.zig").available(v)) {
                ids[n] = id;
                items[n] = .{ .label = places.titleOf(id), .detail = places.placeTitle(places.placeOf(v, id)) };
                n += 1;
            };
            const chosen = try zui.widgets.palette(f, view_mod.palette_src, &v.palette_open, v.editor.gpa, &v.palette_query, items[0..n], .{ .label = "Move View", .placeholder = "Select a view to move", .return_focus = v.palette_return }) orelse return false;
            v.move_view_pick = ids[chosen];
            // The places next, in the palette opened again.
            v.palette_reopen = .move_view_place;
            f.redrawIn(0);
            return false;
        },
        .move_view_place => {
            const places = @import("places.zig");
            const id = v.move_view_pick orelse {
                v.palette_open = false;
                return false;
            };
            var to: [3]places.Place = undefined;
            var items: [3]zui.widgets.PaletteItem = undefined;
            var n: usize = 0;
            var now: usize = 0;
            for (std.enums.values(places.Place)) |p| if (places.allowed(id, p)) {
                if (p == places.placeOf(v, id)) now = n;
                to[n] = p;
                items[n] = .{ .label = places.placeTitle(p), .detail = if (p == places.placeOf(v, id)) "Current" else "" };
                n += 1;
            };
            const label = try std.fmt.allocPrint(f.arena, "Move {s} to", .{places.titleOf(id)});
            const chosen = try zui.widgets.palette(f, view_mod.palette_src, &v.palette_open, v.editor.gpa, &v.palette_query, items[0..n], .{ .label = label, .placeholder = "Select where it goes", .return_focus = v.palette_return, .initial = now }) orelse return false;
            v.move_view_pick = null;
            // Moved next frame (`places.sync`), as the Move to… menu's: this
            // frame built the view where it was already, and the side bars
            // are built after the palette.
            v.move_pending = .{ .view = id, .to = to[chosen] };
            f.redrawIn(0);
            return false;
        },
        .profiles => {
            const ps = v.terminals.profiles;
            const items = try f.arena.alloc(zui.widgets.PaletteItem, ps.len);
            for (ps, items) |p, *it| it.* = .{ .label = p.name, .detail = p.path };
            const chosen = try zui.widgets.palette(f, view_mod.palette_src, &v.palette_open, v.editor.gpa, &v.palette_query, items, .{ .label = "Terminal profile", .placeholder = "Select a profile for the new terminal", .return_focus = v.palette_return }) orelse return false;
            v.terminals.openProfile(chosen);
            return false;
        },
        .files => {
            var opts = prefix.options(v, .files);
            opts.placeholder = prefix.placeholder;
            if (!v.hasProject()) {
                const none = [_]zui.widgets.PaletteItem{.{ .label = "Open a folder to search its files", .detail = "Then type : to go to a line, > for commands" }};
                opts.match_from = v.palette_query.items.len; // shown whatever's typed
                if (try zui.widgets.palette(f, view_mod.palette_src, &v.palette_open, v.editor.gpa, &v.palette_query, &none, opts) != null) v.say(.info, "No folder is open: open one to search its files.", .{});
                return false;
            }
            const items = try f.arena.alloc(zui.widgets.PaletteItem, v.project_files.len);
            for (v.project_files, items) |p, *it| it.* = .{ .label = p };
            const chosen = try zui.widgets.palette(f, view_mod.palette_src, &v.palette_open, v.editor.gpa, &v.palette_query, items, opts) orelse return false;
            return try v.openProjectFile(f, v.project_files[chosen]);
        },
    }
    // The commands, then a "Show <Title>" per plugin panel (#235).
    // Those offered now (`Spec.shown`, #514).
    const panels = v.plugin_panels.list;
    const offered = try f.arena.alloc(usize, commands.palette.len);
    var n_offered: usize = 0;
    for (commands.palette, 0..) |c, k| if (c.shown == null or c.shown.?(v)) {
        offered[n_offered] = k;
        n_offered += 1;
    };
    const items = try f.arena.alloc(zui.widgets.PaletteItem, n_offered + panels.len);
    for (offered[0..n_offered], items[0..n_offered]) |k, *it| {
        const c = commands.palette[k];
        const buf = try f.arena.alloc(u8, 128);
        it.* = .{ .label = c.title, .detail = v.keymap.shortcut(buf, c.name) orelse "" };
    }
    for (panels, items[n_offered..]) |p, *it| it.* = .{ .label = try std.fmt.allocPrint(f.arena, "Show {s}", .{p.title}) };
    const chosen = try zui.widgets.palette(f, view_mod.palette_src, &v.palette_open, v.editor.gpa, &v.palette_query, items, prefix.options(v, .commands)) orelse return false;
    if (chosen >= n_offered) {
        v.plugin_panels.show(chosen - n_offered);
        return false;
    }
    const name = commands.palette[offered[chosen]].name;
    if (PromptKind.named(name)) |kind| {
        v.prompt.show(kind);
        v.prompt.focus_field = true;
        return false;
    }
    const said = commands.run(v, f.arena, Buffer.local, name, null) catch |e| {
        log.warn("command {s}: {t}", .{ name, e });
        return false;
    };
    // A refusal answered as `{"done":false,"why":…}`: said in the window.
    if (said) |json| if (std.mem.startsWith(u8, json, "{\"done\":false")) {
        const Refused = struct { why: []const u8 = "" };
        if (std.json.parseFromSliceLeaky(Refused, f.arena, json, .{ .ignore_unknown_fields = true })) |r| {
            if (r.why.len > 0) v.say(.info, "{s}", .{r.why});
        } else |_| {}
    };
    return true;
}

/// The box's frame (#347), before its list is built: opened anew when
/// a key asked for another of its lists, its list the query's prefix's
/// (switched as it's typed or deleted; the field's name, the list's, is
/// what a screen reader hears change).
fn boxFrame(v: *View, f: *zui.Ui.Frame) !void {
    if (v.palette_restart) {
        v.palette_restart = false;
        // Closed and opened in the frame: its query the prefix, the caret
        // at its end (the palette's opening does both).
        var shut = false;
        _ = try zui.widgets.palette(f, view_mod.palette_src, &shut, v.editor.gpa, &v.palette_query, &.{}, .{});
    }
    const now = prefix.modeOf(v.palette_query.items);
    if (now != v.palette_mode) {
        v.palette_mode = now;
        v.symbols_fresh = now == .symbols;
        if (now == .workspace_symbols) v.ws_query_hash = null;
        try walkOnce(v);
    }
}

/// The folder's files walked once while the box is open, when it first
/// lists them (each switch back to them would walk again on the frame).
fn walkOnce(v: *View) !void {
    if (v.palette_mode != .files or v.palette_walked or !v.hasProject()) return;
    v.palette_walked = true;
    try v.listProjectFiles();
}

/// The bars, panels, palette, prompt and dialogs around the text,
/// each running what was chosen in it; true when that changed the
/// text or its selections.
pub fn buildChrome(v: *View, f: *zui.Ui.Frame, menu_rect: zui.DrawList.Rect, area: zui.DrawList.Rect, notice_h: f32, click_id: zui.Id) !bool {
    var moved = false;
    // A find_next waiting on a search in the background selects its
    // match once it's in.
    const waiting = v.editor.find_pending != null;
    if (try v.editor.syncFind() and waiting and v.editor.find_pending == null) moved = true;

    // A menu item chosen last frame runs as its shortcut would, before
    // the bars and panels it may open are built. Not in the frame of
    // the click that chose it: a popup it opens (the palette) would take
    // that click for a press outside it, and close.
    if (v.menu_action) |a| {
        v.menu_action = null;
        if (try v.act(f, a, .{ .code = 0, .pressed = true }, f.events.len)) moved = true;
    }
    // Customize Layout's menu, over everything (#533).
    try @import("layout_menu.zig").build(v, f);
    // The shown file's server's: Go's language items follow it.
    const caps: @import("../lsp/Client.zig").Capabilities = if (v.servers) |sv| (if (v.document) |d| sv.capsOf(d) orelse .{} else .{}) else .{};
    if (try @import("title_row.zig").build(v, f, menu_rect, .{ .problems_open = v.problems.open and v.problems.tab == .problems, .output_shown = v.problems.open and v.problems.tab == .output, .console_shown = v.problems.open and v.problems.tab == .debug_console, .explorer_shown = v.explorer.shown, .terminal_shown = v.terminals.shown, .panel_shown = v.dock.open, .secondary_shown = v.secondary.shown, .can_open = canOpen(f), .can_windows = canStartWindows(v), .has_folder = v.project.root.len > 0, .text_keys = v.text_keys, .references = caps.references, .rename = caps.rename, .code_actions = caps.code_action, .symbols = caps.document_symbol, .workspace_symbols = caps.workspace_symbol, .formatting = caps.formatting or formatting.hasFormatter(v), .outline_shown = v.outline_shown, .debug = debugState(v), .debug_shown = v.debug_shown, .composer = @import("composer.zig").available(v), .composer_shown = v.composer_shown, .keys = !(v.recording_keys and v.settings_shown) })) |entry| switch (entry) {
        .action => |a| if (!v.text_keys and menu_bar.editOp(entry) != null) {
            // Edit's Cut, Paste… for the field with the keys.
            f.edit(menu_bar.editOp(entry).?);
        } else {
            v.menu_action = a;
            f.redrawIn(0);
        },
        .quit => if ((try v.changedDocs(f.arena)).len == 0 or try hot_exit.keep(v, f.arena)) v.close(f) else {
            v.callOff();
            v.close_dialog = true;
        },
    };
    // The tabs: one chosen is shown before the text is drawn.
    // Each editor group's strip over its column (#188); a choice in
    // another's makes it the active one.
    const tabs_top = menu_rect.y + menu_rect.h;
    // Rows in columns (#609): each group's strip over its text.
    v.strip_h = area.y - tabs_top;
    const cs = try groups.cells(v, f, area, v.strip_h);
    @memcpy(v.cells[0..cs.len], cs);
    v.cells_len = cs.len;
    for (cs, 0..) |cell, k| {
        const strip = cell.strip;
        const was = v.group;
        groups.activate(v, k);
        try f.pushId(groups.scopeOf(v, k));
        // The shown file's actions at the strip's end (#395).
        const acts_w = if (v.files != null) @min(strip.w / 2, @import("editor_actions.zig").width(v, strip.h)) else 0;
        var tabs_rect = strip;
        tabs_rect.w -= acts_w;
        const changed = try v.buildTabs(f, tabs_rect);
        if (acts_w > 0) if (try @import("editor_actions.zig").build(v, f, .{ .x = strip.x + strip.w - acts_w, .y = strip.y, .w = acts_w, .h = strip.h }, k)) |a| {
            // Run next frame as its keys would, in this group.
            v.menu_action = a;
            f.redrawIn(0);
        };
        f.popId();
        // A press on another group's strip (its tab already shown too).
        const pressed = for (f.events) |e| {
            if (e == .pointer_button and e.pointer_button.pressed and e.pointer_button.x >= strip.x and e.pointer_button.x < strip.x + strip.w and e.pointer_button.y >= strip.y and e.pointer_button.y < strip.y + strip.h) break true;
        } else false;
        if (changed or (pressed and k != was)) {
            // That group stays active (or its neighbour, the group closed).
            f.focus(groups.idOf(v, v.group));
            moved = true;
            break;
        }
        groups.activate(v, was);
    }
    // The find bar, before the text is measured: what it runs (replace
    // all) shows in this frame.
    // Built hidden too: it slides out and gives the focus back.
    // Over the active group's text (#609): its row, its column.
    const fb = if (v.group < v.cells_len) v.cells[v.group] else groups.Cell{ .strip = area, .body = area, .top = true, .last = true };
    const fb_n = if (fb.top) notice_h else 0;
    if (try v.find_bar.build(f, .{ .x = fb.body.x, .y = fb.body.y + fb_n, .w = fb.body.w, .h = @max(0, fb.body.h - fb_n) }, v, click_id)) moved = true;
    // A definition a language server answered opens.
    if (try v.takeFromServers(f, click_id)) {
        f.focus(click_id);
        moved = true;
    }
    // A plugin's panel (#235), above the problems.
    // The text and the panes below it, each resizable (#266).
    const top_h = notice_h + v.find_bar.shown;
    // References found (#261) open the problems panel on them: before
    // the panes are laid out, so it has its room in this frame.
    @import("lsp_actions.zig").takeReferences(v);
    // The panes in the panel's colors (#357), to the terminal's end.
    var panel_scope: @import("../region.zig").Scope = undefined;
    panel_scope.begin(f, v.regions.get(.panel));
    errdefer panel_scope.end(f);
    // One panel shows (#369): one that opened itself since last frame.
    const dock = @import("dock.zig");
    dock.noteHeld(v, f);
    dock.sync(v);
    try v.layoutBottom(f, .{ .x = area.x, .y = area.y + top_h, .w = area.w, .h = @max(0, area.h - top_h) }, area.h);
    const dr = v.dock.rect;
    // A theme's own background behind it: the panels draw none of theirs.
    if (dr.h > 0) if (v.regions.get(.panel).background) |bg| {
        try f.draw(.{ .rect = .{ .bounds = dr, .color = bg } });
    };
    // The terminal's output read whether it shows or not.
    v.terminals.pump(f);
    if (dr.h > 0) {
        const rows = try problems_panel.collect(f.arena, try problems_panel.docsOf(f.arena, v.files, v.document));
        try f.draw(.{ .rect = .{ .bounds = dr, .color = f.theme.colors.surface } });
        try f.beginNode(.{ .role = .region, .label = "Panel", .bounds = dr });
        defer f.endNode();
        const strip = try dock.build(v, f, dr, rows.len);
        const body = strip.body;
        var label_buf: [80]u8 = undefined;
        try f.beginNode(.{ .id = strip.panel, .role = .tab_panel, .label = panelLabel(v, &label_buf), .bounds = body });
        defer f.endNode();
        const refs = if (v.servers) |sv| sv.refs.places else &.{};
        v.problems.has_console = if (v.debugging) |d| d.console_listed else false;
        switch (v.dock.tab) {
            .plugin => try v.plugin_panels.build(f, body, v.faces, v.textSize() * f.scale),
            .debug_console => if (v.problems.has_console) try @import("debug_console.zig").build(v, f, body),
            .problems, .references, .output => if (try v.problems.build(f, v.editor.gpa, body, rows, refs, v.project_root orelse "", v.output)) |c| {
                const opened = if (c.ref) |k| try @import("lsp_actions.zig").openReference(v, k) else try v.openAt(c.path, if (v.document) |d| std.mem.eql(u8, d.path, c.path) else false, c.start, c.end);
                if (opened) {
                    f.focus(click_id);
                    moved = true;
                }
            },
            .terminal => {},
            .composer => try @import("composer.zig").build(v, f, body),
        }
        if (v.dock.tab != .plugin) v.plugin_panels.grid_id = .none;
        if (termHere(v)) try buildTerminal(v, f, if (v.dock.tab == .terminal) body else .{ .x = 0, .y = 0, .w = 0, .h = 0 });
    } else {
        v.plugin_panels.grid_id = .none;
        if (termHere(v)) try buildTerminal(v, f, .{ .x = 0, .y = 0, .w = 0, .h = 0 });
    }
    // A panel hidden (its own close, Escape, the strip's Hide): the keys
    // back to the text.
    inline for (.{ &v.dock.give_back, &v.problems.give_back, &v.terminals.give_back, &v.plugin_panels.give_back }) |g| if (g.*) {
        g.* = false;
        f.focus(click_id);
    };
    panel_scope.end(f);
    if (v.terminals.failed) |why| {
        v.terminals.failed = null;
        v.say(.warning, "{s}", .{why});
    }
    // A file link opens here as a tab, as quick open's do.
    if (v.terminals.open_file) |path| {
        v.terminals.open_file = null;
        defer v.terminals.gpa.?.free(path);
        if (!(v.openFile(path) catch false)) v.say(.warning, "Couldn't open {s}", .{path});
    }
    if (v.terminals.link_failed) |err| {
        v.terminals.link_failed = null;
        switch (err) {
            error.NoPortal => v.say(.warning, "Links can't be opened here: there's no desktop portal to open them with", .{}),
            error.UnsafeUri => v.say(.warning, "Only http, https, mailto and file links open", .{}),
            error.NotLocalFile => v.say(.warning, "The link is to a file on another machine; not opened", .{}),
            else => v.say(.warning, "The link didn't open: {t}", .{err}),
        }
    }
    // The command palette, over everything (a popup layer); what it
    // runs shows in this frame.
    if (try v.buildPalette(f)) moved = true;
    // Over the text, below the bars above it (the find bar's field
    // stays reachable).
    const bars_h = notice_h + v.find_bar.shown;
    const below_bars: zui.DrawList.Rect = .{ .x = area.x, .y = area.y + bars_h, .w = area.w, .h = @max(0, area.h - bars_h) };
    // A selection command's pattern, asked for over the text; what it
    // runs shows in this frame.
    if (try v.prompt.build(f, below_bars, v.editor, click_id)) |cmd| {
        _ = v.runLocalSummary(f.arena, cmd) catch |e| if (Editor.refusal(e) == null) return e;
        moved = true;
    }
    // A close asked for (the window's close button, Alt+F4): at
    // once with nothing unsaved or unsaved work kept (hot exit, #141),
    // else after the "Save Changes?" dialog (main sets
    // `Ui.confirm_close`).
    if (f.close_requested) {
        if ((try v.changedDocs(f.arena)).len == 0 or try hot_exit.keep(v, f.arena)) v.close(f) else v.close_dialog = true;
    }
    // Close Folder (#636): through Save Changes? when needed.
    if (v.close_folder_wanted) {
        v.close_folder_wanted = false;
        if (v.project.root.len == 0) v.say(.info, "No folder is open.", .{}) else try v.switchFolder(f, "");
    }
    try v.saveChangesDialog(f);
    try @import("scm_actions.zig").dialog(v, f);
    try @import("file_menu.zig").frame(v, f);
    try @import("stashes.zig").dialogs(v, f);
    try @import("edit_breakpoint.zig").dialog(v, f);
    try @import("runnables.zig").dialog(v, f);
    try @import("worktrees.zig").frame(v, f);
    try @import("file_history.zig").frame(v, f);
    try @import("snippeting.zig").frame(v, f);
    try @import("branches.zig").build(v, f);
    try @import("remotes.zig").build(v, f);
    // Where to save an untitled document: asked, then answered.
    try v.saveAs(f);
    // What to open (File › Open…): asked, then answered.
    try v.openChosen(f);
    // Decorations through this frame's edits (the bar's, the
    // palette's too), before they're drawn.
    _ = v.editor.decorations.sync(&v.editor.buffer);

    f.title = try @import("title_row.zig").title(v, f.arena);

    return moved;
}

/// Whether the dock builds the terminal this frame: it lives in the
/// panel, or it shows nowhere (built in no room, its state kept). A
/// side bar showing it builds it there (#497).
fn termHere(v: *const View) bool {
    return v.places.get(.terminal) == .panel or !v.terminals.shown;
}

/// The terminals in `rect` (none: hidden), once a frame, wherever the
/// terminal lives; what its menu asked for done.
pub fn buildTerminal(v: *View, f: *zui.Ui.Frame, rect: zui.DrawList.Rect) !void {
    // The menu's Split Terminal shows its bound keys.
    var sb: [64]u8 = undefined;
    v.terminals.split_keys = try f.arena.dupe(u8, v.keymap.shortcut(&sb, "split_terminal") orelse "");
    try v.terminals.build(f, rect, v.terminalFaces(), v.terminalSize() * f.scale);
    if (v.terminals.menu_said) |said| {
        v.terminals.menu_said = null;
        _ = v.toasts.show(said, .{});
    }
    if (v.terminals.menu_paste) {
        v.terminals.menu_paste = false;
        if (try f.paste()) |text| v.terminals.paste(text) else v.terminal_paste = if (v.terminals.current()) |t| t.number else null;
    }
}

/// The shown panel's name for its `tab_panel` node: "Terminal 1: zsh"
/// for the terminal.
fn panelLabel(v: *View, buf: *[80]u8) []const u8 {
    return switch (v.dock.tab) {
        .problems => "Problems",
        .references => "References",
        .output => "Output",
        .debug_console => "Debug Console",
        .plugin => if (@import("dock.zig").pluginPos(v)) |i| v.plugin_panels.list[i].title else "Panel",
        .composer => "Composer",
        .terminal => if (v.terminals.current()) |t| t: {
            var nb: [64]u8 = undefined;
            break :t std.fmt.bufPrint(buf, "Terminal {s}", .{t.label(&nb)}) catch "Terminal";
        } else "Terminal",
    };
}

/// The region after (or before) the one holding `at`, in VS Code's
/// order: side bar, editor, panel, status bar; null with only one.
// ponytail: a region gets its main control, not the one focused last in it.
pub fn nextRegion(v: *View, f: *const zui.Ui.Frame, text_id: zui.Id, at: zui.Id, back: bool) ?zui.Id {
    var ids: [32]zui.Id = undefined;
    var n: usize = 0;
    // The panel on the left (#495) comes before the editor, as drawn.
    const dock_first = v.dock.position == .left;
    const places = @import("places.zig");
    // The primary side bar's view, then (after the editor and panel)
    // the secondary one's (#497).
    if (places.inPlace(v, .primary)) |id| n = viewStops(v, f, id, &ids, n);
    if (dock_first) n = dockIds(v, &ids, n);
    // The editor: the diff's rows while it's in the text's place (#489).
    ids[n] = if (v.diff_view.shown and v.diff_view.listed) v.diff_view.list_id else text_id;
    n += 1;
    if (!dock_first) n = dockIds(v, &ids, n);
    // The secondary side bar (#496): its view, then its Close button.
    if (v.secondary.shown) if (places.inPlace(v, .secondary)) |id| {
        n = viewStops(v, f, id, &ids, n);
    };
    if (v.secondary.shown and v.secondary.close_id != .none) {
        ids[n] = v.secondary.close_id;
        n += 1;
    }
    if (v.status_bar_shown and v.options.chrome.status_bar and v.status_id != .none) {
        ids[n] = v.status_id;
        n += 1;
    }
    if (n == 1) return null;
    const editor = if (v.diff_view.shown and v.diff_view.listed) v.diff_view.list_id else text_id;
    // Any of Search's controls is its region (#488 review).
    const from = if (v.project.open and v.project.holds(at)) @import("../project_panel.zig").ProjectPanel.queryId(f) else at;
    const here = std.mem.indexOfScalar(zui.Id, ids[0..n], from) orelse std.mem.indexOfScalar(zui.Id, ids[0..n], editor).?; // elsewhere: as from the editor
    return ids[if (back) (here + n - 1) % n else (here + 1) % n];
}

/// Side view `id`'s stop: its main control (the terminal: each split).
fn viewStops(v: *View, f: *const zui.Ui.Frame, id: @import("places.zig").ViewId, ids: []zui.Id, start: usize) usize {
    var n = start;
    const one: zui.Id = switch (id) {
        .explorer => v.explorer.list_id,
        .search => @import("../project_panel.zig").ProjectPanel.queryId(f),
        .source_control => v.scm.list_id,
        .run_and_debug => if (v.debugging) |d| d.view.list_id else .none,
        .composer => if (v.composer) |c| c.input_id else .none,
        .plugins => v.plugins_state.list_id,
        .outline => .none,
        .terminal => {
            if (v.terminals.grid_id != .none) for (v.terminals.list.items) |t| if (t.id != .none and n < ids.len) {
                ids[n] = t.id;
                n += 1;
            };
            return n;
        },
    };
    if (one != .none and n < ids.len) {
        ids[n] = one;
        n += 1;
    }
    return n;
}

/// The panel's stops (#369): its tabs, then the panel shown.
fn dockIds(v: *View, ids: []zui.Id, start: usize) usize {
    var n = start;
    if (v.dock.open and v.dock.strip_id != .none) {
        ids[n] = v.dock.strip_id;
        n += 1;
    }
    if (v.plugin_panels.grid_id != .none) {
        ids[n] = v.plugin_panels.grid_id;
        n += 1;
    }
    if (v.problems.open and v.problems.list_id != .none) {
        ids[n] = v.problems.list_id;
        n += 1;
    }
    // Each split of the shown tab (#585), left to right; the terminal
    // in a side bar is that bar's (#497).
    if (v.places.get(.terminal) == .panel and v.terminals.grid_id != .none) for (v.terminals.list.items) |t| if (t.id != .none and n < ids.len) {
        ids[n] = t.id;
        n += 1;
    };
    // The composer's box while its tab shows (#497 review).
    if (v.dock.open and v.dock.tab == .composer) if (v.composer) |c| if (c.input_id != .none and n < ids.len) {
        ids[n] = c.input_id;
        n += 1;
    };
    return n;
}

/// The keymap's actions that work over the terminal (#93), as VS Code's
/// `terminal.integrated.commandsToSkipShell`: the window's own, not
/// editing (Ctrl+C, Ctrl+W, Ctrl+K are the shell's).
pub fn terminalPasses(a: @import("../keymap.zig").Action) bool {
    return switch (a) {
        .open_palette, .open_project_search => true,
        .command, .cut, .copy, .paste, .option, .open_find, .open_replace => false,
        else => commands.find(@tagName(a)).?.over_terminal,
    };
}

fn termButton(b: zui.Event.MouseButton) ?@import("../terminal/vt.zig").Screen.MouseButton {
    return switch (b) {
        .left => .left,
        .middle => .middle,
        .right => .right,
        else => null,
    };
}

fn debugState(v: *const View) @FieldType(@import("../menu_bar.zig").State, "debug") {
    const d = v.debugging orelse return .idle;
    return switch (d.session.state) {
        .idle => .idle,
        .stopped => .stopped,
        else => .running,
    };
}

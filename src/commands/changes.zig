// SPDX-License-Identifier: MIT
//! Changes against git (#482's area): the gutter's changes, diffs, rolling back, staging.

const std = @import("std");
const spec = @import("spec.zig");
const Spec = spec.Spec;
const Call = spec.Call;
const Error = spec.Error;
const simple = spec.simple;
const asAuthor = spec.asAuthor;
const View = @import("../view.zig").View;
const Buffer = @import("../Buffer.zig");
const stage = @import("../view/stage.zig");
const input = @import("../view/input.zig");

pub const commands = [_]Spec{
    .{
        .name = "open_diff",
        .title = "Open Changes",
        .description = "Show the file's changes since HEAD in the text's place, inline or side by side; Escape closes them.",
        .run = simple(openDiff),
        .in_fields = true,
    },
    .{
        .name = "open_file_from_diff",
        .title = "Open File from Changes",
        .description = "From the diff view, show the file's text at the selected row's line, the keys there; open_diff goes back.",
        .run = simple(openFileFromDiff),
        .keys = &.{"ctrl+k o"},
        .in_fields = true,
        .moves = true,
    },
    .{
        .name = "review_changes",
        .title = "Review Changes",
        .description = "Every changed file's changes since HEAD in one list in the text's place: Enter on a line opens its file there, revert_change reverts a change; Escape closes it.",
        .run = simple(reviewChanges),
        .in_fields = true,
    },
    .{
        .name = "show_change",
        .title = "Show Change Against HEAD",
        .description = "Show HEAD's lines of the change at the caret in place, under its first line, with Roll back, Stage and Open diff; Escape closes them.",
        .run = simple(showChange),
        .in_fields = true,
    },
    .{
        .name = "next_change",
        .title = "Go to Next Change",
        .description = "Go to the next change against HEAD (the gutter's bars), wrapping round.",
        .run = simple(nextChange),
        .in_fields = true,
        .repeats = true,
        .keys = &.{"alt+f5"},
    },
    .{
        .name = "previous_change",
        .title = "Go to Previous Change",
        .description = "Go to the change against HEAD before the caret, wrapping round.",
        .run = simple(previousChange),
        .in_fields = true,
        .repeats = true,
        .keys = &.{"shift+alt+f5"},
    },
    .{
        .name = "revert_change",
        .title = "Revert Change",
        .description = "Put the change at the caret (in the diff view or Review Changes, the selected row's) back to HEAD's lines, unsaved; undo brings it back.",
        .run = simple(revertChange),
        .in_fields = true,
        .moves = true,
        .keys = &.{"ctrl+alt+z"},
    },
    .{
        .name = "revert_file",
        .title = "Roll Back File",
        .description = "Put the whole file shown back to HEAD's text, unsaved; undo brings it back.",
        .run = asAuthor(@import("../view/input.zig").revertFileAs),
        .in_fields = true,
        .moves = true,
    },
    .{
        .name = "stage_change",
        .title = "Stage Change",
        .description = "Stage the change at the caret (in Review Changes, the selected row's): the saved file's lines put in git's index.",
        .run = simple(stage.stageChange),
        .in_fields = true,
        .moves = true,
        .keys = &.{"ctrl+alt+a"},
    },
    .{
        .name = "unstage_change",
        .title = "Unstage Change",
        .description = "Unstage the change at the caret (in Review Changes, the selected row's): the index's lines put back to HEAD's.",
        .run = simple(stage.unstageChange),
        .in_fields = true,
        .moves = true,
        .keys = &.{"ctrl+alt+shift+a"},
    },
    .{
        .name = "stage_file",
        .title = "Stage File",
        .description = "Stage the whole file (in Review Changes, the selected row's) as it is saved.",
        .run = simple(stage.stageFile),
        .in_fields = true,
        .moves = true,
        .keys = &.{"ctrl+k alt+a"},
    },
    .{
        .name = "unstage_file",
        .title = "Unstage File",
        .description = "Unstage the whole file (in Review Changes, the selected row's): the index's entry back to HEAD's.",
        .run = simple(stage.unstageFile),
        .in_fields = true,
        .moves = true,
        .keys = &.{"ctrl+k alt+shift+a"},
    },
};

fn nextChange(v: *View) !void {
    try input.goToChange(v, false);
}

fn previousChange(v: *View) !void {
    try input.goToChange(v, true);
}

fn showChange(v: *View) error{}!void {
    input.showChange(v);
}

fn openDiff(v: *View) error{}!void {
    input.openDiff(v);
}

fn openFileFromDiff(v: *View) error{}!void {
    if (v.diff_view.shown and !v.diff_view.comparing) v.diff_view.open_file = true else v.say(.info, "No changes shown: open_diff shows them.", .{});
}

fn revertChange(v: *View) !void {
    try input.revertChange(v);
}

fn reviewChanges(v: *View) error{}!void {
    input.reviewChanges(v);
}

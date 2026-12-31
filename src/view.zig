// SPDX-License-Identifier: MIT

//! swala's view of a file: the text with line numbers, scrolled both ways,
//! drawing only the visible lines and columns (`lines.zig`). It draws an
//! `Editor` and edits through it: keys and typed text become commands,
//! clicks place carets and drags select.
//!
//! `View` holds what the parts share; `build` runs them in order (#124):
//! the frame's input and what runs from it (`view/input.zig`), the bars,
//! panels and dialogs around the text (`view/input.zig`'s `buildChrome`),
//! then the text itself (`view/text_pane.zig`, drawing from
//! `view/draw.zig`). Saving and closing are `view/save.zig`, a language
//! server's hover and definitions `view/hover.zig`. Each part's methods
//! are `View`'s too (`pub const save = saving.save`), so callers write
//! `v.save()`. The tests are in `view/tests/`, sharing
//! `view/test_harness.zig`.

const std = @import("std");
const places = @import("view/places.zig");
const zui = @import("zui");
const Background = @import("syntax/Background.zig");
const dock = @import("view/dock.zig");
const Document = @import("Document.zig");
const Editor = @import("Editor.zig");
const Explorer = @import("explorer.zig").Explorer;
const FindBar = @import("find_bar.zig").FindBar;
const ProjectPanel = @import("project_panel.zig").ProjectPanel;
const Prompt = @import("prompt.zig").Prompt;
const Servers = @import("lsp/Servers.zig");
const commands = @import("commands.zig");
const config = @import("config.zig");
pub const find = @import("find.zig");
const highlight = @import("syntax/highlight.zig");
const keymap = @import("keymap.zig");
const lines = @import("lines.zig");
const menu_bar = @import("menu_bar.zig");
const problems_panel = @import("problems_panel.zig");
const lsp_actions = @import("view/lsp_actions.zig");
const syntax = @import("syntax/tree_sitter.zig");
const draw = @import("view/draw.zig");
const hover = @import("view/hover.zig");
const input = @import("view/input.zig");
const theme_pick = @import("view/theme_pick.zig");
const saving = @import("view/save.zig");
const tabs = @import("view/tabs.zig");
const groups = @import("view/groups.zig");
const welcome = @import("view/welcome.zig");
const trust_bar = @import("view/trust_bar.zig");
const Recent = @import("recent.zig").Recent;
const text_pane = @import("view/text_pane.zig");
const Buffer = Editor.Buffer;
const Keymap = keymap.Keymap;
const Laid = draw.Laid;
const Harness = @import("view/test_harness.zig").Harness;
const log = std.log.scoped(.swala);

/// The palette's place in the source, for its ID.
pub const palette_src = paletteSrc();

/// The text's click region's place in the source, for its ID (in each
/// editor group's scope, #188).
pub const click_src = clickSrc();

fn clickSrc() std.builtin.SourceLocation {
    return @src();
}

fn paletteSrc() std.builtin.SourceLocation {
    return @src();
}

/// Text size in logical pixels.
/// How long the carets blink after the last input before they hold
/// still (ms), as GTK's `gtk-cursor-blink-timeout`.
pub const blink_timeout_ms = 10_000;

/// A frame's text measures, from the primary font at the window's scale.
/// `lead`: the room `line_height` adds above a line's text (#502), half
/// of what it adds; the text's baseline is `lead + m.ascent` below its
/// line's top.
pub const Metrics = struct { s: f32, size: f32, m: zui.text.LineMetrics, line_h: f32, digit: f32, pad: f32, lead: f32 = 0 };

/// What the palette lists (#482: one switch in `input.buildPalette`).
pub const PaletteMode = enum { commands, files, themes, fonts, symbols, workspace_symbols, profiles, worktrees, typescript, line, pipe, launch, help, panel_position, snippets, move_view, move_view_place, tasks, line_history, file_history };

pub const View = struct {
    /// Fallback chain, primary first; line metrics come from the primary.
    faces: []const zui.text.Face,
    editor: *Editor,
    /// The file `editor` edits, if any: Ctrl+S saves it, and the window
    /// title names it (with `●` when modified).
    document: ?*Document = null,
    lines: lines.Lines,
    /// What keys do: `Keymap.default` to start with.
    keymap: Keymap,
    /// Settings that change while swala runs (`set_option`, config.json).
    options: config.Options = .{},
    /// Find and replace, above the text (Ctrl+F, Ctrl+H).
    find_bar: FindBar = .{},
    /// The command palette (Ctrl+Shift+P): shown, and what's typed in it.
    palette_open: bool = false,
    /// `open_settings` ran: the app lists the themes anew and, when the
    /// settings live in their window, opens it (main.zig).
    settings_asked: bool = false,
    /// `open_keyboard_shortcuts` ran (#583): the app shows that page.
    shortcuts_wanted: bool = false,
    /// The Keyboard Shortcuts page records keys in the Settings tab
    /// (#583, set by the app each frame): the keymap gives them up.
    recording_keys: bool = false,
    /// The Settings tab is open (#123): after Welcome in the strip.
    settings_tab: bool = false,
    /// It's the tab shown: the app draws its rows in `settings_area`.
    settings_shown: bool = false,
    settings_area: ?zui.DrawList.Rect = null,
    /// The settings were moved into their own window (the app keeps it).
    settings_window: bool = false,
    palette_query: std.ArrayList(u8) = .empty,
    /// What had the focus when the palette opened.
    palette_return: zui.Id = .none,
    /// What the palette lists: commands (Ctrl+Shift+P), or the project's
    /// files to open (Ctrl+P, quick open, #118).
    /// A language server's download offered (#99).
    server_download: @import("view/download_bar.zig").State = .{},
    /// A formatter running, or the server asked to format (#101).
    formatting: ?@import("view/formatting.zig").Running = null,
    /// `pipe_selections` (#53): the run under way, or the last one's
    /// result.
    piping: ?*@import("view/piping.zig").Run = null,
    /// Linters running (#102).
    linting: @import("view/linting.zig").State = .{},
    palette_mode: PaletteMode = .commands,
    /// The box (#347) to open again next frame with this list's prefix
    /// (a `?` row chosen; the palette closes on a choice).
    palette_reopen: ?PaletteMode = null,
    /// The box opened anew this frame (its query becomes the prefix):
    /// a key for another of its lists while it's open.
    palette_restart: bool = false,
    /// Go to Line's line shown while typing (#347), from 0; set each
    /// frame the box is on `:` with a line typed.
    peek_line: ?usize = null,
    /// The text's scroll before the peek: back to it unless the line
    /// was gone to.
    peek_from: ?f64 = null,
    /// The document `peek_line` is in (the text shown when it was set).
    peek_doc: ?*Document = null,
    /// The editor group's key it was typed in (#556 review): another
    /// group showing the same file isn't scrolled by it.
    peek_group: u32 = 0,
    /// The folder's files walked since the box opened (#347).
    palette_walked: bool = false,
    /// The palette just came to the file's symbols (#556 review): one
    /// that failed is asked again.
    symbols_fresh: bool = false,
    /// Signature help (#262): the text and caret when last asked, so a
    /// change asks again.
    sig_asked_ops: usize = 0,
    sig_asked_caret: usize = 0,
    /// The workspace symbols' query last asked for.
    ws_query_hash: ?u64 = null,
    /// The Outline in the side bar (#262), in the explorer's place; the
    /// file and text its symbols were asked for.
    outline_shown: bool = false,
    outline_for: ?struct { *Document, usize } = null,
    outline_selected: usize = 0,
    /// The color theme picker (#264): its themes and what happened.
    theme_pick: theme_pick.ThemePick = .{},
    /// The font pickers (#399).
    font_pick: @import("view/font_pick.zig").FontPick = .{},
    /// The project's folders and files, a side bar (#120).
    explorer: Explorer = .{},
    /// The Source Control view (#168), in the explorer's place.
    scm: @import("scm_panel.zig").SourceControl = .{},
    /// The repository's status read as soon as a folder opens (#504),
    /// Source Control shown or not. The test harness turns it off: its
    /// fixtures sit inside swala's own checkout, whose status would come
    /// in at any frame; tests of Source Control turn it back on.
    scm_on_open: bool = true,
    /// Source Control's Roll back, asked (#420).
    scm_ask: ?@import("view/scm_actions.zig").Ask = null,
    /// The branch picker (#421).
    branches: @import("view/branches.zig").Picker = .{},
    /// The Remotes popup (#454).
    remotes: @import("view/remotes.zig").Picker = .{},
    /// The fetch under way and `git.autofetch`'s timer (#451).
    fetcher: @import("view/fetching.zig").Fetcher = .{},
    /// Stashes' dialogs and the git command running (#431).
    stashes: @import("view/stashes.zig").State = .{},
    /// Committing (#328): its hooks while they run.
    committing: @import("view/committing.zig").State = .{},
    /// git continuing, skipping or aborting an operation (#428).
    sequencing: @import("view/sequencing.zig").State = .{},
    /// The worktrees' palette, one chosen, the status bar's (#444).
    worktrees: @import("view/worktrees.zig").State = .{},
    /// The TypeScript versions' palette (#537).
    ts_version: @import("view/ts_version.zig").State = .{},
    /// A setting written from the view (#537): the app reads the
    /// settings again after the frame, as the settings window's writes.
    settings_wrote: bool = false,
    scm_ask_open: bool = false,
    /// The window had the focus last frame: getting it back reads the
    /// repository's status again.
    was_focused: bool = true,
    /// When the open files' stamps were last looked at (#567).
    disk_checked_ms: i64 = 0,
    /// The activity bar (#164) and the status bar (#139) are shown.
    // ponytail: no setting or menu item hides them yet (#149).
    activity_bar_shown: bool = true,
    /// The title row (menu bar) is shown; off in tests of the text alone.
    title_row_shown: bool = true,
    /// The status bar's first control, for F6 (#140).
    status_id: zui.Id = .none,
    status_bar_shown: bool = true,
    /// The Welcome tab is open (#122): first in the strip.
    welcome: bool = false,
    /// It's the tab shown: its page in place of the text.
    welcome_shown: bool = false,
    /// The folders and files opened lately, for the Welcome tab.
    recent: Recent = .{},
    /// The About swala tab is open (#317): after Welcome in the strip.
    about: bool = false,
    /// It's the tab shown.
    about_shown: bool = false,
    /// Its rows, the app's (`about_arena` holds them), made again when
    /// `about_stale` or a second after `about_at`.
    about_rows: []const @import("info.zig").Row = &.{},
    about_arena: ?std.heap.ArenaAllocator = null,
    about_at: i64 = 0,
    about_stale: bool = true,
    /// Its title: "swala" and the version.
    about_title: []const u8 = "swala " ++ @import("build_options").version,
    /// What the About tab shows (#586): swala's info, or What's New
    /// (`notes`).
    about_page: enum { info, notes } = .info,
    notes: ?@import("view/release_notes_page.zig").Notes = null,
    /// What's New's page given the keys when next drawn (#586 review).
    notes_focus: bool = false,
    /// A video's player asked for fullscreen (#655 review): left when
    /// Escape reaches the player or no video page is built in a frame.
    video_fullscreen: bool = false,
    /// A video page built this frame, while fullscreen.
    video_built: bool = false,
    /// How an audio page reaches the sound server (#659): set by main
    /// from the environment; the test harness's zui's manual backend.
    audio_options: zui.audio.Audio.Options = .{ .name = "swala", .app_id = "io.github.forinda.swala" },
    /// The Plugins view shows in the side bar (#348), in the explorer's
    /// place; the app draws it in `plugins_area` after the view.
    plugins_shown: bool = false,
    plugins_area: ?zui.DrawList.Rect = null,
    /// Plugins with an update offered: the activity bar's badge.
    plugin_updates: usize = 0,
    /// A plugin's details tab (#348): open, shown, its plugin by id and
    /// name, kept (else a preview the next replaces); the app draws it
    /// in `plugin_tab_area`.
    plugin_tab: bool = false,
    plugin_tab_shown: bool = false,
    plugin_tab_pinned: bool = false,
    plugin_tab_id_buf: [64]u8 = undefined,
    plugin_tab_id_len: usize = 0,
    plugin_tab_name_buf: [128]u8 = undefined,
    plugin_tab_name_len: usize = 0,
    /// The plugin tab's icon (#360), set by the app each frame.
    plugin_tab_icon: ?zui.icons.Icon = null,
    /// The theme's colors per region (#357), set by the app each frame.
    regions: @import("region.zig").Regions = .initFill(.{}),
    /// Changes' colors from the theme (#414), set by the app each frame.
    diff_colors: @import("diff_colors.zig").Own = .{},
    plugin_tab_area: ?zui.DrawList.Rect = null,
    /// The Plugins view's own state: its search, sections, a confirm.
    plugins_state: @import("plugins_view.zig").State = .{},
    /// The bottom dock (#369): which panel shows, its height.
    dock: @import("view/dock.zig").Dock = .{},
    /// `reload_plugins` asked for; the app takes it.
    plugins_reload: bool = false,
    /// A divider's thickness this frame.
    bottom_line: f32 = 1,
    /// The secondary side bar (#496), right of the editor.
    secondary: struct {
        shown: bool = false,
        /// Its width, a fraction of the room beside the side bar; NaN
        /// until resized.
        width: f32 = std.math.nan(f32),
        /// Its Close button (its F6 stop), `.none` hidden.
        close_id: zui.Id = .none,
        /// The keys were on its Close last frame.
        held: bool = false,
    } = .{},
    /// `move_panel` moved it (#495): the app writes `panel.position`.
    panel_moved: bool = false,
    /// The window's pieces toggled since the app last wrote them (#533):
    /// a bit per `config.Options.chrome_keys` index.
    chrome_toggled: u32 = 0,
    /// Each toggled piece's value asked for, by the same bit.
    chrome_wanted: u32 = 0,
    /// Customize Layout's menu (#533).
    layout_menu: @import("view/layout_menu.zig").State = .{},
    /// Where `recent` is kept (swala's state folder); none in tests
    /// that don't say.
    recent_store: ?struct { io: std.Io, dir: std.Io.Dir } = null,
    /// The folders trusted (#152): their own settings that run programs
    /// apply.
    trust: @import("trust.zig").Trust = .{},
    /// Where `trust` is kept (swala's state folder); none in tests.
    trust_store: ?struct { io: std.Io, dir: std.Io.Dir } = null,
    /// Trust changed since the app last read the folder's settings.
    trust_changed: bool = false,
    /// The trust question, while asked.
    trust_ask: trust_bar.Ask = .{},
    /// The open files shown, the latest first (#142).
    mru: std.ArrayList(*@import("files.zig").Files.Open) = .empty,
    /// While Ctrl+Tab is held: how far back in `mru` the file shown is.
    mru_walk: ?usize = null,
    /// The paths of files closed, the last at the end (Ctrl+Shift+T).
    closed: std.ArrayList([]u8) = .empty,
    /// The preview tab (#142): a file the explorer opened, its tab
    /// taken by the next it opens until it's edited or opened for good.
    preview: ?*@import("files.zig").Files.Open = null,
    /// The project's session as last written (session.zig): written
    /// again only when it changes.
    session_hash: ?u64 = null,
    /// The project's session is there but couldn't be read: not
    /// replaced (`session.sync`) while the project is open (#182).
    session_held: bool = false,
    /// The terminal's own fonts (`terminal.font`, #310); empty: the text's.
    terminal_faces: []const zui.text.Face = &.{},
    /// Unsaved text backed up as it changes (#330).
    backups: @import("hot_exit.zig").Backups = .{},
    /// A menu bar item chosen, run in the next frame (`buildChrome`).
    menu_action: ?keymap.Action = null,
    /// Where each view lives (#497): `layout.views` as the app last
    /// copied it, or as `move_view` moved it since.
    places: @import("config.zig").ViewPlaces = @import("config.zig").view_places_default,
    /// The view each side bar's toggle hid last, shown again by it (as
    /// VS Code's side bar toggle).
    place_last: std.EnumArray(@import("config.zig").ViewPlace, ?@import("config.zig").ViewId) = .initFill(null),
    /// The side views shown at the last `places.sync`.
    places_seen: std.EnumSet(@import("config.zig").ViewId) = .empty,
    /// `move_view` moved one: the app writes `layout.views`.
    views_moved: bool = false,
    /// Move View…'s view, chosen in the palette's first step.
    move_view_pick: ?@import("config.zig").ViewId = null,
    /// A view's Move to… menu, while open.
    /// Which side bar held the keys last frame (#497 review): hiding its
    /// view gives them back to the text, else they stay where they are.
    bar_keys: std.EnumArray(@import("config.zig").ViewPlace, bool) = .initFill(false),
    /// The Move to… menu's choice, applied by `places.sync` next frame.
    move_pending: ?struct { view: @import("config.zig").ViewId, to: @import("config.zig").ViewPlace } = null,
    move_menu: ?struct { view: @import("config.zig").ViewId, owner: zui.Id, anchor: zui.DrawList.Rect } = null,
    /// A menu showed in the last frame (the menu bar's, a context
    /// menu): Escape is its, not the bars' and panels' behind it.
    menu_up: bool = false,
    /// The text had the keys when no menu showed: Edit's Cut, Copy,
    /// Paste, Select All, Undo and Redo act on it; else (the find field
    /// has them) they're disabled, the field's own keys doing them.
    text_keys: bool = true,
    /// The open dialog asked for (File › Open…), until it answers.
    open_dialog: ?u32 = null,
    /// File › Open… chosen: the dialog asked for in the frame.
    open_wanted: ?OpenKind = null,
    /// How a new window is started (#552), set by main; none: refused.
    window_launcher: ?@import("new_window.zig").Launcher = null,
    /// Windows waiting for their launch token (`input.pumpWindows`).
    window_waits: std.ArrayList(*@import("new_window.zig").Waiting) = .empty,
    /// What the open dialog up is for.
    open_kind: OpenKind = .files,
    /// The project's folder when Open Folder chose it (owned;
    /// `project.root` points at it).
    project_root: ?[]u8 = null,
    /// Quick open's list: the project's files when it last opened,
    /// relative to `project.root` (in `files_arena`).
    project_files: []const []const u8 = &.{},
    files_arena: ?std.heap.ArenaAllocator = null,
    /// The project's files as last told to the servers (#262), apart from
    /// quick open's list: what a focus back compares against.
    watch_files: []const []const u8 = &.{},
    watch_arena: ?std.heap.ArenaAllocator = null,
    /// The folder `watch_files` were walked in (in `watch_arena`).
    watch_root: []const u8 = "",
    /// Asks a selection command for its pattern (prompt.zig).
    prompt: Prompt = .{},
    /// What selection commands did, or why they refused, for a moment
    /// over the bottom right corner (announced: `status` nodes).
    toasts: zui.widgets.Toasts = .{},
    /// Project search, below the text (Ctrl+Shift+F).
    project: ProjectPanel = .{},
    /// The file and folder menu's state (#531): its target, what's cut
    /// or copied, a question asked.
    file_menu: @import("view/file_menu.zig").State = .{},
    /// Drag and drop (#542).
    drop: @import("view/dropping.zig").State = .{},
    /// Syntax colors raised for high contrast (`contrasted`), for this
    /// background and theme.
    contrast_cache: std.AutoHashMapUnmanaged(@import("theme.zig").Style, zui.Color) = .empty,
    contrast_bg: zui.Color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
    contrast_theme: ?*const @import("theme.zig").Theme = null,
    /// The files open (main's): searched as buffers, and where a
    /// project replace makes its edits. Null: only `document`.
    files: ?*@import("files.zig").Files = null,
    /// Opens another file (a project search result): true when it's
    /// open, in this view's editor. Unset, only the file shown opens.
    open_file: ?struct { ctx: *anyopaque, call: *const fn (ctx: *anyopaque, path: []const u8) bool } = null,
    /// Told when one of `files` is shown (`showOpen`): main applies its
    /// language's options.
    shown: ?struct { ctx: *anyopaque, call: *const fn (ctx: *anyopaque, o: *@import("files.zig").Files.Open) void } = null,
    /// The tab the Save Changes? dialog asks about (#117); null: the
    /// dialog asks about closing the window.
    closing_tab: ?*@import("files.zig").Files.Open = null,
    /// The folder Open Folder chose, waiting on the Save Changes?
    /// dialog (#136): its close switches to it, not the window (owned).
    closing_folder: ?[]u8 = null,
    /// Syntax highlighting, when the text's language is known: the
    /// highlights drawn and the worker parsing the text. Plain otherwise.
    syntax: ?Syntax = null,
    /// Columns of the widest line, for the horizontal scroll range: of
    /// the whole text when it is small enough to measure, otherwise of
    /// the lines shown so far (the range grows as wider lines show).
    // ponytail: columns × the width of "0" is right for monospace text;
    // wide characters from fallback fonts (CJK, emoji) are wider, so the
    // end of such lines can be out of reach, and carets and clicks on
    // them are off. Text layout (E4) will measure lines.
    widest: usize,
    /// Modifiers held, followed through key events: clicks need them
    /// (Alt adds a cursor, Shift extends).
    mods: zui.Mods = .{},
    /// The text's zoom in percent (#88): 50 to 300, this run only.
    zoom: u16 = 100,
    /// The terminal's own zoom in percent (#398): Ctrl+= and Ctrl+wheel
    /// with the terminal's keys or over it; 50 to 300, this run only.
    terminal_zoom: u16 = 100,
    /// The whole window's zoom in percent (#191), 50 to 300: zui's
    /// `Ui.zoom`; starts at `window_zoom`.
    window_zoom: u16 = 100,
    /// The file shown against HEAD, for the gutter's change bars (#23).
    git_marks: @import("git_marks.zig").Marks = .{},
    /// The text shown's merge conflicts (#429, `view/conflict_blocks.zig`).
    conflicts: @import("conflicts.zig").Cache = .{},
    /// A change's old lines shown in place in the text (#419).
    change_block: ?@import("view/change_block.zig").Block = null,
    /// Vim's modes, while `options.vim_mode` (#144).
    vim: @import("vim.zig").Vim,
    /// Every changed file against HEAD in the text's place (#156).
    review: @import("view/review.zig").Review = .{},
    /// The active editor group's tabs, in order (#188); every open
    /// file is in at least one group's.
    tabs: std.ArrayList(*@import("files.zig").Files.Open) = .empty,
    /// The editor groups, left to right; none until the first split.
    groups: std.ArrayList(@import("view/groups.zig").Group) = .empty,
    /// The active group's index in `groups`.
    group: usize = 0,
    /// The next new group's key.
    group_key: u32 = 1,
    /// Each group's strip and text this frame (#609), by `groups.cells`.
    cells: [@import("view/groups.zig").max]@import("view/groups.zig").Cell = undefined,
    cells_len: usize = 0,
    /// Drawing a group with another under it: no bottom dock under its
    /// text (`bottomHeight`).
    upper_cell: bool = false,
    /// The tab strips' height this frame (`buildChrome`).
    strip_h: f32 = 0,
    /// The active group's text to take the keys in the next frame.
    group_focus: bool = false,
    /// Drawing an editor group not active.
    drawing_other: bool = false,
    /// A group asked to be the active one by what it drew while
    /// inactive (its change block's Open diff), taken once all are drawn.
    group_wanted: ?usize = null,
    /// The text to take the keyboard focus next frame (#478 review): a
    /// page that held it (Review Changes) closed from outside a frame,
    /// by `swala --remote`'s `open`.
    focus_text: bool = false,
    /// The keys to the text next frame whatever holds them (#489 review:
    /// a file opened from a side bar list).
    focus_text_now: bool = false,
    /// Runs notebook cells (#321): a kernel's client; none, running
    /// says so (`view/notebook_view.zig`).
    notebook_runner: ?@import("view/notebook_view.zig").Runner = null,
    /// The last press on a notebook's Markdown cell (a double click edits).
    notebook_click: u32 = 0,
    /// Completion at the caret (#226).
    completion: @import("view/completion.zig").State = .{},
    /// A plugin suggested for the file shown (#217).
    suggestion: @import("view/suggest_bar.zig").State = .{},
    /// The Markdown preview in this group's text's place (#211): kept
    /// by `syncPreview` from `md_preview_of` and the file shown.
    md_preview_shown: bool = false,
    /// The file whose preview this group shows when it's shown (#394):
    /// its `Files.Open.serial` (`previewKey`), 0 for none.
    md_preview_of: u64 = 0,
    /// What the Markdown preview parsed and measured (#211).
    md_preview: @import("view/markdown_preview.zig").Preview = .{},
    /// The rebase list in the text's place for a `git-rebase-todo` (#430).
    rebase_list: @import("view/rebase_list.zig").State = .{},
    /// A `git rebase -i` running, started by `rebase_onto` (#430).
    rebasing: @import("view/rebasing.zig").State = .{},
    /// The command git runs as its editor (`'<swala>' --wait`) and the
    /// `--remote` socket this swala serves, which it reaches: set by main
    /// when this swala serves one; empty, nothing rebases.
    git_editor: []const u8 = "",
    remote_socket: []const u8 = "",
    /// The first line of text in view, as last drawn (the preview follows it).
    top_line: u32 = 0,
    /// Reveal the caret of this editor's text when next drawn (a click in
    /// the preview moved it).
    reveal_editor: ?*Editor = null,
    /// The file against HEAD in the text's place (#24).
    diff_view: @import("view/diff_view.zig").DiffView = .{},
    /// Tab moves the focus between regions, as F6 does (#148).
    tab_moves_focus: bool = false,
    /// What an input method is composing, shown at the first caret.
    preedit: zui.Event.Preedit = .{},
    /// A paste is waiting for another app's text (read in the background):
    /// it goes in at the caret when the `paste` event says it is there.
    // ponytail: also set when there was nothing to paste at all; a
    // later paste event (only Ctrl+V starts reads) then pastes.
    paste_wanted: bool = false,
    /// The snippets offered (#558), the app's.
    snippet_set: ?*const @import("snippets.zig").Set = null,
    /// A snippet using `$CLIPBOARD` waiting for the clipboard's text.
    snippet_pending: ?@import("view/snippeting.zig").Pending = null,
    /// What the text's node last said of a snippet (#558 review).
    snippet_said: @import("view/snippeting.zig").Said = .{},
    /// Where the selection being dragged started, while the left button
    /// is held on the text.
    // ponytail: an offset, not an anchor: an edit during a drag (another
    // author's) shifts what it points at.
    drag_from: ?usize = null,
    /// What a drag extends by (#441): characters, or the words or lines a
    /// double or triple click selected (`drag_span`, kept selected).
    drag_unit: enum { char, word, line } = .char,
    drag_span: [2]usize = .{ 0, 0 },
    /// A Shift+double or triple click's anchor (#469): the drag extends
    /// from it by words or lines, never flipping to the span's start.
    drag_anchor: ?usize = null,
    /// The last press on the text: a second within the desktop's
    /// double-click time, near it, is a double click (#441).
    last_click: ?struct { ms: u32, x: f32, y: f32, count: u8 } = null,
    /// A caret, put by a click at the trailing edge of the
    /// cluster before it (`zui.text.hit.Place.trailing`): where the direction
    /// changes, one offset has two places on screen, and the caret shows
    /// on the edge clicked. Dropped by the next command, or an edit.
    trailing: ?struct { at: usize, ops: usize } = null,
    /// The first caret's column, kept until the caret or the text changes
    /// (finding it reads the line up to the caret).
    caret_column: ?struct { at: usize, ops: usize, column: usize } = null,
    /// Where text was last drawn: clicks of the next frame are placed
    /// with it (and tests aim with it).
    geometry: Geometry = .{},
    /// Where each line drawn last frame starts, from line `rows_first`:
    /// before lines are counted, line starts are estimates, so clicks
    /// must find the line drawn under them here, not estimate again.
    // ponytail: up to `max_rows` rows (a 4K screen at 14 px has ~110);
    // rows below fall back to estimates.
    rows: [max_rows]usize = undefined,
    rows_first: usize = 0,
    rows_len: usize = 0,
    /// The buffer's log length when `rows` were found: edits since (made
    /// earlier in the frame a click comes in) move them.
    rows_ops: usize = 0,
    /// Places reached on long lines, so the next frame (or caret column)
    /// walks on from near where the view is, not from the line's start.
    /// Dropped when the text changes.
    marks: [max_marks]Mark = undefined,
    marks_len: usize = 0,
    /// The next slot `remember` overwrites once `marks` is full.
    marks_next: usize = 0,
    marks_ops: usize = 0,
    /// Bytes walked over to reach columns, all told (tests check a step
    /// adds little).
    walked: usize = 0,
    /// A message in the window (`say`), in an info bar above the text.
    notice: Notice = .{},
    /// Frames built: a notice said before the first shows from the
    /// second, so screen readers hear it come (no events for the first).
    frames_built: usize = 0,
    /// When the carets' blink started (`Frame.time_ms`): input, or a
    /// caret moved or added, starts it over (`caretOn`).
    blink_from: ?i64 = null,
    /// The carets as last drawn (a hash), to see them move.
    blink_carets: u64 = 0,
    /// The save dialog asked for an untitled document: its id and the
    /// document, until a frame's `chosen` answers it.
    save_as: ?SaveAs = null,
    /// A save of an untitled document was asked for (Ctrl+S, the
    /// palette, `swala --remote save`): the frame asks where.
    save_wanted: bool = false,
    /// Save As asked for the file shown, whatever it is (#636):
    /// `save_wanted`'s dialog for a file with a name too.
    save_as_any: bool = false,
    /// Save All's untitled files still to ask about, one dialog at a
    /// time, by `Files.Open.serial` (#636; owned).
    save_all_next: std.ArrayList(u64) = .empty,
    /// Close Folder was asked for (#636): the frame closes it, through
    /// Save Changes? when files have unsaved changes.
    close_folder_wanted: bool = false,
    /// The file whose editor had the keys last frame, by serial (#637:
    /// `on_focus_change` saves it when that changes).
    auto_focus: ?u64 = null,
    /// Code lenses (#570): the rows at or above the top line last frame (the top
    /// line kept in place when rows come and go above it), and the
    /// menu of a line's lenses (its line start) while open.
    lens_top: struct { editor: usize = 0, rows: usize = 0 } = .{},
    lens_menu_open: bool = false,
    lens_menu_at: usize = 0,
    /// The window was asked to close with changes unsaved: the "Save
    /// Changes?" dialog shows (#60).
    close_dialog: bool = false,
    /// Save in that dialog is waiting for an untitled document's save
    /// dialog: the window closes once it's saved.
    close_after_save: bool = false,
    /// The view closed the window (`Frame.closeWindow`): this frame is
    /// its last.
    closing: bool = false,
    /// The decoration tooltip built last frame (its key), kept while its
    /// span shows so the pointer can move onto it.
    tip_key: u64 = 0,
    /// The language servers (main's), if any: definitions, hovers, and
    /// what they say (#46).
    servers: ?*Servers = null,
    /// Debugging (#325): the session and the configurations offered,
    /// made on first use.
    debugging: ?*@import("view/debugging.zig").Debugging = null,
    /// Run on entry points (#571): made on first use.
    runs: ?*@import("view/runnables.zig").State = null,
    /// The shown file's blame (#575), made on first use.
    blame: ?*@import("view/blaming.zig").State = null,
    /// Blame annotations in the gutter (#577), `toggle_blame_annotations`.
    blame_annotations: bool = false,
    /// `show_line_history`'s read and its palette (#577).
    line_history: ?*@import("view/line_history.zig").State = null,
    /// `show_file_history`'s read, the revision shown (#578).
    file_history: ?*@import("view/file_history.zig").State = null,
    /// The Run and Debug view in the side bar (#326).
    debug_shown: bool = false,
    /// The view shown once this run, at the first session's start.
    debug_opened: bool = false,
    /// The composer (#514): an agent's session, made on first use.
    composer: ?*@import("view/composer.zig").Composer = null,
    /// The composer in the side bar.
    composer_shown: bool = false,
    /// The Output panel's channels (#361): the app's; none in tests that
    /// don't make one.
    output: ?*@import("output.zig").Output = null,
    /// Languages whose crash `reportCrashes` said (#361).
    /// By name (#379 review): a plugins reload moves their places. Owned keys.
    crashes_said: std.StringHashMapUnmanaged(void) = .empty,
    /// Breakpoints (#324), every file's, the folder's while one is open.
    breakpoints: @import("breakpoints.zig").Breakpoints = .{ .gpa = std.heap.page_allocator },
    /// Their generation last written to the state folder.
    breakpoints_written: u64 = 0,
    /// When a change not yet written was first seen (ms, awake clock):
    /// written a second after, so typing doesn't write every frame.
    breakpoints_dirty_ms: ?i64 = null,
    /// The problems panel (Ctrl+Shift+M), below the text.
    problems: problems_panel.ProblemsPanel = .{},
    /// #261: the servers' answers last taken (`refs`, `rename`,
    /// `actions` serials), the rename prompt and its text, the code
    /// actions' menu.
    refs_seen: u64 = 0,
    rename_seen: u64 = 0,
    actions_seen: u64 = 0,
    rename_open: bool = false,
    rename_focus: bool = false,
    rename_text: std.ArrayList(u8) = .empty,
    actions_open: bool = false,
    /// Code plugins' panels (#235).
    plugin_panels: @import("view/plugin_panel.zig").PluginPanels = .{},
    /// The terminal dock (#93).
    terminals: @import("view/terminal_panel.zig").Terminals = .{},
    /// Ctrl+Shift+V on the terminal waits for the clipboard's text: the
    /// number of the terminal it's for (a pointer could be freed).
    terminal_paste: ?u32 = null,
    /// Where the pointer last moved to, since when (frame clock), and
    /// whether it still rests there (a key or text ends the rest until
    /// it moves again): past `hover_rest_ms` a language server is asked
    /// about the character under it.
    rest_point: ?zui.Event.Point = null,
    rest_since: i64 = 0,
    resting: bool = false,
    /// The language server's tooltip shown last, kept while the pointer
    /// is off its row (on the tooltip, WCAG 1.4.13; zui hides it once
    /// the pointer leaves both).
    hover_tip: ?struct { rect: zui.DrawList.Rect, key: u64 } = null,
    /// Where the pointer's hover card was drawn last (#367): the pointer
    /// on it keeps it.
    hover_card: ?zui.DrawList.Rect = null,
    /// Code blocks' colors in hover cards, READMEs and notebooks' Markdown
    /// (#401), kept while they show.
    code_colors: @import("markdown_blocks.zig").Cache = .{},
    /// A plugin's icon set or theme its notice's Use asked for (#405),
    /// for the app to write.
    use_chosen: ?Notice.Use = null,
    /// The definition peeked at (#402), its panel under the caret.
    peek: ?@import("view/peek.zig").Peek = null,
    /// Ctrl+hover (#402): Ctrl held (from its key events), the name
    /// under the pointer whose definition was asked for, and the answer
    /// for it (`start`/`end` in its file) shown in a card.
    ctrl_down: bool = false,
    preview_word: ?[2]usize = null,
    /// The document and its ops the word was asked in: another, or an
    /// edit, asks again.
    preview_doc: ?*const @import("Document.zig") = null,
    preview_ops: usize = 0,
    def_preview: ?@import("view/peek.zig").Peek = null,
    /// A key hid the card: none until the pointer moves.
    tip_hushed: bool = false,
    /// The `show_hover` popup's text (its id), and whether a second
    /// Ctrl+K Ctrl+I asked for the keys to go into it.
    hover_label: zui.Id = .none,
    hover_focus: bool = false,
    /// The columns the last frame drew (first, last): a click or a
    /// reveal in them asks for the window drawn, so it lands where the
    /// glyphs were drawn (`windowCols`).
    shown_cols: [2]usize = .{ 0, 0 },

    pub const SaveAs = struct { id: u32, doc: *Document };

    /// The pointer rests this long on the text before a language server
    /// is asked about what's under it.
    pub const hover_rest_ms = 500;

    /// What `say` shows.
    pub const Notice = struct {
        buf: [512]u8 = undefined,
        len: usize = 0,
        severity: zui.widgets.Severity = .info,
        revealed: bool = false,
        /// Counts the notices said: each a bar of its own, so a new
        /// message is announced (its node appears) even while one shows.
        serial: u64 = 0,
        /// About a save that failed: a save that works closes it.
        about_save: bool = false,
        /// An Output channel its Show Output opens (#361); null: none.
        output: ?[]const u8 = null,
        /// A plugin's icon set or theme offered (#405): Use writes it.
        use: ?Use = null,
        /// A server's download that failed by itself (#599): Try Again.
        retry: bool = false,
        /// The opening of a file changed on disk under unsaved edits
        /// (#567): Reload, Compare.
        disk: ?u64 = null,

        /// When it was first drawn (an info notice goes `notice_ms` after).
        since_ms: ?i64 = null,
        /// The card's height last frame: it's anchored by its bottom.
        card_h: f32 = 0,

        pub const Use = struct {
            key: enum { icon_set, theme },
            /// The setting's value, `<plugin>:<name>`.
            buf: [128]u8 = undefined,
            len: usize = 0,

            pub fn value(u: *const Use) []const u8 {
                return u.buf[0..u.len];
            }
        };

        pub fn text(n: *const Notice) []const u8 {
            return n.buf[0..n.len];
        }
    };

    /// Highlighting for the view (`syntax`): both outlive it.
    /// The view's highlights; `background` parses for them (null when
    /// the language is colored by its lexer).
    pub const Syntax = struct { highlights: *highlight.Highlights, background: ?*Background };

    pub const max_rows = 512;
    /// A view mark, a caret (or click) mark and a window mark for every
    /// row shown.
    pub const max_marks = 3 * max_rows;
    /// Lines shorter than this are walked from their start: no mark.
    pub const mark_after = 4096;
    /// Lines with right-to-left text up to this long (bytes) are laid
    /// out whole (`Laid`); past it, the part around the view, between
    /// safe cuts (`draw.window`, #333), from a `.window` mark.
    // ponytail: with no safe cut within `window_reach` columns (one
    // right-to-left run longer than that, or brackets open across it)
    // the line is drawn by column: carets, selections and clicks by
    // logical column. Reading on to the run's ends would lift it. A
    // window starts at its cut's column: glyphs before it wider than
    // their columns (a proportional fallback) and the tab stops they
    // push aren't carried into it (#333 D3).
    pub const max_laid = mark_after;
    /// Columns read past the view on each side before the cuts are
    /// looked for, so a ligature split by a cut is out of view.
    pub const window_margin = 32;
    /// The window's columns asked for rounded to this: a small scroll
    /// keeps its text, and zui's run cache.
    pub const window_quantum = 64;
    /// How far past those a safe cut is looked for (columns).
    pub const window_reach = 256;
    /// Most bytes a window lays out.
    pub const max_window = 16 << 10;

    /// Column `col` of the line starting at `start` begins `at` bytes in,
    /// at a cluster boundary. A line keeps one of each kind: where the
    /// view's left edge is, and where the caret or a click was, so one
    /// doesn't push out the other.
    pub const Mark = struct { start: usize, col: usize, at: usize, kind: Kind = .view };
    pub const Kind = enum { view, point, window };

    pub const Geometry = struct {
        /// x of column 0 and y of line 0's top, scrolled (pixels). y is
        /// f64: line 0 is far above the view in a file of millions of
        /// lines, and f32 is exact only to 16M; a row's y relative to the
        /// view is small again.
        // ponytail: x stays f32: scrolled past 16M pixels (some 2M
        // columns), text is drawn and hit a few pixels off; x relative to
        // the view, as for y, would fix it.
        text_x: f32 = 0,
        line0_y: f64 = 0,
        column_w: f32 = 0,
        line_h: f32 = 0,
        /// The scale these pixels are in: the output's times the
        /// window's zoom.
        scale: f32 = 1,
        /// The window's zoom in that scale (#191).
        zoom: f32 = 1,
        /// A block between lines (#419: a change's old lines): `gap_h`
        /// pixels after line `gap_after`, the lines below moved down.
        gap_after: ?usize = null,
        gap_h: f64 = 0,
        /// The lines with a code lens row above them (#570), sorted:
        /// each a line high, moving its line and those below down.
        lens_lines: []const u32 = &.{},

        /// Line `line`'s top below line 0's (pixels), past the gap and
        /// the lens rows over it (its own too).
        pub fn below(g: Geometry, line: usize) f64 {
            const gap = if (g.gap_after) |a| (if (line > a) g.gap_h else 0) else 0;
            return @as(f64, @floatFromInt(line + g.lensRows(line))) * g.line_h + gap;
        }

        /// How many lens rows are at or above line `line` (#570).
        pub fn lensRows(g: Geometry, line: usize) usize {
            return std.sort.upperBound(u32, g.lens_lines, line, struct {
                fn order(l: usize, x: u32) std.math.Order {
                    return std.math.order(l, x);
                }
            }.order);
        }

        /// Whether line `line` has a lens row above it.
        pub fn hasLens(g: Geometry, line: usize) bool {
            const n = g.lensRows(line);
            return n > 0 and g.lens_lines[n - 1] == line;
        }

        /// Line `line`'s top, scrolled (pixels).
        pub fn y(g: Geometry, line: usize) f64 {
            return g.line0_y + g.below(line);
        }

        /// The line at `dy` below line 0's top (in the gap: the line
        /// above it), within `count` lines.
        pub fn lineAt(g: Geometry, dy: f64, count: usize) usize {
            if (count == 0 or !(g.line_h > 0)) return 0;
            if (g.lens_lines.len > 0) {
                // The last line whose row (its lens row on top) starts at
                // or above `dy`: a binary search, rows not one height.
                var lo: usize = 0;
                var hi: usize = count - 1;
                while (lo < hi) {
                    const mid = lo + (hi - lo + 1) / 2;
                    const top = g.below(mid) - (if (g.hasLens(mid)) g.line_h else 0);
                    if (top <= dy) lo = mid else hi = mid - 1;
                }
                return lo;
            }
            var d = dy;
            if (g.gap_after) |a| {
                const gap_top = @as(f64, @floatFromInt(a + 1)) * g.line_h;
                if (d >= gap_top + g.gap_h) d -= g.gap_h else if (d >= gap_top) return @min(a, count - 1);
            }
            return @intFromFloat(std.math.clamp(@floor(d / g.line_h), 0, @as(f64, @floatFromInt(count - 1))));
        }

        /// The output's scale alone, as a resize event gives it.
        pub fn outputScale(g: Geometry) f32 {
            return if (g.zoom > 0) g.scale / g.zoom else g.scale;
        }
    };

    /// Texts up to this size are measured whole for `widest`.
    const measured = 64 << 20;

    pub const save = saving.save;
    pub const saveNow = saving.saveNow;
    pub const saveDoc = saving.saveDoc;
    pub const buildTabs = tabs.buildTabs;
    pub const finishClose = saving.finishClose;
    pub const switchFolder = saving.switchFolder;
    pub const callOff = saving.callOff;
    pub const stepTab = tabs.stepTab;
    pub const nextTab = tabs.nextTab;
    pub const previousTab = tabs.previousTab;
    pub const closeShownTab = tabs.closeShownTab;
    pub const closeOtherTabs = tabs.closeOtherTabs;
    pub const closeTabsToRight = tabs.closeTabsToRight;
    pub const closeAllTabs = tabs.closeAllTabs;
    pub const closeTab = tabs.closeTab;
    pub const closeTabNow = tabs.closeTabNow;
    pub const switchTab = tabs.switchTab;
    pub const switchTabForward = tabs.switchTabForward;
    pub const switchTabBack = tabs.switchTabBack;
    pub const endTabWalk = tabs.endTabWalk;
    pub const reopenClosedTab = tabs.reopenClosedTab;
    pub const saveAs = saving.saveAs;
    pub const saveAsShown = saving.saveAsShown;
    pub const saveAll = saving.saveAll;
    pub const closeFolder = saving.closeFolder;
    pub const close = saving.close;
    pub const changedDocs = saving.changedDocs;
    const changedSentence = saving.changedSentence;
    pub const saveChangesDialog = saving.saveChangesDialog;
    pub const tryAgain = saving.tryAgain;
    pub const sayAboutSave = saving.sayAboutSave;
    pub const saveTo = saving.saveTo;

    pub const goToDefinition = hover.goToDefinition;
    pub const showHover = hover.showHover;
    pub const findReferences = lsp_actions.findReferences;
    pub const renameSymbol = lsp_actions.renameSymbol;
    pub const codeActions = lsp_actions.codeActions;
    pub const hoverOpen = hover.hoverOpen;
    pub const hoverTip = hover.hoverTip;
    pub const sayServers = hover.sayServers;
    pub const takeFromServers = hover.takeFromServers;

    pub const trackMods = text_pane.trackMods;
    pub const press = text_pane.press;
    pub const keepEdge = text_pane.keepEdge;
    pub const shownLineStart = text_pane.shownLineStart;
    pub const offsetAt = text_pane.offsetAt;
    pub const markFor = text_pane.markFor;
    pub const remember = text_pane.remember;
    pub const walkTo = text_pane.walkTo;
    pub const caretColumn = text_pane.caretColumn;
    pub const columnOf = text_pane.columnOf;
    pub const caretsOn = text_pane.caretsOn;
    pub const reveal = text_pane.reveal;
    pub const placeOf = text_pane.placeOf;
    pub const laidAround = text_pane.laidAround;
    pub const colorsOf = text_pane.colorsOf;
    pub const contrasted = text_pane.contrasted;
    const colorsIn = text_pane.colorsIn;
    pub const drawLine = text_pane.drawLine;
    pub const drawConcealed = text_pane.drawConcealed;
    pub const drawPreedit = text_pane.drawPreedit;
    pub const markers = text_pane.markers;

    pub const takeEvents = input.takeEvents;
    pub const act = input.act;
    pub const buildPalette = input.buildPalette;
    pub const listProjectFiles = input.listProjectFiles;
    pub const walkProject = input.walkProject;
    pub const openPalette = input.openPalette;
    pub const quickOpen = input.quickOpen;
    pub const selectTheme = theme_pick.selectTheme;
    pub const openThemePick = theme_pick.openThemePick;
    pub const selectFont = @import("view/font_pick.zig").selectFont;
    pub const goToLine = @import("view/go_to_line.zig").goToLine;
    pub const pipeSelections = @import("view/piping.zig").ask;
    pub const selectUiFont = @import("view/font_pick.zig").selectUiFont;
    pub const newFile = input.newFile;
    pub const openProjectFile = input.openProjectFile;
    pub const toggleExplorer = input.toggleExplorer;
    pub const toggleSourceControl = input.toggleSourceControl;
    pub const focusExplorer = input.focusExplorer;
    pub const newFileInExplorer = input.newFileInExplorer;
    pub const newFolderInExplorer = input.newFolderInExplorer;
    pub const refreshExplorer = input.refreshExplorer;
    pub const collapseExplorer = input.collapseExplorer;
    pub const zoomIn = input.zoomIn;
    pub const zoomOut = input.zoomOut;
    pub const zoomReset = input.zoomReset;
    /// The whole window a step bigger (#191).
    pub const windowZoomIn = input.windowZoomIn;
    /// The whole window a step smaller (#191).
    pub const windowZoomOut = input.windowZoomOut;
    /// The whole window back to `window_zoom` (#191).
    pub const windowZoomReset = input.windowZoomReset;

    /// The text's size in logical pixels: `font_size` at the zoom.
    pub fn textSize(v: *const View) f32 {
        return v.options.font_size * @as(f32, @floatFromInt(v.zoom)) / 100;
    }

    /// The terminal's faces (#310): `terminal.font`'s, else the text's.
    pub fn terminalFaces(v: *const View) []const zui.text.Face {
        return if (v.terminal_faces.len > 0) v.terminal_faces else v.faces;
    }

    /// The terminal's text size, at its own zoom (#398): `terminal.font_size`,
    /// else the text's.
    pub fn terminalSize(v: *const View) f32 {
        return (v.options.terminal_font_size orelse v.options.font_size) * @as(f32, @floatFromInt(v.terminal_zoom)) / 100;
    }
    pub const focusProblems = input.focusProblems;
    pub const trustFolder = trust_bar.trustFolder;
    pub const restrictFolder = trust_bar.restrictFolder;
    pub const trusts = trust_bar.trusts;
    pub const askTrust = trust_bar.askTrust;
    pub const openFile_ = input.openFile_;
    /// Asks for the folder dialog in the next frame (File › Open Folder…).
    pub const openFolder = input.openFolder;
    pub const newWindow = input.newWindow;
    pub const newWindowFor = input.newWindowFor;
    pub const canStartWindows = input.canStartWindows;
    pub const openFolderInNewWindow = input.openFolderInNewWindow;
    pub const hasProject = input.hasProject;
    /// Makes a folder the project: search, quick open, the explorer and
    /// the language servers follow it; the old tabs close first (`switchFolder`).
    pub const setProject = input.setProject;
    /// What the open dialog asks for: files to open in tabs, or a folder
    /// to make the project.
    /// `folder_window` (#552): the folder chosen opens in a new window.
    pub const OpenKind = enum { files, folder, folder_window };
    pub const openChosen = input.openChosen;
    pub const buildChrome = input.buildChrome;

    pub const drawText = text_pane.drawText;

    pub fn init(gpa: std.mem.Allocator, faces: []const zui.text.Face, editor: *Editor) !View {
        const text = &editor.buffer.text;
        const widest = if (text.len() <= measured) try lines.widest(gpa, text) else 0;
        return .{ .faces = faces, .editor = editor, .lines = .init(text), .keymap = try .default(gpa), .widest = widest, .vim = .init(gpa), .breakpoints = .init(gpa) };
    }

    /// Shows `editor` (`document` its file, `syntax` its colors) in
    /// place of the one shown: what was cached for the old text goes;
    /// the keys, options and panels stay.
    pub fn show(v: *View, editor: *Editor, document: ?*Document, colors: ?Syntax) !void {
        const text = &editor.buffer.text;
        v.widest = if (text.len() <= measured) try lines.widest(editor.gpa, text) else 0;
        v.editor = editor;
        // The old editor's lens rows may go with it (#570 review).
        v.geometry.lens_lines = editor.lenses.rows.items;
        v.document = document;
        v.syntax = colors;
        v.lines = .init(text);
        v.preedit = .{};
        v.drag_from = null;
        v.trailing = null;
        v.caret_column = null;
        v.change_block = null;
        v.rows_len = 0;
        v.rows_ops = 0;
        v.marks_len = 0;
        v.marks_ops = 0;
        v.walked = 0;
        // A Ctrl+V still being read was for the editor shown before.
        v.paste_wanted = false;
        // An open find bar's query applies to this editor too.
        v.find_bar.refind = true;
    }

    /// Shows the open file `o`: its parse started, `shown` told.
    pub fn showOpen(v: *View, o: *@import("files.zig").Files.Open) !void {
        o.preview_only = false; // shown: a file like any other
        // In the active group's tabs: a new one right of the one shown
        // (#142); then any other file opened and in no group's.
        if (std.mem.indexOfScalar(*@import("files.zig").Files.Open, v.tabs.items, o) == null) {
            const at = if (tabs.shownIndex(v)) |i| i + 1 else v.tabs.items.len;
            try v.tabs.insert(v.editor.gpa, at, o);
        }
        try tabs.adopt(v);
        if (v.files) |fs| fs.parse(o) catch |e| log.warn("{s}: not parsed: {t}", .{ o.doc.path, e });
        try v.show(&o.doc.editor, &o.doc, o.syntax());
        if (v.shown) |h| h.call(h.ctx, o);
        v.welcome_shown = false;
        v.settings_shown = false;
        v.about_shown = false;
        v.plugin_tab_shown = false;
        v.syncPreview();
        tabs.dropStandIn(v, o);
        if (!o.doc.isUntitled()) v.noteRecent(.file, o.doc.path);
        try tabs.noteUsed(v, o);
    }

    /// A group not active, in its column: its text (or Welcome), as it
    /// was; its pages' other contents aren't drawn there.
    // ponytail: Settings shows only in the active group (the app draws
    // its rows in one place, `settings_area`).
    fn drawOther(v: *View, f: *zui.Ui.Frame, metrics: Metrics, col: zui.DrawList.Rect, notice_h: f32, k: usize) !void {
        try f.pushId(groups.scopeOf(v, k));
        defer f.popId();
        v.drawing_other = true;
        defer v.drawing_other = false;
        if (v.settings_shown or v.plugin_tab_shown) return;
        if (v.welcome_shown) {
            const page = v.pageRect(col, notice_h);
            // A choice made there followed too (#588 review), in this
            // group (activated for the draw).
            if (try welcome.build(f, page, &v.keymap, &v.recent, v.canStartWindows())) |c| try v.followWelcome(f, c);
            return;
        }
        if (v.about_shown) {
            const page = v.pageRect(col, notice_h);
            _ = try v.buildAbout(f, page);
            return;
        }
        if (@import("view/image_view.zig").shown(v)) {
            try @import("view/image_view.zig").build(v, f, v.pageRect(col, notice_h), null);
            return;
        }
        if (@import("view/binary_page.zig").shown(v)) {
            const page = v.pageRect(col, notice_h);
            try @import("view/binary_page.zig").build(v, f, page);
            return;
        }
        if (v.md_preview_shown) {
            const page = v.pageRect(col, notice_h);
            if (try @import("view/markdown_preview.zig").build(v, f, page)) |a| try v.followPreview(f, a);
            return;
        }
        if (@import("view/notebook_view.zig").shown(v)) {
            try @import("view/notebook_view.zig").build(v, f, v.pageRect(col, notice_h));
            return;
        }
        try v.drawText(f, metrics, col, notice_h, groups.idOf(v, k), false);
    }

    /// What a click in the Markdown preview asked (#211): the caret on a
    /// line of the text, or a file beside the document opened.
    fn followPreview(v: *View, f: *zui.Ui.Frame, a: @import("view/markdown_preview.zig").Asked) !void {
        f.redrawIn(0);
        switch (a) {
            .line => |line| {
                const at = v.lines.start(@min(line, v.lines.count() -| 1));
                try v.run(.{ .select = .{ .tail = at, .head = at } });
                v.reveal_editor = v.editor;
            },
            .open => |rel| {
                const path = try @import("view/markdown_preview.zig").pathBeside(v, f.arena, rel) orelse
                    return v.say(.info, "{s} is outside the folder; it isn't opened.", .{rel});
                if (!(v.openFile(path) catch false)) v.say(.warning, "{s} didn't open.", .{rel});
            },
        }
    }

    /// A Markdown file is shown: its extension says so.
    pub fn markdownShown(v: *const View) bool {
        const d = v.document orelse return false;
        if (v.pageShown()) return false;
        const ext = std.fs.path.extension(d.path);
        for ([_][]const u8{ ".md", ".markdown", ".mdx" }) |e| if (std.ascii.eqlIgnoreCase(ext, e)) return true;
        return false;
    }

    /// `markdown_preview` (#211): the shown Markdown file's preview in a
    /// new group right of this one; the keys stay with the text.
    pub fn markdownPreview(v: *View) !void {
        if (!v.markdownShown()) return v.say(.info, "Only Markdown files have a preview.", .{});
        const was = v.group;
        if (!try @import("view/groups.zig").split(v)) return;
        v.md_preview_of = v.previewKey();
        v.syncPreview();
        @import("view/groups.zig").focus(v, was);
    }

    /// `markdown_preview_toggle` (#211): the preview in the text's place,
    /// or the text again.
    pub fn toggleMarkdownPreview(v: *View) Editor.Error!void {
        if (v.md_preview_shown) {
            v.md_preview_of = 0;
            v.md_preview_shown = false;
            v.group_focus = true;
            return;
        }
        if (!v.markdownShown()) return v.say(.info, "Only Markdown files have a preview.", .{});
        v.md_preview_of = v.previewKey();
        v.syncPreview();
    }

    /// The shown file's text in its place: not its Markdown preview, a
    /// notebook as its JSON (Open File from the diff view, #489).
    pub fn showAsText(v: *View) void {
        v.md_preview_of = 0;
        v.md_preview_shown = false;
        if (tabs.shownIndex(v)) |i| if (v.tabs.items[i].notebook) |p| {
            p.as_text = true;
        };
    }

    /// The file shown, as `md_preview_of` names it: its serial among the
    /// files open, or, with no `files` (one document), any key but 0.
    pub fn previewKey(v: *const View) u64 {
        if (v.document == null) return 0;
        if (tabs.shownIndex(v)) |i| return v.tabs.items[i].serial;
        return if (v.files == null) std.math.maxInt(u64) else 0;
    }

    /// The preview shows only for the file it was asked for (#394), and
    /// only while that file is Markdown: another file shown in the group
    /// is its text, the preview's file shown again its preview.
    pub fn syncPreview(v: *View) void {
        v.md_preview_shown = v.md_preview_of != 0 and v.md_preview_of == v.previewKey() and v.markdownShown();
    }

    /// Puts `path` first in the recent list, kept at once; a file inside
    /// the folder open isn't listed, the folder is (#265).
    pub fn noteRecent(v: *View, kind: @import("recent.zig").Kind, path: []const u8) void {
        const store = v.recent_store orelse return;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const n = std.Io.Dir.cwd().realPathFile(store.io, path, &buf) catch return;
        if (kind == .file and v.project.root.len > 0) {
            var root: [std.fs.max_path_bytes]u8 = undefined;
            if (std.Io.Dir.cwd().realPathFile(store.io, v.project.root, &root)) |m| {
                if (@import("recent.zig").inside(root[0..m], buf[0..n])) return;
            } else |_| {}
        }
        v.recent.add(kind, buf[0..n]);
        v.recent.save(store.io, store.dir);
    }

    /// The Welcome tab, opened and shown (Help › Welcome).
    pub fn showWelcome(v: *View) Editor.Error!void {
        v.welcome = true;
        v.welcome_shown = true;
        v.settings_shown = false;
        v.about_shown = false;
        v.plugin_tab_shown = false;
    }

    /// The About swala tab, opened and shown (Help › About swala, #317),
    /// its rows made afresh.
    pub fn showAbout(v: *View) Editor.Error!void {
        v.about_page = .info;
        v.about = true;
        v.about_shown = true;
        v.about_stale = true;
        v.welcome_shown = false;
        v.settings_shown = false;
        v.plugin_tab_shown = false;
    }

    /// The Plugins view (`show_plugins`, Ctrl+Shift+X, #348): shown in
    /// the side bar, in the explorer's place, or hidden.
    pub fn showPlugins(v: *View) Editor.Error!void {
        if (v.plugins_shown) {
            v.plugins_shown = false;
            return;
        }
        @import("view/places.zig").clearFor(v, .plugins);
        v.plugins_shown = true;
    }

    /// Plugin `id`'s details in the tab, shown; `pin` keeps the tab,
    /// else it's a preview the next replaces (a kept one is replaced
    /// too: one tab for a plugin's details).
    pub fn showPluginDetails(v: *View, id: []const u8, name: []const u8, pin: bool) void {
        const same = v.plugin_tab and std.mem.eql(u8, v.pluginTabId(), id);
        const n = @min(id.len, v.plugin_tab_id_buf.len);
        @memcpy(v.plugin_tab_id_buf[0..n], id[0..n]);
        v.plugin_tab_id_len = n;
        const m = @min(name.len, v.plugin_tab_name_buf.len);
        @memcpy(v.plugin_tab_name_buf[0..m], name[0..m]);
        v.plugin_tab_name_len = m;
        v.plugin_tab_pinned = pin or (same and v.plugin_tab_pinned);
        v.showPluginTab();
    }

    pub fn showPluginTab(v: *View) void {
        v.plugin_tab = true;
        v.plugin_tab_shown = true;
        v.welcome_shown = false;
        v.settings_shown = false;
        v.about_shown = false;
    }

    /// Closes the plugin's details tab; the file behind it shows.
    pub fn closePluginTab(v: *View) void {
        v.plugin_tab = false;
        v.plugin_tab_shown = false;
    }

    pub fn pluginTabId(v: *const View) []const u8 {
        return v.plugin_tab_id_buf[0..v.plugin_tab_id_len];
    }

    pub fn pluginTabTitle(v: *const View) []const u8 {
        return v.plugin_tab_name_buf[0..v.plugin_tab_name_len];
    }

    /// What's New (#586: Help › What's New, `show_release_notes`): every
    /// section up to this version, in the About tab's place.
    pub fn showReleaseNotes(v: *View) Editor.Error!void {
        try v.openNotes(null, true, false);
    }

    /// What's New after an update from `since` (main.zig's check).
    /// `behind`: its tab opened, the file shown kept (one named on the
    /// command line, #586 review).
    pub fn openNotes(v: *View, since: ?@import("release_notes.zig").Version, every: bool, behind: bool) error{OutOfMemory}!void {
        const fresh = try @import("view/release_notes_page.zig").make(v.editor.gpa, since, every);
        if (v.notes) |*n| n.deinit();
        v.notes = fresh;
        v.about_page = .notes;
        v.about = true;
        if (behind) return;
        v.notes_focus = true;
        v.about_shown = true;
        v.welcome_shown = false;
        v.settings_shown = false;
        v.plugin_tab_shown = false;
    }

    /// The About tab's slot shown as it is (About or What's New), its
    /// tab chosen.
    pub fn revealAbout(v: *View) void {
        v.about_shown = true;
        if (v.about_page == .info) v.about_stale = true;
        v.welcome_shown = false;
        v.settings_shown = false;
        v.plugin_tab_shown = false;
    }

    /// The About tab's title: "About swala", or What's New's.
    pub fn aboutLabel(v: *const View) []const u8 {
        if (v.about_page == .notes) if (v.notes) |n| return n.title;
        return "About swala";
    }

    /// Closes the About tab; the file behind it shows.
    pub fn closeAbout(v: *View) void {
        v.about = false;
        v.about_shown = false;
    }

    /// The About page in `page`; Copy puts `--info`'s plain text on the
    /// clipboard.
    fn buildAbout(v: *View, f: *zui.Ui.Frame, page: zui.DrawList.Rect) !void {
        if (v.about_page == .notes) if (v.notes) |*n| return @import("view/release_notes_page.zig").build(f, page, n, v.faces, &v.notes_focus);
        const info = @import("info.zig");
        var palette: ?[16]zui.Color = null;
        if (v.terminals.colors) |c| palette = c.ansi;
        const title = v.about_title;
        const choice = try @import("view/about.zig").build(f, page, v.faces, v.options.font_size, title, v.about_rows, palette) orelse return;
        switch (choice) {
            .copy => {
                var out: std.Io.Writer.Allocating = .init(f.arena);
                try info.render(&out.writer, title, v.about_rows, .none, 1000);
                _ = try f.copy(out.written());
                v.say(.info, "Copied swala's info.", .{});
            },
        }
    }

    /// The dock's height as `layoutBottom` sized it this frame, with
    /// the divider above it (0 hidden).
    pub fn bottomHeight(v: *const View) f32 {
        // A group above another in its column (#609): the dock isn't under it.
        if (!v.dock.below or v.upper_cell) return 0;
        const r = v.dock.rect;
        return r.h + @as(f32, if (r.h > 0) v.bottom_line else 0);
    }

    /// A page's room in a group's column: below the notice, above the
    /// bottom panes, as the text has it.
    pub fn pageRect(v: *const View, col: zui.DrawList.Rect, notice_h: f32) zui.DrawList.Rect {
        const below = v.bottomHeight();
        return .{ .x = col.x, .y = col.y + notice_h, .w = col.w, .h = @max(0, col.h - notice_h - below) };
    }

    /// `build` in `rect` under `which`'s colors (#357).
    fn regionBuild(v: *View, f: *zui.Ui.Frame, which: @import("region.zig").Region, comptime build_fn: anytype, rect: zui.DrawList.Rect) !?keymap.Action {
        var scope: @import("region.zig").Scope = undefined;
        scope.begin(f, v.regions.get(which));
        defer scope.end(f);
        return build_fn(v, f, rect);
    }

    /// Lays the text and the dock out over `rect` (#266, #369): zui's
    /// `splitN`, a divider above the dock, dragged or moved with the
    /// arrows; the text keeps `min_text`, the dock `min_pane`. Not
    /// resized yet, the dock takes its own height, at most three
    /// quarters of `whole` (the editor's height, the bars above the
    /// text in it); resized, its fraction in `dock.size`. Maximised, the
    /// text folds away; the divider dragged down opens it again.
    pub fn layoutBottom(v: *View, f: *zui.Ui.Frame, rect: zui.DrawList.Rect, whole: f32) !void {
        v.bottom_line = @max(1, @round(f.scale));
        // Beside the editor (#495): laid out by `layoutSide` already; one
        // opened this frame gets its room the next.
        v.dock.below = false;
        if (v.dock.position != .bottom) {
            if (!v.dock.open) {
                v.dock.maximized = false;
                v.dock.rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
            } else if (v.dock.rect.w == 0) {
                // Opened this frame, after the side was laid out: built
                // now over the text's side of `rect` (what it focuses is
                // there), laid out properly next frame.
                const w_side = @min(rect.w, @max(min_side * f.scale, @round(rect.w * 0.35)));
                const left = v.dock.position == .left;
                v.dock.rect = .{ .x = if (left) rect.x else rect.x + rect.w - w_side, .y = rect.y, .w = w_side, .h = rect.h };
                f.redrawIn(0);
            }
            return;
        }
        v.dock.below = true;
        v.dock.rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
        if (!v.dock.open) {
            v.dock.maximized = false;
            return;
        }
        const room = @max(1, rect.h - v.bottom_line);
        const cap = @min(1, @max(0, 0.75 * whole - 2 * v.bottom_line) / room);
        const own = @round(@min(f.height * 0.35, 300 * f.scale)) / room;
        const size = if (std.math.isNan(v.dock.size)) @min(own, cap) else v.dock.size;
        var panes = [2]zui.widgets.Pane{
            .{ .size = @max(0.01, 1 - size), .min = min_text, .collapsible = true, .collapsed = v.dock.maximized },
            .{ .size = size, .min = min_pane },
        };
        const rects = try zui.widgets.splitN(f, @src(), rect, .column, &panes, .{ .label = "Resize Panel" });
        v.dock.maximized = panes[0].collapsed;
        v.dock.rect = rects[1];
        if (panes[1].size != size) v.dock.size = panes[1].size;
    }

    /// `toggle_secondary_side_bar` (#496): shown or hidden; hidden while
    /// it had the keys, the text gets them.
    /// Shows or hides piece `i` of the window (#533,
    /// `config.Options.chrome_keys`); the app writes it to config.json.
    pub fn toggleChrome(v: *View, i: usize) void {
        const on = !v.options.chromeAt(i);
        v.options.setChrome(i, on);
        const bit = @as(u32, 1) << @intCast(i);
        v.chrome_toggled |= bit;
        // The value asked for (#588 review): another file shown before
        // the app writes it copies the config's options back in.
        if (on) v.chrome_wanted |= bit else v.chrome_wanted &= ~bit;
    }

    /// Customize Layout's menu (#533).
    pub fn customizeLayout(v: *View) Editor.Error!void {
        @import("view/layout_menu.zig").open(v);
    }

    pub fn toggleSecondarySideBar(v: *View) Editor.Error!void {
        try @import("view/places.zig").toggleBar(v, .secondary);
    }

    /// The views each put where `p` says (#497: `layout.views` read
    /// again), each shown one shown in its new place.
    pub fn placeAll(v: *View, p: @import("config.zig").ViewPlaces) void {
        places.placeAll(v, p);
        v.views_moved = false;
    }

    /// `toggle_primary_side_bar` (#497): its view hidden, or the one it
    /// hid shown again.
    pub fn togglePrimarySideBar(v: *View) Editor.Error!void {
        try @import("view/places.zig").toggleBar(v, .primary);
    }

    /// The panel on the left or right of `main` (#495), its whole height:
    /// zui's `splitN` along the row, the text keeping `min_text`, the panel
    /// at least `min_side` wide; resized, its fraction in `dock.width`.
    /// `main` less the panel; the panel's rect in `dock.rect`.
    pub fn layoutSide(v: *View, f: *zui.Ui.Frame, main: zui.DrawList.Rect) !zui.DrawList.Rect {
        if (v.dock.position == .bottom) return main;
        v.dock.rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
        if (!v.dock.open) return main;
        const own = @round(@min(main.w * 0.35, 420 * f.scale)) / @max(1, main.w);
        const width = if (std.math.isNan(v.dock.width)) own else v.dock.width;
        const left = v.dock.position == .left;
        const text_part: zui.widgets.Pane = .{ .size = @max(0.01, 1 - width), .min = min_text, .collapsible = true, .collapsed = v.dock.maximized };
        const dock_pane: zui.widgets.Pane = .{ .size = width, .min = min_side };
        var panes = if (left) [2]zui.widgets.Pane{ dock_pane, text_part } else [2]zui.widgets.Pane{ text_part, dock_pane };
        const rects = try zui.widgets.splitN(f, @src(), main, .row, &panes, .{ .label = "Resize Panel" });
        const d: usize = if (left) 0 else 1;
        v.dock.maximized = panes[1 - d].collapsed;
        v.dock.rect = rects[d];
        if (panes[d].size != width) v.dock.width = panes[d].size;
        return rects[1 - d];
    }

    /// `move_panel` (#495): the panel at `position`, for the app to write
    /// as `panel.position`.
    pub fn movePanel(v: *View, position: @import("config.zig").PanelPosition) void {
        if (v.dock.position == position) return;
        v.dock.position = position;
        v.panel_moved = true;
        v.dock.rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    }

    /// `reload_plugins` (#275): the app scans the plugins folders again,
    /// and the plugins index is fetched again.
    pub fn reloadPlugins(v: *View) Editor.Error!void {
        v.plugins_reload = true;
        @import("view/suggest_bar.zig").refetch(v);
    }

    /// The bottom panes take the text's room, or give it back; with none
    /// open, the problems open maximised.
    pub fn toggleMaximizedPanel(v: *View) Editor.Error!void {
        if (!v.dock.open) {
            dock.togglePanel(v);
            v.dock.maximized = true;
            return;
        }
        v.dock.maximized = !v.dock.maximized;
    }

    /// `toggle_panel` (#369): the dock hidden, or shown on the tab shown
    /// last (the terminal included).
    pub fn togglePanel(v: *View) Editor.Error!void {
        dock.togglePanel(v);
    }

    /// `kill_terminal` (#369): the shown terminal closed.
    pub fn killTerminal(v: *View) Editor.Error!void {
        dock.killTerminal(v);
    }

    /// The least the text keeps beside the bottom panes, logical pixels.
    pub const min_text = 64;
    /// The least the dock keeps: its strip and a line or two.
    pub const min_pane = 56;
    /// A side panel's least width (#495): its tab strip stays readable.
    pub const min_side = 240;

    /// A page (Welcome, Settings) is the tab shown, not a file.
    /// Whether the shown file's language conceals values (#220) and
    /// the `conceal` setting is on: Show Values is offered.
    /// Whether a paste event is the text's: Ctrl+V's, or a snippet's
    /// `$CLIPBOARD` (#558).
    pub fn pasteWaits(v: *const View) bool {
        return v.paste_wanted or v.snippet_pending != null;
    }

    pub fn concealable(v: *const View) bool {
        const sy = v.syntax orelse return false;
        return v.options.conceal and !v.pageShown() and sy.highlights.language.lexer.conceal;
    }

    /// Whether the About tab shows in any group (#317): its rows are
    /// refreshed while it does.
    pub fn aboutShownAnywhere(v: *const View) bool {
        if (v.about_shown and v.about_page == .info) return true;
        for (v.groups.items) |g| if (g.saved) |s| if (s.about_shown and s.about_page == .info) return true;
        return false;
    }

    /// The serial of the opening shown (`Files.Open.serial`), 0 for
    /// none or text not in `files`.
    pub fn openingSerial(v: *const View) u64 {
        const fs = v.files orelse return 0;
        const doc = v.document orelse return 0;
        for (fs.list.items) |o| if (&o.doc == doc) return o.serial;
        return 0;
    }

    pub fn pageShown(v: *const View) bool {
        return v.welcome_shown or v.settings_shown or v.about_shown or v.plugin_tab_shown;
    }

    /// The Settings tab, opened and shown (#123).
    pub fn showSettings(v: *View) void {
        v.settings_tab = true;
        v.settings_shown = true;
        v.welcome_shown = false;
        v.about_shown = false;
        v.plugin_tab_shown = false;
    }

    /// Closes the Settings tab; the file behind it shows.
    pub fn closeSettings(v: *View) void {
        v.settings_tab = false;
        v.settings_shown = false;
    }

    /// Says `fmt` in the window (an info bar above the text, read by
    /// screen readers: a status for `.info`, an alert for warnings and
    /// errors) until it's closed or another replaces it.
    /// The notice's card (#274): zui's info bar in a popup layer, at most
    /// 440 px wide, its bottom a margin above the status bar (`bottom`'s
    /// top) and its right a margin in from the window's; an info notice
    /// closed after `notice_ms`.
    // ponytail: one notice at a time and no list of those gone (a bell);
    // both when notices come often enough to need them.
    fn buildNotice(v: *View, f: *zui.Ui.Frame, bottom: zui.DrawList.Rect, click_id: zui.Id) !void {
        const n = &v.notice;
        if (n.revealed and n.severity == .info) {
            const since = n.since_ms orelse f.time_ms;
            n.since_ms = since;
            const left = since + notice_ms - f.time_ms;
            if (left <= 0) n.revealed = false else f.redrawIn(@as(u32, @intCast(left)));
        }
        const s = f.scale;
        const margin = @round(f.theme.spacing.xl * s);
        // Clear of the dock (#506): above it when it's below the text,
        // left of it when it's on the right, so its controls take clicks.
        const d = v.dock.rect;
        const docked = d.w > 0 and d.h > 0;
        var floor = if (bottom.h > 0) bottom.y else f.client.y + f.client.h;
        var right = f.client.x + f.client.w;
        if (docked and v.dock.below) floor = @min(floor, d.y - v.bottom_line);
        if (docked and !v.dock.below and v.dock.position == .right) right = @min(right, d.x);
        const w = @min(@round(440 * s), @max(0, right - f.client.x - 2 * margin));
        const base = floor - margin;
        const y = @max(f.client.y, base - n.card_h);
        const rect: zui.DrawList.Rect = .{ .x = right - margin - w, .y = y, .w = w, .h = @max(0, base - y) };
        try f.pushLayer(.popup);
        defer f.popLayer() catch {};
        if (n.card_h > 0) {
            const card: zui.DrawList.Rect = .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = n.card_h };
            // Nothing beneath takes a press on it.
            _ = try f.interact(f.id(@src(), 0), card, .{ .block = true });
            try f.draw(.{ .shadow = .{ .bounds = card, .color = .hexa(0x00000060), .blur = 12 * s, .radius = .all(f.theme.radii.md * s) } });
        }
        const show_output: []const zui.Action = &.{.{ .name = "output", .label = "Show Output" }};
        const use: []const zui.Action = &.{ .{ .name = "use", .label = "Use" }, .{ .name = "not_now", .label = "Not Now" } };
        const retry: []const zui.Action = &.{.{ .name = "retry", .label = "Try Again" }};
        const disk: []const zui.Action = &.{ .{ .name = "reload", .label = "Reload" }, .{ .name = "compare", .label = "Compare" } };
        const r = try zui.widgets.infoBar(f, @src(), .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = f.client.h }, n.text(), &n.revealed, .{
            .severity = n.severity,
            .key = n.serial,
            .actions = if (n.output != null) show_output else if (n.use != null) use else if (n.retry) retry else if (n.disk != null) disk else &.{},
        });
        for (r.pressed) |k| {
            if (n.output) |channel| v.problems.showOutput(channel);
            // Use: for the app to write (#405).
            if (n.use) |u| if (k == 0) {
                v.use_chosen = u;
            };
            if (n.retry) @import("view/download_bar.zig").retryFailed(v);
            const was = n.serial;
            if (n.disk) |serial| @import("view/disk_watch.zig").act(v, serial, k);
            // One it put in its place (a failure said) stays (#606 review).
            if (n.serial == was) n.revealed = false;
        }
        if (n.card_h != r.height) f.redrawIn(0); // placed by it next frame
        n.card_h = r.height;
        if (r.closed) f.focus(click_id);
    }

    /// How long an info notice stays (#274); warnings stay until closed.
    pub const notice_ms = 8000;

    pub fn say(v: *View, severity: zui.widgets.Severity, comptime fmt: []const u8, args: anytype) void {
        const n = &v.notice;
        // A download's failure (#599) shown with Try Again isn't replaced
        // by news: its Try Again would go with it.
        if (severity == .info and n.revealed and n.retry) {
            log.info(fmt, args);
            return;
        }
        var w: std.Io.Writer = .fixed(&n.buf);
        w.print(fmt, args) catch {}; // cut short: what fits
        var len = w.buffered().len;
        // Not in the middle of a character.
        while (len > 0 and !std.unicode.utf8ValidateSlice(n.buf[0..len])) len -= 1;
        n.len = len;
        n.severity = severity;
        n.revealed = true;
        n.serial +%= 1;
        n.about_save = false;
        n.since_ms = null;
        n.output = null;
        n.use = null;
        n.retry = false;
        n.disk = null;
    }

    /// `toggle_terminal` (#93): the dock shown and given the keys, a
    /// terminal opened if none is; again, hidden and the keys back.
    pub fn toggleTerminal(v: *View) Editor.Error!void {
        try @import("view/places.zig").toggle(v, .terminal);
    }

    /// `new_terminal` (#93): another terminal in the dock.
    pub fn newTerminal(v: *View) Editor.Error!void {
        v.terminals.openNew();
        dock.sync(v);
    }

    /// `split_terminal` (#585): another terminal beside the shown one.
    pub fn splitTerminal(v: *View) Editor.Error!void {
        v.terminals.openSplit();
        dock.sync(v);
    }

    /// `focus_next_terminal_split` (#585).
    pub fn focusNextTerminalSplit(v: *View) Editor.Error!void {
        if (v.terminals.stepSplit(false)) v.terminals.focus_grid = true;
    }

    /// `focus_previous_terminal_split` (#585).
    pub fn focusPreviousTerminalSplit(v: *View) Editor.Error!void {
        if (v.terminals.stepSplit(true)) v.terminals.focus_grid = true;
    }

    /// `new_terminal_with_profile` (#311): the profiles in the palette;
    /// the one picked opens in a new terminal.
    pub fn newTerminalWithProfile(v: *View) Editor.Error!void {
        if (v.terminals.profiles.len == 0) {
            v.say(.info, "No terminal profiles: set terminal.profiles in config.json (none of /etc/shells' shells were found).", .{});
            return;
        }
        v.openPalette(.profiles) catch return error.OutOfMemory;
    }

    pub fn toggleProblems(v: *View) Editor.Error!void {
        dock.toggle(v, .problems);
    }

    /// The grammars that can't be used (#361, #362): one that crashed
    /// swala last time (its crash flag), or that its probe refused or
    /// that crashed it. Each reported in Output's `crash_channel` (its
    /// language, why, its library) and said in a warning with Show
    /// Output; once per language while swala runs. Cheap to call each
    /// frame: a probe happens when a file first wants its grammar.
    pub fn reportCrashes(v: *View, set: *@import("syntax/highlight.zig").Set) void {
        const languages = @import("syntax/languages.zig");
        var first: ?*const languages.Language = null;
        var first_flag = false;
        var n: usize = 0;
        for ([2][]const *const languages.Language{ &languages.all, languages.plugins }) |list| for (list) |l| {
            if (v.crashes_said.contains(l.names[0])) continue;
            var buf: [1024]u8 = undefined;
            var why_buf: [64]u8 = undefined;
            const lib = if (l.library) |b| b.path else "built in";
            const flagged = set.flags != null and set.isCrashed(l);
            const probed: ?@import("syntax/probe.zig").Verdict = if (l.library) |b| b.probed else null;
            const text = if (flagged)
                clipped(&buf, "{s}: its grammar crashed swala last time; colored by a lexer until Reload Plugins tries it again (its flag: {s}/crashed-{s}-*). Its library: {s}.\n", .{ l.names[0], set.flags.?.path, l.names[0], lib })
            else if (probed) |pv| switch (pv) {
                .works => continue,
                .refused => |why| clipped(&buf, "{s}: {s}: {s}; colored by a lexer, never loaded into swala.\n", .{ l.names[0], lib, why }),
                .crashed => |sig| clipped(&buf, "{s}: {s}: {s}; colored by a lexer, never loaded into swala.\n", .{ l.names[0], lib, std.fmt.bufPrint(&why_buf, "it crashed its probe (signal {d})", .{sig}) catch "it crashed its probe" }),
                .timed_out => clipped(&buf, "{s}: {s}: its probe didn't finish in time; colored by a lexer, never loaded into swala.\n", .{ l.names[0], lib }),
            } else continue;
            // Out of memory: said again next frame, harmless.
            const key = v.editor.gpa.dupe(u8, l.names[0]) catch continue;
            v.crashes_said.put(v.editor.gpa, key, {}) catch {
                v.editor.gpa.free(key);
                continue;
            };
            if (first == null) {
                first = l;
                first_flag = flagged;
            }
            n += 1;
            if (v.output) |o| o.append(crash_channel, text);
        };
        const l = first orelse return;
        const name = l.names[0];
        if (n > 1)
            v.say(.warning, "{d} grammars can't be used, {s}'s among them, so their files are colored without them.", .{ n, name })
        else if (first_flag)
            v.say(.warning, "{s}'s grammar crashed swala last time, so its files are colored without it. Reload Plugins tries it again.", .{name})
        else switch (l.library.?.probed.?) {
            .crashed => v.say(.warning, "{s}'s grammar crashed its check, so its files are colored without it.", .{name}),
            .timed_out => v.say(.warning, "{s}'s grammar didn't finish its check in time, so its files are colored without it.", .{name}),
            else => v.say(.warning, "{s}'s grammar didn't pass its check, so its files are colored without it.", .{name}),
        }
        v.notice.output = crash_channel;
    }

    /// `fmt` into `buf`; too long, cut at a character's edge and ended
    /// "…\n" (#379 review: a long reason was left out whole).
    fn clipped(buf: *[1024]u8, comptime fmt: []const u8, args: anytype) []const u8 {
        var w: std.Io.Writer = .fixed(buf);
        w.print(fmt, args) catch {
            const tail = "…\n";
            var n = buf.len - tail.len;
            while (n > 0 and buf[n] & 0xC0 == 0x80) n -= 1;
            @memcpy(buf[n..][0..tail.len], tail);
            return buf[0 .. n + tail.len];
        };
        return w.buffered();
    }

    /// Output's channel for grammar crashes (#361).
    pub const crash_channel = "Grammars";

    /// `toggle_output` (#361): the panel on Output, or closed when it is.
    pub fn toggleOutput(v: *View) Editor.Error!void {
        dock.toggle(v, .output);
    }

    /// Asks for the settings window: the app opens it (or keeps the one
    /// open) once the frame is built.
    pub fn openSettings(v: *View) Editor.Error!void {
        v.settings_asked = true;
        if (!v.settings_window) v.showSettings();
    }

    /// The settings at Keyboard Shortcuts (#583).
    pub fn openKeyboardShortcuts(v: *View) Editor.Error!void {
        v.shortcuts_wanted = true;
        try v.openSettings();
    }

    pub fn deinit(v: *View) void {
        for (v.window_waits.items) |w| {
            w.env.deinit();
            w.arena.deinit();
            v.editor.gpa.destroy(w);
        }
        v.window_waits.deinit(v.editor.gpa);
        v.breakpoints.deinit();
        @import("view/debugging.zig").deinit(v);
        if (v.runs) |s| {
            s.deinit(v.editor.gpa);
            v.editor.gpa.destroy(s);
        }
        if (v.blame) |s| {
            s.deinit(v.editor.gpa);
            v.editor.gpa.destroy(s);
        }
        if (v.line_history) |s| {
            s.deinit();
            v.editor.gpa.destroy(s);
        }
        if (v.file_history) |s| {
            s.deinit(v.editor.gpa);
            v.editor.gpa.destroy(s);
        }
        @import("view/composer.zig").deinit(v);
        @import("view/piping.zig").deinit(v);
        v.code_colors.deinit(v.editor.gpa);
        v.plugins_state.deinit(v.editor.gpa);
        {
            var it = v.crashes_said.keyIterator();
            while (it.next()) |k| v.editor.gpa.free(k.*);
            v.crashes_said.deinit(v.editor.gpa);
        }
        v.backups.deinit(v.editor.gpa);
        if (v.about_arena) |*a| a.deinit();
        if (v.notes) |*n| n.deinit();
        if (v.formatting) |r| if (r.job) |j| j.deinit();
        v.linting.deinit(v.editor.gpa);
        v.server_download.deinit();
        v.contrast_cache.deinit(v.editor.gpa);
        v.keymap.deinit();
        v.find_bar.deinit(v.editor.gpa);
        v.problems.out_filter.deinit(v.editor.gpa);
        v.problems.console_filter.deinit(v.editor.gpa);
        v.palette_query.deinit(v.editor.gpa);
        v.rename_text.deinit(v.editor.gpa);
        v.theme_pick.deinit();
        v.font_pick.deinit();
        if (v.files_arena) |*a| a.deinit();
        if (v.watch_arena) |*a| a.deinit();
        v.explorer.deinit(v.editor.gpa);
        v.git_marks.deinit();
        v.conflicts.deinit(v.editor.gpa);
        v.vim.deinit();
        v.diff_view.deinit(v.editor.gpa);
        v.md_preview.deinit();
        v.rebase_list.deinit();
        v.rebasing.deinit();
        v.suggestion.deinit(v.editor.gpa);
        v.completion.deinit(v.editor.gpa);
        v.plugin_panels.deinit();
        v.terminals.deinit(null);
        v.review.deinit();
        @import("view/groups.zig").deinit(v);
        v.tabs.deinit(v.editor.gpa);
        v.fetcher.deinit();
        v.stashes.deinit(v.editor.gpa);
        v.committing.deinit(v.editor.gpa);
        v.sequencing.deinit();
        v.worktrees.deinit(v.editor.gpa);
        @import("view/snippeting.zig").dropPending(v);
        v.ts_version.deinit(v.editor.gpa);
        v.scm.deinit();
        v.file_menu.deinit(v.editor.gpa);
        v.drop.deinit(v.editor.gpa);
        if (v.scm_ask) |*a| a.deinit(v.editor.gpa);
        v.branches.deinit(v.editor.gpa);
        v.remotes.deinit(v.editor.gpa);
        v.trust.deinit(v.editor.gpa);
        v.mru.deinit(v.editor.gpa);
        for (v.closed.items) |p| v.editor.gpa.free(p);
        v.closed.deinit(v.editor.gpa);
        if (v.project_root) |r| v.editor.gpa.free(r);
        if (v.closing_folder) |p| v.editor.gpa.free(p);
        v.save_all_next.deinit(v.editor.gpa);
        v.project.deinit(v.editor.gpa);
        v.prompt.deinit(v.editor.gpa);
    }

    pub fn build(v: *View, f: *zui.Ui.Frame) !void {
        defer @import("view/image_view.zig").afterBuild(v, f);
        if (v.video_fullscreen and try @import("view/image_view.zig").buildFullscreen(v, f)) return;
        // The file shown may have changed by any path (a tab closed, a
        // link followed): the preview only for its own file (#394).
        v.syncPreview();
        try @import("view/breakpoints.zig").syncAll(v);
        try @import("view/debugging.zig").poll(v, f);
        @import("view/runnables.zig").poll(v);
        @import("view/test_runs.zig").poll(v);
        try @import("view/tasks.zig").poll(v);
        try @import("view/composer.zig").poll(v, f);
        try @import("view/dropping.zig").pending(v, f);
        @import("view/fetching.zig").poll(v, f);
        @import("view/stashes.zig").poll(v);
        @import("view/rebasing.zig").poll(v);
        try @import("view/committing.zig").poll(v);
        @import("view/sequencing.zig").poll(v);
        // The window's zoom (#191): this frame at the last one's, the
        // next at a new one.
        const want = @as(f32, @floatFromInt(v.window_zoom)) / 100;
        if (f.zoom != want) f.setZoom(want);
        const s = f.scale;
        const size = v.textSize() * s;
        // One line height from the primary font (not lineMetricsFor): line
        // positions stay arithmetic; a taller fallback glyph (emoji, CJK)
        // may reach into the next line, as in other code editors.
        const m = zui.text.lineMetrics(v.faces[0].font, size);
        // `line_height` (#502): the extra split above and below the text.
        const line_h = @ceil(m.height * v.options.line_height);
        const lead = @round((line_h - @ceil(m.height)) / 2);
        const digit = zui.text.width(v.faces, "0", size);
        const pad = @round(4 * s);

        // Keys and typed text first: they may change the line count, and
        // with it the gutter.
        const metrics: Metrics = .{ .s = s, .size = size, .m = m, .line_h = line_h, .digit = digit, .pad = pad, .lead = lead };
        // The text's click region. A press on it is taken here, in order
        // with keys and text (a click then typing types at the click), and
        // placed with last frame's geometry: what was drawn under the
        // pointer, even if a wheel in this frame scrolled since.
        // In the active editor group's scope (#188): a group the frame's
        // events go to is made active first.
        groups.follow(v, f);
        const click_id = groups.idOf(v, v.group);
        if (v.group_focus) {
            v.group_focus = false;
            f.focus(click_id);
        }
        // A formatter's or linter's end, before the notice is drawn: what
        // it says shows in the frame its wake brought.
        try @import("view/formatting.zig").poll(v);
        try @import("view/piping.zig").poll(v);
        try @import("view/linting.zig").poll(v);
        // The bars across the top of the text (trust, suggestions).
        var notice_h: f32 = 0;
        // The window less zui's title bar, which it draws over the top
        // where the desktop draws none (GNOME).
        // The menu bar along the top, then the rest.
        // Below it, the explorer on the left when shown (a divider to
        // resize it), the tabs and the text on the right.
        const menu_h = if (!v.title_row_shown) 0 else @import("view/title_row.zig").height(v, f);
        const menu_rect: zui.DrawList.Rect = .{ .x = f.client.x, .y = f.client.y, .w = f.client.w, .h = menu_h };
        // The status bar along the bottom (#139), the window's width.
        const status_h = if (!v.status_bar_shown or !v.options.chrome.status_bar) 0 else @min(@max(0, f.client.h - menu_h), @import("view/status_bar.zig").height(f));
        const status_rect: zui.DrawList.Rect = .{ .x = f.client.x, .y = f.client.y + f.client.h - status_h, .w = f.client.w, .h = status_h };
        var main: zui.DrawList.Rect = .{ .x = f.client.x, .y = f.client.y + menu_h, .w = f.client.w, .h = @max(0, f.client.h - menu_h - status_h) };
        // The activity bar down the left edge (#164).
        const bar_w = if (!v.activity_bar_shown or !v.options.chrome.activity_bar) 0 else @min(main.w, @import("view/activity_bar.zig").width(f));
        const bar_rect: zui.DrawList.Rect = .{ .x = main.x, .y = main.y, .w = bar_w, .h = main.h };
        main.x += bar_w;
        main.w -= bar_w;
        // A view that showed itself wins its side bar (#497).
        places.sync(v);
        // The secondary side bar right of the editor (#496), a fraction of
        // the window less the activity bar: the side bar doesn't move it.
        var second: ?zui.DrawList.Rect = null;
        if (v.secondary.shown) {
            var keep: f32 = if (std.math.isNan(v.secondary.width)) 0.78 else 1 - v.secondary.width;
            const parts = try zui.widgets.split(f, @src(), main, .row, &keep, .{ .min_a = 200, .min_b = 160, .label = "Resize Secondary Side Bar" });
            if (!std.math.isNan(v.secondary.width) or @abs(keep - 0.78) > 1e-4) v.secondary.width = 1 - keep;
            main = parts[0];
            second = parts[1];
        } else v.secondary.close_id = .none;
        var side: ?zui.DrawList.Rect = null;
        if (places.inPlace(v, .primary)) |id| {
            // One side bar: its width the explorer's, whichever shows.
            const parts = try zui.widgets.split(f, @src(), main, .row, &v.explorer.fraction, .{ .min_a = 120, .min_b = 200, .label = places.titleOf(id) });
            side = parts[0];
            main = parts[1];
        }
        // The panel beside the editor (#495), before its tab row is laid.
        main = try v.layoutSide(f, main);
        const tabs_h = tabs.height(v, f);
        var area: zui.DrawList.Rect = .{ .x = main.x, .y = main.y + tabs_h, .w = main.w, .h = @max(0, main.h - tabs_h) };
        defer v.frames_built +|= 1;
        // Not in the first frame: screen readers hear what changes after
        // it (zui's AT-SPI bridge sends no events for the first).
        if (v.notice.len > 0 and v.frames_built == 0) f.redrawIn(50);
        // A notice (`say`, #274) as a card in the bottom right corner,
        // over the text, above the status bar; before the events: Escape
        // or a click on its close button is its, not the text's.
        if (v.notice.len > 0 and v.frames_built > 0) try v.buildNotice(f, status_rect, click_id);
        notice_h += try trust_bar.build(v, f, .{ .x = area.x, .y = area.y + notice_h, .w = area.w, .h = @max(0, area.h - notice_h) });
        notice_h += try @import("view/suggest_bar.zig").build(v, f, .{ .x = area.x, .y = area.y + notice_h, .w = area.w, .h = @max(0, area.h - notice_h) });
        notice_h += try @import("view/download_bar.zig").build(v, f, .{ .x = area.x, .y = area.y + notice_h, .w = area.w, .h = @max(0, area.h - notice_h) });
        var moved = try v.takeEvents(f, click_id);
        // A side view shown by a key this frame (#488: Ctrl+Shift+F, then
        // typing in the same frame): its part of the window now, as the
        // split will give it next frame, so what's typed lands in it.
        if (second == null and v.secondary.shown) {
            // The secondary side bar too (#497).
            const share = if (std.math.isNan(v.secondary.width)) 0.22 else v.secondary.width;
            const w_second = @max(0, @min(main.w - 200 * f.scale, @max(160 * f.scale, @round(main.w * share))));
            second = .{ .x = main.x + main.w - w_second, .y = main.y, .w = w_second, .h = main.h };
            main.w -= w_second;
            area = .{ .x = main.x, .y = main.y + tabs_h, .w = main.w, .h = @max(0, main.h - tabs_h) };
            f.redrawIn(0);
        }
        if (side == null and places.inPlace(v, .primary) != null) {
            const share = if (std.math.isNan(v.explorer.fraction)) 0.22 else v.explorer.fraction;
            const w_side = @max(0, @min(main.w - 200 * f.scale, @max(120 * f.scale, @round(main.w * share))));
            side = .{ .x = main.x, .y = main.y, .w = w_side, .h = main.h };
            main.x += w_side;
            main.w -= w_side;
            area = .{ .x = main.x, .y = main.y + tabs_h, .w = main.w, .h = @max(0, main.h - tabs_h) };
            f.redrawIn(0);
        }
        // Set again if this frame builds the diff's rows (F6, #489 review).
        v.diff_view.listed = false;
        if (try v.buildChrome(f, menu_rect, area, notice_h, click_id)) moved = true;
        // The explorer under the folder's name: what's open (#164).
        if (side) |sr| {
            var scope: @import("region.zig").Scope = undefined;
            scope.begin(f, v.regions.get(.side_bar));
            defer scope.end(f);
            const head = @min(sr.h, zui.widgets.controlHeight(f));
            const inset = 12 * f.scale;
            // The whole bar in a theme's own background: the views
            // below may draw none.
            if (v.regions.get(.side_bar).background) |bg| try f.draw(.{ .rect = .{ .bounds = sr, .color = bg } });
            try f.draw(.{ .rect = .{ .bounds = .{ .x = sr.x, .y = sr.y, .w = sr.w, .h = head }, .color = f.theme.colors.surface } });
            if (places.inPlace(v, .primary)) |id| {
                const end_w = try headerEnd(v, f, @src(), .{ .x = sr.x, .y = sr.y, .w = sr.w, .h = head }, id);
                const heading = if (id == .explorer) std.fs.path.basename(v.project.root) else places.titleOf(id);
                if (sr.w > 2 * inset + end_w) try zui.widgets.label(f, .{ .x = sr.x + inset, .y = sr.y, .w = sr.w - 2 * inset - end_w, .h = head }, heading, .{ .color = f.theme.colors.text_muted });
            }
            side = .{ .x = sr.x, .y = sr.y + head, .w = sr.w, .h = sr.h - head };
        }
        const second_body = if (second) |sr| try buildSecondary(v, f, sr) else null;
        // The window's focus back: the repository and the files may have
        // changed.
        if (f.focused and !v.was_focused) {
            v.scm.stale = true;
            // Review's staged marks are the index's: read again too.
            v.review.stale = true;
            v.diff_view.staged = null;
            v.git_marks.stale();
            @import("view/blaming.zig").stale(v);
            try v.explorer.refresh(v.editor.gpa, if (v.project.background) |bg| bg.io else null, v.project.root);
            // Files come or gone outside swala, told to the servers (#262).
            try @import("view/lsp_info.zig").focusBack(v);
        }
        // Open files changed on disk (#567).
        try @import("view/disk_watch.zig").frame(v, f, f.focused and !v.was_focused);
        // The shown file's blame (#575).
        try @import("view/blaming.zig").frame(v, f);
        // Files saving by themselves (#637), before `was_focused` moves.
        try @import("view/auto_save.zig").frame(v, f);
        // Away: the files as they are, for the focus back to compare.
        if (!f.focused and v.was_focused) try @import("view/lsp_info.zig").focusLost(v);
        v.was_focused = f.focused;
        // The file shown against HEAD (#23), off the frame thread.
        if (v.project.background) |bg| if (v.document) |d| if (!d.isUntitled()) {
            v.git_marks.own(v.openingSerial());
            v.git_marks.poll(v.editor.gpa, bg.io, d.path, d.eol == .crlf, &v.editor.buffer.text, v.editor.buffer.changes, bg.wake);
        };
        // The file shown, revealed in the explorer when it changes (#147).
        if (v.explorer.shown) if (v.document) |d| if (!d.isUntitled() and !std.mem.eql(u8, d.path, v.explorer.revealed.items)) {
            v.explorer.revealed.clearRetainingCapacity();
            try v.explorer.revealed.appendSlice(v.editor.gpa, d.path);
            try v.explorer.reveal(v.editor.gpa, d.path);
        };
        v.plugins_area = null;
        var side_scope: @import("region.zig").Scope = undefined;
        side_scope.begin(f, v.regions.get(.side_bar));
        errdefer side_scope.end(f);
        // Git's status read whichever side view shows (#504): the
        // activity bar's count and the branch from the folder's opening.
        if (v.project.background) |bg| if (v.hasProject() and (v.scm_on_open or v.scm.shown)) v.scm.poll(v.editor.gpa, bg.io, v.project.root, bg.wake);
        // An agent's search runs with Search hidden (#488): its results
        // taken in all the same.
        if (!v.project.open) try v.project.poll(v.editor.gpa);
        if (side) |r| if (places.inPlace(v, .primary)) |id| {
            if (try buildSideView(v, f, id, r)) moved = true;
        };
        try places.buildMenu(v, f);
        if (second_body) |r| if (places.inPlace(v, .secondary)) |id| {
            var scope: @import("region.zig").Scope = undefined;
            scope.begin(f, @import("region.zig").secondaryOf(v.regions));
            defer scope.end(f);
            if (try buildSideView(v, f, id, r)) moved = true;
        };
        places.noteKeys(v, f, side, second);
        side_scope.end(f);
        v.settings_area = null;
        v.plugin_tab_area = null;
        // The editor groups side by side (#188): the others first, as
        // they were; then the active one, its id taken now (a key may
        // have changed which it is).
        // Rows in columns (#609): the cells buildChrome laid the strips in.
        // Again now the dock is laid out (#609 review): rows share what's
        // above it. Strips laid out before it moved: drawn again next frame.
        {
            const cs = try groups.cells(v, f, area, v.strip_h);
            const same = cs.len == v.cells_len and for (cs, v.cells[0..cs.len]) |a, b| {
                if (!std.meta.eql(a, b)) break false;
            } else true;
            if (!same) f.redrawIn(0);
            @memcpy(v.cells[0..cs.len], cs);
            v.cells_len = cs.len;
        }
        const cells = v.cells[0..v.cells_len];
        const line_w = @max(1, @round(f.scale));
        for (cells, 0..) |cell, k| {
            if (cell.top and cell.body.x > area.x) try @import("divider.zig").vertical(f, cell.body.x - line_w, area.y, area.h);
            if (!cell.top) try @import("divider.zig").horizontal(f, cell.strip.x, cell.strip.y - line_w, cell.strip.w);
            if (k == v.group) continue;
            const was = v.group;
            groups.activate(v, k);
            defer groups.activate(v, was);
            v.upper_cell = !cell.last;
            defer v.upper_cell = false;
            try v.drawOther(f, metrics, cell.body, if (cell.top) notice_h else 0, k);
        }
        if (v.group_wanted) |k| {
            v.group_wanted = null;
            groups.focus(v, k);
            f.redrawIn(0);
        }
        const here_cell = cells[@min(v.group, cells.len - 1)];
        const here = here_cell.body;
        v.upper_cell = !here_cell.last;
        defer v.upper_cell = false;
        // The bars over the editor sit over the top row only.
        const notice_h_active = if (here_cell.top) notice_h else 0;
        const here_id = groups.idOf(v, v.group);
        try f.pushId(groups.scopeOf(v, v.group));
        if (v.welcome_shown) {
            const page = v.pageRect(here, notice_h_active);
            if (try welcome.build(f, page, &v.keymap, &v.recent, v.canStartWindows())) |c| try v.followWelcome(f, c);
        } else if (v.about_shown) {
            const page = v.pageRect(here, notice_h_active);
            try v.buildAbout(f, page);
        } else if (v.settings_shown) {
            // The app draws the rows there, after the view (main.zig).
            v.settings_area = v.pageRect(here, notice_h_active);
        } else if (v.plugin_tab_shown) {
            // A plugin's details (#348): the app's too.
            v.plugin_tab_area = v.pageRect(here, notice_h_active);
        } else if (v.review.shown) {
            const page = v.pageRect(here, notice_h_active);
            // Filled, as the text is: only what changed is drawn again.
            try f.draw(.{ .rect = .{ .bounds = page, .color = f.theme.colors.background } });
            const first = f.semantics.nodes.items.len;
            const went = try @import("view/review.zig").build(v, f, metrics, page);
            // Whether the page held the keys: one of its nodes focused.
            v.review.held_focus = for (f.semantics.nodes.items[first..]) |n| {
                if (n.state.focused) break true;
            } else false;
            if (went) |go| {
                // Enter on a row: its file at that line, the keys there.
                if (try v.openFile(go.path)) {
                    const at = v.lines.start(@min(go.line, v.lines.count() -| 1));
                    try v.run(.{ .select = .{ .tail = at, .head = at } });
                    moved = true;
                }
                f.focus(here_id);
                f.redrawIn(0);
            } else if (!v.review.shown) f.focus(here_id);
        } else if (tabs.emptyShown(v) and !v.diff_view.shown) {
            const page = v.pageRect(here, notice_h_active);
            if (try @import("view/empty_page.zig").build(f, page, &v.keymap)) |a| {
                v.menu_action = a;
                f.redrawIn(0);
            }
        } else if (@import("view/image_view.zig").shown(v) and !v.diff_view.shown) {
            try @import("view/image_view.zig").build(v, f, v.pageRect(here, notice_h_active), here_id);
        } else if (@import("view/binary_page.zig").shown(v) and !v.diff_view.shown) {
            const page = v.pageRect(here, notice_h_active);
            try @import("view/binary_page.zig").build(v, f, page);
        } else if (v.md_preview_shown and !v.diff_view.shown) {
            const page = v.pageRect(here, notice_h_active);
            if (try @import("view/markdown_preview.zig").build(v, f, page)) |a| try v.followPreview(f, a);
        } else if (@import("view/rebase_list.zig").shown(v)) {
            try @import("view/rebase_list.zig").build(v, f, v.pageRect(here, notice_h_active), here_id);
        } else if (@import("view/notebook_view.zig").shown(v) and !v.diff_view.shown) {
            try @import("view/notebook_view.zig").build(v, f, v.pageRect(here, notice_h_active));
        } else if (v.diff_view.shown) {
            const page = v.pageRect(here, notice_h_active);
            try f.draw(.{ .rect = .{ .bounds = page, .color = f.theme.colors.background } });
            if (try @import("view/diff_view.zig").build(v, f, metrics, page)) |line| {
                // Enter on a row: that line in the text, the keys there.
                const at = v.lines.start(@min(line, v.lines.count() -| 1));
                try v.run(.{ .select = .{ .tail = at, .head = at } });
                v.reveal_editor = v.editor; // in view (#489)
                f.focus(here_id);
                f.redrawIn(0);
            } else if (!v.diff_view.shown) f.focus(here_id);
        } else try v.drawText(f, metrics, here, notice_h_active, here_id, moved);
        if (v.focus_text_now) {
            v.focus_text_now = false;
            v.focus_text = false;
            f.focus(here_id);
        }
        if (v.focus_text) {
            v.focus_text = false;
            // Unless something took the keys since: none built this
            // frame holds them (the review page's are gone).
            const taken = for (f.semantics.nodes.items) |n| {
                if (n.state.focused) break true;
            } else false;
            if (!taken) f.focus(here_id);
        }
        f.popId();
        v.upper_cell = false;
        try @import("view/dropping.zig").targets(v, f, cells);
        // After the text: it comes first in the Tab order.
        if (try regionBuild(v, f, .status_bar, @import("view/status_bar.zig").build, status_rect)) |a| {
            v.menu_action = a;
            f.redrawIn(0);
        }
        if (try regionBuild(v, f, .activity_bar, @import("view/activity_bar.zig").build, bar_rect)) |a| {
            v.menu_action = a;
            f.redrawIn(0);
        }
        // What commands said (zoom, selections), over everything, once,
        // above the status bar (#112): zui puts them in `content`'s
        // bottom right corner.
        {
            const whole = f.client;
            defer f.client = whole;
            f.client.h = @max(0, f.client.h - status_h);
            _ = try zui.widgets.toasts(f, @src(), &v.toasts);
        }
        // A menu shown, or the keys on the menu bar's titles (F10): the
        // menus have them, and the text keeps what it had.
        const nodes = f.semantics.nodes.items;
        const focused = if (f.input) |in| in.focused else .none;
        v.menu_up = for (nodes) |n| {
            if (n.role == .menu) break true;
            if (focused != .none and n.id == focused) if (n.parent) |p| if (nodes[p].role == .menubar) break true;
        } else false;
        if (!v.menu_up) v.text_keys = focused == click_id or focused == .none;
        // The keys the text's with nothing focused: focused, so Tab stays
        // its own and doesn't move to the title row's buttons (#533).
        if (!v.menu_up and focused == .none) f.focus(groups.idOf(v, v.group));
        try @import("hot_exit.zig").tick(v, f);
        @import("session.zig").sync(v);
    }

    /// Runs what the Welcome page was asked: an action as the menu's
    /// do (next frame), or a recent folder or file opened; one that
    /// can't be is taken off the list.
    fn followWelcome(v: *View, f: *zui.Ui.Frame, c: welcome.Choice) !void {
        switch (c) {
            .action => |a| {
                v.menu_action = a;
                f.redrawIn(0);
            },
            .website => _ = f.openUri(welcome.website) catch |e| v.say(.warning, "The website didn't open: {t}.", .{e}),
            .recent_window => |i| {
                const path = try f.arena.dupe(u8, v.recent.items()[i].path());
                if (try v.newWindowFor(path)) |why| input.sayNoWindow(v, why);
            },
            .recent => |i| {
                const e = v.recent.items()[i];
                const path = try f.arena.dupe(u8, e.path());
                // Gone since: taken off, said once (not logged as well).
                std.Io.Dir.cwd().access((v.recent_store orelse return).io, path, .{}) catch {
                    v.forgetRecent(path);
                    return;
                };
                switch (e.kind) {
                    .folder => try v.switchFolder(f, path),
                    .file => if (!try v.openFile(path)) v.forgetRecent(path),
                }
            },
        }
    }

    fn forgetRecent(v: *View, path: []const u8) void {
        v.recent.remove(path);
        if (v.recent_store) |st| v.recent.save(st.io, st.dir);
        v.say(.warning, "{s} isn't there any more.", .{std.fs.path.basename(path)});
    }

    /// The gutter's markers; per marker, the range it selects when
    /// clicked, or the change against HEAD it tells of (#23).
    pub const Markers = struct {
        markers: []const zui.widgets.GutterMarker = &.{},
        ranges: []const [2]usize = &.{},
        hunks: []const ?u32 = &.{},
        /// The light bulb's marker (#261), if one shows.
        bulb: ?usize = null,
        /// Each marker's breakpoint line (#324), if it's a breakpoint.
        bps: []const ?u32 = &.{},
    };

    /// One option set by name, as `set_option` does from a command or a
    /// key: `window_zoom` moves the window there even when it is already
    /// the option's value (a reload through `setOptions` leaves it be).
    pub fn setOption(v: *View, name: []const u8, value: std.json.Value) (config.Options.SetError || error{OutOfMemory})!void {
        var opts = v.options;
        try opts.set(name, value);
        try v.setOptions(opts);
        if (std.mem.eql(u8, name, "window_zoom")) v.window_zoom = opts.window_zoom;
    }

    /// Uses `o` from the next frame.
    pub fn setOptions(v: *View, o: config.Options) error{OutOfMemory}!void {
        const tab_changed = o.tab_width != lines.tabWidth();
        if (o.window_zoom != v.options.window_zoom) v.window_zoom = o.window_zoom;
        v.options = o;
        v.terminals.line_height = o.terminal_line_height orelse o.line_height;
        lines.setTabWidth(o.tab_width);
        // Columns of tabbed lines moved: measure again (as `init`).
        const text = &v.editor.buffer.text;
        if (!tab_changed) return;
        // Columns remembered with the old width.
        v.caret_column = null;
        v.marks_len = 0;
        v.marks_next = 0;
        if (text.len() <= measured) v.widest = try lines.widest(v.editor.gpa, text);
    }

    /// Runs `cmd` as the local user. An undo or redo over text someone
    /// else changed since is dropped (and logged).
    /// `run`, for callers outside the view (the command registry).
    /// Opens a project search match: in this file, or through
    /// `open_file`; selects it. False when it couldn't be opened.
    pub fn openMatch(v: *View, c: ProjectPanel.Choice) !bool {
        const root = v.project.root;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = if (std.mem.eql(u8, root, ".")) c.path else std.fmt.bufPrint(&buf, "{s}/{s}", .{ root, c.path }) catch return false;
        const d = v.document;
        const here = if (v.files) |fs|
            (if (fs.find(path)) |o| d == &o.doc else false)
        else if (d) |doc|
            (if (@import("project_panel.zig").relative(root, doc.path)) |rel| std.mem.eql(u8, rel, c.path) else false)
        else
            false;
        if (!here and !try v.openFile(path)) return false;
        // Found in an open file's text (#488): through its edits since.
        // ponytail: a file found on disk is taken at the offsets found,
        // and so is one closed and opened again since (another opening);
        // a search again fixes them.
        var start = c.start;
        var end = c.end;
        if (c.version == .buffer and c.serial == v.openingSerial()) {
            const b = &v.editor.buffer;
            if (c.version.buffer <= b.log.items.len) {
                start = b.follow(start, .right, c.version.buffer);
                end = @max(start, b.follow(end, .left, c.version.buffer));
            }
        }
        try v.runLocal(.{ .select = .{ .tail = start, .head = end } });
        return true;
    }

    /// Selects `start`..`end` in the file at `path`: the one shown
    /// (`here`), else opened through `open_file`. False when it
    /// couldn't be opened.
    /// Opens the file at `path` in the window (the settings window's
    /// "Open config.json"); false when it couldn't be.
    pub fn openPath(v: *View, path: []const u8) !bool {
        return v.openAt(path, false, 0, 0);
    }

    pub fn openAt(v: *View, path: []const u8, here: bool, start: usize, end: usize) !bool {
        if (!here and !try v.openFile(path)) return false;
        try v.runLocal(.{ .select = .{ .tail = start, .head = end } });
        return true;
    }

    /// Shows the file at `path`, opened if it isn't (its selections
    /// kept if it is); false when it couldn't be.
    pub fn openFile(v: *View, path: []const u8) !bool {
        if (v.files) |fs| {
            const o = fs.open(path) catch |e| {
                log.warn("{f}: not opened: {t}", .{ std.unicode.fmtUtf8(path), e });
                return false;
            };
            try v.showOpen(o);
        } else {
            // No tabs without `files`: an untitled text left would
            // be out of reach, its changes lost.
            if (v.document) |doc| if (doc.isUntitled() and doc.modified()) {
                var key_buf: [64]u8 = undefined;
                const key = v.keymap.shortcut(&key_buf, "save") orelse "save";
                v.say(.warning, "Save Untitled first ({s}): swala shows one file at a time, and Untitled has changes.", .{key});
                return false;
            };
            const o = v.open_file orelse return false;
            if (!o.call(o.ctx, path)) return false;
        }
        return true;
    }

    pub fn runLocal(v: *View, cmd: Editor.Command) Editor.Error!void {
        return v.run(cmd);
    }

    /// `runLocal`, saying what it did; a preview's texts in `arena`. A
    /// selection command's summary, or why it refused, shows as a toast
    /// (and the refusal is returned).
    pub fn runLocalSummary(v: *View, arena: std.mem.Allocator, cmd: Editor.Command) Editor.Error!Editor.Summary {
        v.trailing = null;
        const sum = v.editor.runSummary(arena, Buffer.local, cmd) catch |err| switch (err) {
            error.Conflict => {
                log.info("{t}: someone else changed that text since; skipped", .{cmd});
                return .{ .selections_before = 0, .selections = 0 };
            },
            else => |e| {
                if (Editor.refusal(e)) |why| {
                    _ = v.toasts.show(why, .{});
                }
                return e;
            },
        };
        if (Editor.summarizes(cmd)) {
            var buf: [128]u8 = undefined;
            _ = v.toasts.show(Editor.describe(sum, cmd, &buf), .{});
        }
        return sum;
    }

    pub fn run(v: *View, cmd: Editor.Command) Editor.Error!void {
        v.trailing = null;
        v.editor.run(Buffer.local, cmd) catch |err| switch (err) {
            error.Conflict => log.info("{t}: someone else changed that text since; skipped", .{cmd}),
            // A comment toggle's refusal (#557 review: no marker) or a
            // snippet's (#568 review: too large) said, not passed out of
            // the frame; others are their callers' (the find bar shows its
            // own).
            else => |e| {
                const toggles = cmd == .toggle_line_comment or cmd == .toggle_block_comment or cmd == .expand_snippet;
                const why = (if (toggles) Editor.refusal(e) else null) orelse return e;
                _ = v.toasts.show(why, .{});
            },
        };
    }

    /// Saves the document, if any. A failure is logged and leaves the
    /// text modified (the title says so).
    // ponytail: errors go to the log until swala has a status bar.
    /// Puts the selected text on the clipboard; with `cut`, deletes it
    /// (carets stay as they are). Nothing selected copies nothing.
    // ponytail: no selection copies nothing; editors often copy the line
    // then. Pasting puts all of the text at every cursor, not one line
    // per cursor.
    pub fn copy(v: *View, f: *zui.Ui.Frame, cut: bool) !void {
        const text = try v.editor.selectedText(Editor.Buffer.local, f.arena);
        if (text.len == 0) return;
        // A cut keeps the text unless other apps can paste it: copied
        // only within the window (before any input), it would be lost
        // to them.
        if (try f.copy(text) == .published and cut) try v.run(.{ .insert = .{ .text = "" } });
    }
};

test {
    _ = @import("view/tests/text_test.zig");
    _ = @import("view/tests/plugin_panel_test.zig");
    _ = @import("view/tests/terminal_test.zig");
    _ = @import("view/tests/terminal_split_test.zig");
    _ = @import("view/tests/context_menu_test.zig");
    _ = @import("view/tests/disk_watch_test.zig");
    _ = @import("view/terminal_panel.zig");
    _ = @import("view/plugin_panel.zig");
    _ = @import("view/status_bar.zig");
    _ = @import("view/tests/bidi_test.zig");
    _ = @import("view/tests/find_test.zig");
    _ = @import("view/tests/go_to_line_test.zig");
    _ = @import("view/tests/palette_prefix_test.zig");
    _ = @import("view/palette_prefix.zig");
    _ = @import("view/tests/piping_test.zig");
    _ = @import("commands/snapshot_test.zig");
    _ = @import("view/tests/commands_test.zig");
    _ = @import("view/tests/project_test.zig");
    _ = @import("view/tests/save_test.zig");
    _ = @import("view/tests/auto_save_test.zig");
    _ = @import("view/tests/code_lens_test.zig");
    _ = @import("view/tests/runnables_test.zig");
    _ = @import("view/tests/run_file_test.zig");
    _ = @import("view/tests/test_runs_test.zig");
    _ = @import("view/tests/tasks_test.zig");
    _ = @import("view/tests/blame_test.zig");
    _ = @import("view/tests/git_lens_test.zig");
    _ = @import("view/tests/decorations_test.zig");
    _ = @import("view/tests/breakpoints_test.zig");
    _ = @import("view/tests/debug_test.zig");
    _ = @import("view/tests/composer_test.zig");
    _ = @import("commands/composer.zig");
    _ = @import("view/tests/conflicts_test.zig");
    _ = @import("view/tests/lsp_test.zig");
    _ = @import("view/tests/lsp_actions_test.zig");
    _ = @import("view/tests/lsp_info_test.zig");
    _ = @import("view/tests/download_bar_test.zig");
    _ = @import("view/download_bar.zig");
    _ = @import("view/tests/formatting_test.zig");
    _ = @import("view/tests/linting_test.zig");
    _ = @import("view/tests/tabs_test.zig");
    _ = @import("view/tests/groups_drag_test.zig");
    _ = @import("view/tests/welcome_test.zig");
    _ = @import("view/tests/about_test.zig");
    _ = @import("view/tests/plugins_test.zig");
    _ = @import("view/tests/panels_test.zig");
    _ = @import("view/tests/dock_test.zig");
    _ = @import("view/tests/secondary_side_bar_test.zig");
    _ = @import("view/tests/panel_position_test.zig");
    _ = @import("view/tests/move_view_test.zig");
    _ = @import("view/tests/snippets_test.zig");
    _ = @import("view/tests/output_test.zig");
    _ = @import("view/tests/theme_pick_test.zig");
    _ = @import("view/tests/notices_test.zig");
    _ = @import("view/tests/session_test.zig");
    _ = @import("view/tests/hot_exit_test.zig");
    _ = @import("view/tests/zoom_test.zig");
    _ = @import("view/tests/window_zoom_test.zig");
    _ = @import("view/tests/git_marks_test.zig");
    _ = @import("view/tests/vim_test.zig");
    _ = @import("view/tests/review_test.zig");
    _ = @import("view/review.zig");
    _ = @import("view/tests/diff_view_test.zig");
    _ = @import("view/tests/markdown_preview_test.zig");
    _ = @import("view/tests/rebase_list_test.zig");
    _ = @import("view/markdown_preview.zig");
    _ = @import("view/tests/notebook_test.zig");
    _ = @import("view/tests/golden_test.zig");
    _ = @import("view/diff_view.zig");
    _ = @import("view/tests/title_row_test.zig");
    _ = @import("view/tests/activity_bar_test.zig");
    _ = @import("view/tests/status_bar_test.zig");
    _ = @import("view/tests/regions_test.zig");
    _ = @import("view/tests/dividers_test.zig");
    _ = @import("view/tests/icons_test.zig");
    _ = @import("view/tests/scm_test.zig");
    _ = @import("view/tests/branches_test.zig");
    _ = @import("view/tests/fetch_test.zig");
    _ = @import("view/tests/stash_test.zig");
    _ = @import("view/tests/commit_test.zig");
    _ = @import("view/tests/sequence_test.zig");
    _ = @import("view/tests/worktree_test.zig");
    _ = @import("view/tests/remotes_test.zig");
    _ = @import("view/tests/push_test.zig");
    _ = @import("view/tests/pull_test.zig");
    _ = @import("view/fetching.zig");
    _ = @import("view/tests/trust_test.zig");
    _ = @import("view/tests/conceal_test.zig");
    _ = @import("view/tests/suggest_test.zig");
    _ = @import("view/tests/completion_test.zig");
    _ = @import("view/completion.zig");
    _ = @import("view/tests/quick_open_test.zig");
    _ = @import("view/tests/file_menu_test.zig");
    _ = @import("view/tests/explorer_test.zig");
    _ = @import("view/tests/explorer_menu_test.zig");
    _ = @import("view/ts_version.zig");
    _ = @import("view/tests/ts_version_test.zig");
    _ = @import("view/image_view.zig");
    _ = @import("view/tests/image_test.zig");
    _ = @import("view/tests/audio_test.zig");
    _ = @import("view/tests/drop_test.zig");
    _ = @import("view/tests/open_folder_test.zig");
    _ = @import("view/tests/new_window_test.zig");
    _ = @import("view/tests/layout_test.zig");
    _ = @import("view/tests/shortcuts_test.zig");
    _ = @import("view/release_notes_page.zig");
    _ = @import("view/tests/release_notes_test.zig");
}

test "#55: in high contrast every syntax color reads at 7:1, a theme file's own too; back again, the theme's" {
    const gpa = std.testing.allocator;
    var h: Harness = undefined;
    try h.init("{\"key\": [true, 12, \"s\", null]}\n");
    defer h.deinit();
    const Theme = @import("theme.zig").Theme;
    // Dim on purpose: a theme file's rule and a role it overrides.
    const rules = [_]@import("theme.zig").Rule{.{ .name = "string.special.key", .style = .{ .color = .hex(0x404040) } }};
    var mine: Theme = .{ .ui = .dark, .rules = &rules };
    mine.ui.syntax.set(.number, .{ .color = .hex(0x303030) });
    var set = highlight.Set.init(gpa, &mine);
    defer set.deinit();
    var highlights = highlight.Highlights.init(gpa, &set, &@import("syntax/languages.zig").json);
    defer highlights.deinit();
    const bg = try Background.start(gpa, std.testing.io, .json(), &h.editor.buffer, null);
    defer bg.stop();
    h.view.syntax = .{ .highlights = &highlights, .background = bg };
    try bg.waitIdle();

    h.ui.high_contrast = true;
    try h.frame();
    var f = try h.built();
    const back = f.theme.colors.background;
    var glyphs: usize = 0;
    var colors: std.ArrayList(zui.Color) = .empty;
    defer colors.deinit(gpa);
    for (f.list.commands.items) |cmd| if (cmd == .glyph and cmd.glyph.x >= h.colX(0) - 0.5) {
        glyphs += 1;
        errdefer std.debug.print("{any} on {any}\n", .{ cmd.glyph.color, back });
        try std.testing.expect(zui.Theme.contrast(cmd.glyph.color, back) >= 7);
        try colors.append(gpa, cmd.glyph.color);
    };
    try std.testing.expect(glyphs > 20);

    // Back: the theme's own colors, the dim ones too.
    h.ui.high_contrast = false;
    try h.frame();
    f = try h.built();
    var dim = false;
    for (f.list.commands.items) |cmd| if (cmd == .glyph and std.meta.eql(cmd.glyph.color, zui.Color.hex(0x404040))) {
        dim = true;
    };
    try std.testing.expect(dim);
}

test "#17: Enter gives a line the document's line ending; a file marked binary says so when shown" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitattributes", .data = "*.bat eol=crlf\n*.bin binary\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.bat", .data = "ab" });
    try tmp.dir.writeFile(io, .{ .sub_path = "x.bin", .data = "x" });
    var bat = try Document.open(std.testing.allocator, io, tmp.dir, "a.bat");
    defer bat.deinit();
    defer h.view.show(&h.editor, null, null) catch {}; // before the documents go
    try h.view.show(&bat.editor, &bat, null);
    try h.frame();
    try std.testing.expect(!h.view.notice.revealed);
    h.key(.end, .{ .ctrl = true });
    h.key(.enter, .{});
    h.key(.enter, .{ .shift = true });
    try h.frame();
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("ab\r\n\r\n", bat.editor.buffer.text.copy(0, buf[0..bat.editor.buffer.text.len()]));

    var bin = try Document.open(std.testing.allocator, io, tmp.dir, "x.bin");
    defer bin.deinit();
    try h.view.show(&bin.editor, &bin, null);
    try h.frame();
    // Its page first (#396); opened anyway, said.
    h.clickNode(.button, "Open Anyway");
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.notice.revealed);
    try std.testing.expectEqualStrings("x.bin is marked binary in .gitattributes: editing it may damage it.", h.view.notice.text());
    h.key(.enter, .{});
    try h.frame();
    try std.testing.expectEqualStrings("\nx", bin.editor.buffer.text.copy(0, buf[0..bin.editor.buffer.text.len()]));
}

test "#396: a binary file shows a page saying so, not its bytes; typing changes nothing; Open Anyway shows the text" {
    const harness = @import("view/test_harness.zig");
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "logo.png", .data = "\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR" });
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "plain words, caf\xc3\xa9\n" });
    var bin = try Document.open(std.testing.allocator, io, tmp.dir, "logo.png");
    defer bin.deinit();
    var txt = try Document.open(std.testing.allocator, io, tmp.dir, "notes.txt");
    defer txt.deinit();
    defer h.view.show(&h.editor, null, null) catch {}; // before the documents go
    try h.view.show(&bin.editor, &bin, null);
    try h.frame();
    _ = harness.nodeOf(&h.ui, .region, "logo.png: binary file") orelse return error.TestNoPage;
    _ = harness.nodeOf(&h.ui, .label, "This file is binary and isn't shown.") orelse return error.TestNoWords;
    h.w.inject(.{ .text = .init("x") });
    h.key(.enter, .{});
    try h.frame();
    try std.testing.expect(!bin.modified());
    h.clickNode(.button, "Open Anyway");
    try h.frame();
    try h.frame();
    try std.testing.expectEqual(null, harness.nodeOf(&h.ui, .region, "logo.png: binary file"));
    _ = harness.docNode(&h.ui);
    // Text without a NUL: its text at once.
    try h.view.show(&txt.editor, &txt, null);
    try h.frame();
    try std.testing.expectEqual(null, harness.nodeOf(&h.ui, .region, "notes.txt: binary file"));
}

test "Ctrl+, and the palette's open_settings open the Settings tab (#123); Ctrl+W closes it, not the file" {
    var h: Harness = undefined;
    try h.init("cat");
    defer h.deinit();
    h.key(.comma, .{ .ctrl = true });
    try h.frame();
    try std.testing.expect(h.view.settings_asked);
    try std.testing.expect(h.view.settings_shown);
    try std.testing.expect(h.view.settings_area != null);
    // Its tab alone: the untouched Untitled under it isn't shown.
    for (h.ui.semantics) |n| if (n.role == .tab) try std.testing.expectEqualStrings("Settings", n.label);
    h.view.settings_asked = false;
    // Typing doesn't reach the file behind it.
    h.w.inject(.{ .text = .init("x") });
    try h.frame();
    try @import("view/test_harness.zig").expectContents(&h, "cat");
    h.key(.w, .{ .ctrl = true });
    try h.frame();
    try std.testing.expect(!h.view.settings_tab);
    try @import("view/test_harness.zig").expectContents(&h, "cat");
    h.key(.p, .{ .ctrl = true, .shift = true });
    h.w.inject(.{ .text = .init("open settings") });
    try h.frame();
    h.key(.enter, .{});
    try h.frame();
    try std.testing.expect(h.view.settings_asked and h.view.settings_shown);
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("Ctrl+Comma", h.view.keymap.shortcut(&buf, "open_settings").?);
}

test "Ctrl+W on the Welcome tab closes it, not the file behind it" {
    var h: Harness = undefined;
    try h.init("cat");
    defer h.deinit();
    try h.view.showWelcome();
    try h.frame();
    h.key(.w, .{ .ctrl = true });
    try h.frame();
    try std.testing.expect(!h.view.welcome);
    try @import("view/test_harness.zig").expectContents(&h, "cat");
}

/// Side view `id` in `r` (#497: either side bar); whether the caret
/// moved (a match, a frame, a symbol opened).
fn buildSideView(v: *View, f: *zui.Ui.Frame, id: places.ViewId, r: zui.DrawList.Rect) !bool {
    var moved = false;
    switch (id) {
        .search => {
            // Search (#488).
            try f.beginNode(.{ .role = .group, .label = "Search", .bounds = r });
            defer f.endNode();
            if (try v.project.build(f, r, v)) |c| if (try v.openMatch(c)) {
                f.focus(groups.idOf(v, v.group));
                moved = true;
            };
        },
        .plugins => {
            // The app draws it there, after the view (main.zig).
            v.plugins_area = r;
        },
        .run_and_debug => {
            if (try @import("view/run_debug.zig").build(v, f, r)) moved = true;
        },
        .composer => try @import("view/composer.zig").build(v, f, r),
        .terminal => try @import("view/input.zig").buildTerminal(v, f, r),
        .outline => {
            if (try @import("view/lsp_info.zig").buildOutline(v, f, r)) moved = true;
        },
        .source_control => {
            v.scm.fetching = v.fetcher.busy();
            v.scm.doing = v.fetcher.doing();
            v.scm.verb = v.fetcher.verb();
            v.scm.box.gpa = v.editor.gpa;
            v.scm.box.busy = v.committing.busy();
            v.scm.box.op_busy = v.sequencing.busy();
            v.scm.now_s = if (v.project.background) |bg| @intCast(@divFloor(std.Io.Clock.real.now(bg.io).nanoseconds, std.time.ns_per_s)) else 0;
            if (v.scm.status) |st| if (st.fetched_s != null) {
                // "Fetched 3 min ago" kept current.
                f.redrawIn(60_000);
            };
            v.scm.counts = v.options.chrome.scm_counts;
            if (try v.scm.build(f, r, @import("diff_colors.zig").resolve(v.diff_colors, f.theme))) |o| {
                if (try @import("view/scm_actions.zig").take(v, o)) moved = true;
            }
        },
        .explorer => {
            if (v.project.root.len == 0) {
                // Its button the side bar's F6 stop (#606 review).
                if (try @import("view/empty_page.zig").explorer(f, r, &v.explorer.list_id, &v.explorer.focus_list)) {
                    v.menu_action = .open_folder;
                    f.redrawIn(0);
                }
            } else {
                if (try v.explorer.build(f, v.editor.gpa, r, if (v.project.background) |bg| bg.io else null, v.project.root, if (v.options.explorer_git_status) if (v.scm.status) |*st| .{ .marks = &st.marks, .colors = @import("diff_colors.zig").resolve(v.diff_colors, f.theme) } else null else null)) |pick| {
                    if (try tabs.openPreview(v, f, pick.path, pick.pin)) moved = true;
                }
                if (v.explorer.shown) {
                    const fm = @import("view/file_menu.zig");
                    try fm.explorer(v, f, r);
                    try @import("view/dropping.zig").explorer(v, f, r);
                    // Rename's field submitted (#531): done, or why not under it.
                    if (v.explorer.rename_wanted) |w| {
                        v.explorer.rename_wanted = null;
                        if (try fm.renamed(v, w.from, w.name)) |why| {
                            if (v.explorer.naming) |*n| n.why = why;
                        } else {
                            v.explorer.cancelNew(v.editor.gpa);
                            // Enter's: the tree again; the focus gone elsewhere
                            // stays there (#568 review).
                            if (!w.left) v.explorer.focus_list = true;
                        }
                    }
                }
            }
        },
    }
    return moved;
}

/// The secondary side bar in `sr` (#496): a region under its colors (the
/// side bar's unless a theme sets its own), a header (a toggle per view
/// living there, the shown one's Move to…, Close), and the view's room
/// (#497); with none there, what it's for.
fn buildSecondary(v: *View, f: *zui.Ui.Frame, sr: zui.DrawList.Rect) !?zui.DrawList.Rect {
    const region = @import("region.zig");
    const colors = region.secondaryOf(v.regions);
    var scope: region.Scope = undefined;
    scope.begin(f, colors);
    defer scope.end(f);
    try f.draw(.{ .rect = .{ .bounds = sr, .color = colors.background orelse f.theme.colors.surface } });
    try f.beginNode(.{ .role = .region, .label = "Secondary Side Bar", .bounds = sr });
    defer f.endNode();
    const head = @min(sr.h, zui.widgets.controlHeight(f));
    const inset = 12 * f.scale;
    const close: zui.DrawList.Rect = .{ .x = sr.x + sr.w - head, .y = sr.y, .w = head, .h = head };
    const close_src = @src();
    v.secondary.close_id = if (sr.w >= head) f.id(close_src, 0) else .none;
    v.secondary.held = if (f.input) |in| in.focused == v.secondary.close_id and v.secondary.close_id != .none else false;
    // Escape on it: the keys back on the text, the bar left open.
    if (v.secondary.held) for (f.events) |e| if (e == .key and e.key.pressed and e.key.sym == .escape and !f.escape_taken) {
        f.escape_taken = true;
        v.group_focus = true;
    };
    // A toggle per view living here, from the left (as the activity bar's).
    var x = sr.x + @round(4 * f.scale);
    const shown = places.inPlace(v, .secondary);
    for (places.order) |id| if (places.placeOf(v, id) == .secondary and places.canShow(v, id)) {
        // Room kept for Move and Close.
        // ponytail: views past the room get no toggle here (Move View…
        // and their keys still show them); a "More Views" menu when
        // many live here.
        if (x + head > close.x - head) break;
        const r: zui.DrawList.Rect = .{ .x = x, .y = sr.y, .w = head, .h = head };
        var kb: [64]u8 = undefined;
        const keys = v.keymap.shortcut(&kb, places.actionOf(id));
        const tip = if (keys) |k| try std.fmt.allocPrint(f.arena, "{s} ({s})", .{ places.titleOf(id), k }) else places.titleOf(id);
        if (try zui.widgets.iconButton(f, @src(), r, places.iconOf(id), places.titleOf(id), .{ .variant = .flat, .key = @backingInt(id) })) try places.toggle(v, id);
        const node = &f.semantics.nodes.items[f.semantics.nodes.items.len - 1];
        node.role = .toggle_button;
        node.state.pressed = shown == id;
        // Its keys, not its name again.
        if (keys) |k| node.description = try f.arena.dupe(u8, k);
        if (shown == id) try f.draw(.{ .rect = .{ .bounds = .{ .x = r.x + @round(4 * f.scale), .y = r.y + r.h - @round(2 * f.scale), .w = r.w - @round(8 * f.scale), .h = @round(2 * f.scale) }, .color = f.theme.colors.accent } });
        try zui.widgets.tooltip(f, @src(), r, tip, .{ .key = @backingInt(id) });
        // The counts the activity bar shows for them there.
        const count: usize = switch (id) {
            .source_control => v.scm.changed(),
            .plugins => v.plugin_updates,
            else => 0,
        };
        if (count > 0) {
            const pad = @round(2 * f.scale);
            try @import("view/activity_bar.zig").countBadge(v, f, .{ .x = r.x, .y = r.y + r.h / 2, .w = r.w - pad, .h = r.h / 2 - pad }, count, if (id == .plugins) "updates" else "changed");
        }
        x += head;
    };
    const any_here = x > sr.x + @round(4 * f.scale);
    var body_rect: ?zui.DrawList.Rect = null;
    if (shown) |id| {
        const left = x + @round(4 * f.scale);
        _ = try headerEnd(v, f, @src(), .{ .x = left, .y = sr.y, .w = @max(0, close.x - left), .h = head }, id);
        body_rect = .{ .x = sr.x, .y = sr.y + head, .w = sr.w, .h = @max(0, sr.h - head) };
    } else {
        const body: zui.DrawList.Rect = .{ .x = sr.x + inset, .y = sr.y + head + inset, .w = @max(0, sr.w - 2 * inset), .h = @max(0, sr.h - head - 2 * inset) };
        if (body.w > 0 and body.h > 0) {
            var kb: [64]u8 = undefined;
            const text = if (any_here) "Choose a view above." else if (v.keymap.shortcut(&kb, "move_view")) |k|
                try std.fmt.allocPrint(f.arena, "Move a view here with Move View… ({s}) or a view's Move To button.", .{k})
            else if (v.keymap.shortcut(&kb, "open_palette")) |k|
                try std.fmt.allocPrint(f.arena, "Move a view here with Move View… in the Command Palette ({s}) or a view's Move To button.", .{k})
            else
                "Move a view here with Move View… in the Command Palette or a view's Move To button.";
            try zui.widgets.label(f, body, text, .{ .color = f.theme.colors.text_muted, .wrap = true });
        }
    }
    // Close last, at the right end: the Tab order as drawn. No name of
    // its own beside the region's (read once); only where it fits.
    if (sr.w >= head) if (try zui.widgets.iconButton(f, close_src, close, zui.icons.lucide.x, "Close Secondary Side Bar", .{ .variant = .flat })) try v.toggleSecondarySideBar();
    return body_rect;
}

/// A side bar header's end for view `id` in `head`, right to left: its
/// Move to… button, the explorer's tools (#355), the terminal's New,
/// Split and Kill; the width they take.
fn headerEnd(v: *View, f: *zui.Ui.Frame, comptime src: std.builtin.SourceLocation, head: zui.DrawList.Rect, id: places.ViewId) !f32 {
    const b = head.h;
    if (head.w < b) return 0;
    var used = b;
    // Left to right, as drawn: the tools, then Move to….
    const rest: zui.DrawList.Rect = .{ .x = head.x, .y = head.y, .w = head.w - b, .h = b };
    if (id == .explorer and v.options.chrome.explorer_tools) {
        const t = try explorerTools(v, f, rest);
        // Too narrow for both: the tools kept, Move to… left to Move
        // View… (View menu, palette).
        if (t == 0) {
            const all = try explorerTools(v, f, head);
            if (all > 0) return all;
        }
        used += t;
    }
    if (id == .terminal and rest.w >= 4 * b) {
        try @import("view/dock.zig").terminalActions(v, f, .{ .x = rest.x + rest.w - 3 * b, .y = rest.y, .w = 3 * b, .h = b });
        used += 3 * b;
    }
    try places.moveButton(v, f, src, .{ .x = head.x + head.w - b, .y = head.y, .w = b, .h = b }, id);
    return used;
}

/// The explorer header's buttons (#355), right to left from `head`'s
/// end: Collapse All, Refresh, New Folder, New File, each its command
/// and its keys in the tooltip. The width they take; none when the bar
/// is too narrow for them (the folder's name is cut short first).
fn explorerTools(v: *View, f: *zui.Ui.Frame, head: zui.DrawList.Rect) !f32 {
    const lucide = zui.icons.lucide;
    const s = f.scale;
    const b = @round(@min(head.h, 26 * s));
    const gap = @round(2 * s);
    const tools = [_]struct { icon: zui.icons.Icon, name: []const u8, action: @import("keymap.zig").Action }{
        .{ .icon = lucide.file_plus, .name = "New File", .action = .new_file_in_explorer },
        .{ .icon = lucide.folder_plus, .name = "New Folder", .action = .new_folder_in_explorer },
        .{ .icon = lucide.refresh_cw, .name = "Refresh", .action = .refresh_explorer },
        .{ .icon = lucide.chevrons_down_up, .name = "Collapse All", .action = .collapse_explorer },
    };
    const w = tools.len * (b + gap) + @round(8 * s);
    if (head.w < w + 24 * s) return 0;
    var x = head.x + head.w - w;
    for (tools, 0..) |t, i| {
        var buf: [64]u8 = undefined;
        const keys = v.keymap.shortcut(&buf, @tagName(t.action));
        const tip = if (keys) |k| try std.fmt.allocPrint(f.arena, "{s} ({s})", .{ t.name, k }) else t.name;
        if (try zui.widgets.iconButton(f, @src(), .{ .x = x, .y = head.y + @round((head.h - b) / 2), .w = b, .h = b }, t.icon, tip, .{ .variant = .flat, .key = i })) switch (t.action) {
            .new_file_in_explorer => try v.newFileInExplorer(),
            .new_folder_in_explorer => try v.newFolderInExplorer(),
            .refresh_explorer => try v.refreshExplorer(),
            .collapse_explorer => try v.collapseExplorer(),
            else => {},
        };
        x += b + gap;
    }
    return w;
}

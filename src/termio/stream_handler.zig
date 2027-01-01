const std = @import("std");
const builtin = @import("builtin");
const assert = @import("../quirks.zig").inlineAssert;
const Allocator = std.mem.Allocator;
const global = @import("../global.zig");
const xev = global.xev;
const App = @import("../App.zig");
const apprt = @import("../apprt.zig");
const build_config = @import("../build_config.zig");
const configpkg = @import("../config.zig");
const internal_os = @import("../os/main.zig");
const renderer = @import("../renderer.zig");
const termio = @import("../termio.zig");
const terminal = @import("../terminal/main.zig");
const terminfo = @import("../terminfo/main.zig");
const iterm2_parser = @import("../terminal/osc/parsers/iterm2.zig");
const kitty_notification_parser = @import("../terminal/osc/parsers/kitty_desktop_notification.zig");
const conpty_handshake = @import("conpty_handshake.zig");
const posix = std.posix;

const log = std.log.scoped(.io_handler);
const log_validate = std.log.scoped(.validate_transport);

/// How much of a reply a single OSC color sequence may produce.
///
/// The reply used to be formatted into a 1 KiB fixed buffer, and the first
/// answer that did not fit returned an error out of `colorOperation`, so the
/// program got no reply at all -- after any sets in the same sequence had
/// already been applied, leaving its idea of the palette wrong with nothing
/// to tell it so. Asking for the whole 256 entry palette is an ordinary thing
/// to do and produces a little over 7 KiB in the widest report format, so
/// that was reached by accident rather than by attack.
///
/// The reply is grown on demand now, and this is the ceiling on it. It is not
/// what fixes the above, and it is not a fix for anything the pty can do: the
/// parser caps an OSC 4 payload at `terminal.osc.Parser.MAX_BUF` bytes in a
/// capture that cannot move to the heap, and the cheapest repeating query is
/// four bytes for 26 of answer, so the largest reply the pty can provoke is
/// about 13 KiB and this sits nearly five times above it. It is cheap defense
/// in depth against a future caller that is not the parser.
const color_report_limit = 64 * 1024;

/// The largest grid a program's XTWINOPS 8 (`CSI 8 ; rows ; cols t`) may ask
/// for: 500 rows and 500 columns, 250,000 cells. The grid is moved in the
/// terminal before the host has answered, and a host that declines never
/// moves it back, so this is what stands between one sequence and a grid of
/// billions of cells: at 40 bytes of renderer cell data per cell, this stays
/// around ten megabytes instead of the hundreds a 2000x2000 grid takes.
const max_window_grid = 500;

/// The formats one answer to a color query is built with. Named so that the
/// stack buffer they are formatted into can be sized against them by the
/// compiler rather than by an argument in a comment.
const color_report_fmt = struct {
    const palette_16 = "\x1b]4;{d};rgb:{x:0>4}/{x:0>4}/{x:0>4}";
    const dynamic_16 = "\x1b]{d};rgb:{x:0>4}/{x:0>4}/{x:0>4}";
    const special_16 = "\x1b]5;{d};rgb:{x:0>4}/{x:0>4}/{x:0>4}";
    const palette_8 = "\x1b]4;{d};rgb:{x:0>2}/{x:0>2}/{x:0>2}";
    const dynamic_8 = "\x1b]{d};rgb:{x:0>2}/{x:0>2}/{x:0>2}";
    const special_8 = "\x1b]5;{d};rgb:{x:0>2}/{x:0>2}/{x:0>2}";

    /// The longest answer any of them can produce, terminator included. A
    /// palette index is a `u8`; a `Dynamic` tag only reaches 19, but it is
    /// measured as a `u8` as well so that the widest arguments are one pair
    /// rather than four, which can only over-estimate. ST is the longer of
    /// the two terminators.
    const max_len = max: {
        const wide_16 = .{ @as(u8, 255), @as(u16, 0xffff), @as(u16, 0xffff), @as(u16, 0xffff) };
        const wide_8 = .{ @as(u8, 255), @as(u16, 0xff), @as(u16, 0xff), @as(u16, 0xff) };
        break :max @max(
            std.fmt.comptimePrint(palette_16, wide_16).len,
            std.fmt.comptimePrint(dynamic_16, wide_16).len,
            std.fmt.comptimePrint(special_16, wide_16).len,
            std.fmt.comptimePrint(palette_8, wide_8).len,
            std.fmt.comptimePrint(dynamic_8, wide_8).len,
            std.fmt.comptimePrint(special_8, wide_8).len,
        ) + terminal.osc.Terminator.st.string().len;
    };
};

/// Size of the stack buffer one answer to a color query is formatted into.
const color_answer_buf_len = 64;

// An answer that did not fit its buffer would return `error.WriteFailed` out
// of `colorOperation` and drop the whole reply after the sequence's sets had
// already landed -- the exact defect the reply bound exists to prevent, but
// reached through a buffer size instead of an allocator. So widening a report
// format past the buffer is a build failure rather than a silent regression.
comptime {
    if (color_report_fmt.max_len > color_answer_buf_len) @compileError(
        "a color report format outgrew color_answer_buf_len",
    );
}

/// This is used as the handler for the terminal.Stream type. This is
/// stateful and is expected to live for the entire lifetime of the terminal.
/// It is NOT VALID to stop a stream handler, create a new one, and use that
/// unless all of the member fields are copied.
pub const StreamHandler = struct {
    alloc: Allocator,
    size: *renderer.Size,
    terminal: *terminal.Terminal,

    /// Mailbox for data to the termio thread.
    termio_mailbox: *termio.Mailbox,

    /// Bounds the data queued to the pty. Terminal replies are dropped
    /// while this is at capacity; see termio.WriteLimit.
    write_limit: *termio.WriteLimit,

    /// Mailbox for the surface.
    surface_mailbox: apprt.surface.Mailbox,

    /// Set once we have flagged the render state that this surface has
    /// produced its first cell of content, so we flag it at most once.
    /// The renderer emits the actual `.first_render` signal after that
    /// content is painted. Surface-scoped: never reset.
    first_content_flagged: bool = false,

    /// The shared render state
    renderer_state: *renderer.State,

    /// A handle to wake up the renderer. This hints to the renderer that
    /// a repaint should happen. See termio.Options for why this is a pointer.
    renderer_wakeup: *xev.Async,

    /// The renderer's published visibility. Output-driven wakes are
    /// dropped while it reads false; see termio.Options.
    renderer_visible: ?*const std.atomic.Value(bool),

    /// The response to use for ENQ requests. The memory is owned by
    /// whoever owns StreamHandler.
    enquiry_response: []const u8,

    /// OSC 7 path-translation context (WSL UNC, or MSYS2/Git/Cygwin install
    /// root). null for non-POSIX (and non-Windows) surfaces. Owns the duped
    /// distro/install_root string (freed in deinit).
    osc7: ?internal_os.windows_shell.Osc7Context = null,

    /// The locale this process runs under, as OSC 701 reports it. Filled
    /// once at construction; empty when the platform has none.
    locale: [internal_os.i18n.max_locale_bytes]u8 = @splat(0),
    locale_len: u8 = 0,

    /// The configured scrollback line limit, for XTGETXRES's saveLines
    /// resource. null when the limit is the byte budget, which has no
    /// line count to report.
    save_lines: ?usize = null,

    /// The color reporting format for OSC requests.
    osc_color_report_format: configpkg.Config.OSCColorReportFormat,

    /// The three configuration values OSC 5, 17 and 19 are derived from.
    /// Kept here because a program's OSC 10/11 set changes the terminal's
    /// foreground or background, and the reply colours that fall back to it
    /// must be re-derived then; the handler holds no `DerivedConfig`.
    selection_background: ?configpkg.Config.TerminalColor = null,
    selection_foreground: ?configpkg.Config.TerminalColor = null,
    bold_color: ?configpkg.Config.BoldColor = null,

    /// The clipboard write access configuration.
    clipboard_write: configpkg.ClipboardAccess,

    /// Maximum total decoded bytes per Kitty clipboard protocol
    /// (OSC 5522) write transaction; exceeding it aborts with EFBIG.
    clipboard_write_limit: usize,

    /// Whether programs may show desktop notifications
    /// (`desktop-notifications`). The surface drops notifications when
    /// false, so the capability reply withholds `No`.
    desktop_notifications: bool,

    /// Whether mouse reporting is enabled (`mouse-reporting`). The surface
    /// sends no mouse reports when false, so the capability reply withholds
    /// `M`.
    mouse_reporting: bool,

    /// Whether OSC 9;4 progress reports are advertised (`progress-style`).
    /// The capability reply withholds `P` when false.
    progress_style: bool,

    /// Per-screen image storage limit in bytes (`image-storage-limit`).
    /// Zero disables every image protocol, so the capability reply withholds
    /// `Sx` and DA1 omits sixel.
    image_storage_limit: usize,

    /// Whether OSC 8 hyperlinks are enabled (`link-osc8`); the capability
    /// reply withholds `H` when false.
    link_osc8: bool,

    /// Whether a static window title (`title`) is configured. A static
    /// title overrides program title changes, so the capability reply
    /// withholds `Ts3`.
    static_title: bool,

    /// Whether a program running in the terminal is allowed to put it
    /// into tmux control mode.
    tmux_control_mode: bool,

    /// Whether a program may resize the window (CSI 8 t, and the window
    /// half of DECCOLM). Mirrors Surface's config gate: the core grid
    /// follows a resize request synchronously only when the host will
    /// follow it with the window. The default is the config's default
    /// (`vt-window-resize-allowed`), so a handler built without a config
    /// behaves like one built with the default config. The product always
    /// copies the config value in; only a handler with none reads this.
    vt_window_resize_allowed: bool = true,

    /// Whether the embedder consumes program status reports (OSC 7501).
    /// While false the support query goes unanswered and reports, resets
    /// and prompt starts are not forwarded. See termio.program_status.
    program_status: *const std.atomic.Value(bool) = &termio.program_status.enabled,

    /// Whether DECRQCRA may report the checksum of an area of the screen,
    /// and XTCHECKSUM may change how it's calculated.
    xt_checksum_report: bool,

    //---------------------------------------------------------------
    // Internal state

    /// The APC command handler maintains the APC state. APC is like
    /// CSI or OSC, but it is a private escape sequence that is used
    /// to send commands to the terminal emulator. This is used by
    /// the kitty graphics protocol.
    apc: terminal.apc.Handler = .{},

    /// The DCS handler maintains DCS state. DCS is like CSI or OSC,
    /// but requires more stateful parsing. This is used by functionality
    /// such as XTGETTCAP.
    dcs: terminal.dcs.Handler = .{},

    /// In-flight iTerm2 multipart File= image accumulation. iTerm2 has
    /// no session identifier so transfers are strictly serialized;
    /// this carries the active transfer's hints + buffer between OSC
    /// sequences.
    multipart_iterm2: iterm2_parser.Iterm2MultipartAssembler = .{},

    /// The tmux control mode viewer state.
    tmux_viewer: if (tmux_enabled) ?*terminal.tmux.Viewer else void = if (tmux_enabled) null else {},

    /// Session password grants for the Kitty clipboard protocol.
    /// Requests carrying a granted password skip the permission prompt.
    kitty_clipboard_grants: terminal.kitty.clipboard.Grants = .{},

    /// The in-flight Kitty clipboard protocol (OSC 5522) write
    /// transaction, if any.
    kitty_clipboard_write: ?*terminal.kitty.clipboard.WriteState = null,

    /// This is set to true when a message was written to the termio
    /// mailbox. This can be used by callers to determine if they need
    /// to wake up the termio thread.
    termio_messaged: bool = false,

    /// This is set to true when we've seen a title escape sequence. We use
    /// this to determine if we need to default the window title.
    seen_title: bool = false,

    /// Whether a pwd has ever been reported to the surface from this
    /// handler. The terminal's pwd slot is pre-seeded at spawn from the
    /// subprocess's own working directory with no surface message behind it
    /// (see `Exec.initTerminal`), so a first prompt reporting that same
    /// directory matches a value the surface was never told. Without this,
    /// the dedupe below would swallow the first `pwd_change` of the session,
    /// and an app that treats that first one as the "shell is alive and
    /// reporting" edge would never see it.
    pwd_reported: bool = false,

    /// Whether a report has already been refused as implausible. The dedupe
    /// that keeps a repeated directory quiet cannot help here: a refused
    /// path never becomes the known one, so it never matches, and a shell
    /// emitting one does so at every prompt for the life of the session.
    /// One warning per surface is enough to say the reports are being
    /// ignored.
    pwd_refused: bool = false,

    /// Latched by `Exec.stopReadThread` before any join of the pty
    /// reader, and handed to the reader's blocking surface push as its
    /// abort token (#1266). On a real close the UI thread waits on that
    /// join (`Surface.deinit` joins the io thread, whose exit runs
    /// `Exec.threadExit`), and it is the only drain of the app mailbox, so
    /// without the token a reader parked on a full mailbox at close
    /// holds the window for the whole background budget. On a real
    /// close what the reader drops past this point is for a surface
    /// `App.deleteSurface` already removed, so it would be discarded on
    /// arrival anyway; on a `threadEnter` failure it is stream output
    /// for a pane that is already non-functional.
    teardown: std.atomic.Value(bool) = .init(false),

    /// Allowance of OSC 7501 support replies, per surface. See `ReplyBudget`.
    reply_budget: ReplyBudget = .{},

    /// Milliseconds on the `.awake` clock, for the reply budget. Null reads
    /// the real clock; a test sets a number and advances it itself, so a
    /// budget test never depends on how fast the machine runs.
    reply_now_ms: ?u64 = null,

    /// Support queries refused by `reply_budget` since the last warning.
    reply_budget_dropped: usize = 0,

    /// `reply_now_ms` of the last "budget exhausted" warning, null for never.
    reply_budget_warned_ms: ?u64 = null,

    /// Per-surface bound on OSC 7501 support replies.
    ///
    /// Under ConPTY a reply is typed into every reader of the console:
    /// conhost has one input queue per console and no way to address only
    /// the program that asked. An unbounded reply count is therefore
    /// unbounded typed input, so a child that floods the query must not be
    /// answered once per query.
    ///
    /// A token bucket: `burst` tokens, one minted per `interval_ms`, capped
    /// at `burst`. In any window of W ms at most `burst + W / interval_ms`
    /// replies leave, and a program querying at or below one per interval
    /// is answered in full.
    ///
    /// A run also has a total budget, `per_run`. The rate alone is not
    /// enough: one reply a second is still typed input every second, and
    /// `cmd.exe` stops reading a line longer than 8191 characters, so a
    /// surface that answered forever would eventually wedge the prompt it
    /// was typing into. `per_run` replies of at most 80 bytes stay under
    /// that line. One query per start stays far below it; a program that
    /// starts more than `per_run` times in one pane, or queries a few times
    /// a second, can have queries refused, and after `per_run` replies the
    /// surface answers no more until a restart.
    ///
    /// Plain fields, no lock: every caller of `programStatus` runs under
    /// the renderer state mutex (the read thread, a continuation replay, a
    /// host `writeVt`) or is the single read thread between its own calls.
    /// `resetReplyBudget` refills it at a restart, where a new
    /// pseudoconsole replaces the one the old count described. Nothing a
    /// child can cause refills it: a deep idle does not, and neither does
    /// time alone.
    pub const ReplyBudget = struct {
        tokens: u32 = burst,

        /// Replies this run has left, at most `per_run`.
        remaining: u32 = per_run,

        /// `reply_now_ms` of the last refill point; null until the first
        /// `take`, so an unread or stale clock mints at most `burst`.
        last_ms: ?u64 = null,

        pub const burst: u32 = 3;
        pub const interval_ms: u64 = 1000;
        /// 64 replies of at most 80 bytes are 5120 characters, under the
        /// 8191 a cmd.exe input line holds.
        pub const per_run: u32 = 64;

        /// Whether a reply may be written at `now_ms`.
        pub fn take(self: *ReplyBudget, now_ms: u64) bool {
            if (self.last_ms) |last| {
                // Whole intervals mint tokens; a partial one keeps its
                // remainder. A clock that steps backwards mints nothing.
                const whole = (now_ms -| last) / interval_ms;
                self.tokens = @min(self.tokens + whole, burst);
                self.last_ms = last + whole * interval_ms;
            } else {
                self.last_ms = now_ms;
            }

            if (self.tokens == 0 or self.remaining == 0) return false;
            self.tokens -= 1;
            self.remaining -= 1;
            return true;
        }
    };

    pub const Stream = terminal.Stream(StreamHandler);

    /// True if we have tmux control mode built in.
    pub const tmux_enabled = terminal.options.tmux_control_mode;

    pub fn deinit(self: *StreamHandler) void {
        self.apc.deinit();
        self.dcs.deinit();
        self.kittyClipboardWriteAbort();
        self.kitty_clipboard_grants.deinit(self.alloc);
        self.multipart_iterm2.deinit(self.alloc);
        if (self.osc7) |c| switch (c) {
            .wsl => |w| if (w.distro) |d| self.alloc.free(d),
            .rooted => |r| if (r.install_root) |s| self.alloc.free(s),
        };
        if (comptime tmux_enabled) tmux: {
            const viewer = self.tmux_viewer orelse break :tmux;
            viewer.deinit();
            self.alloc.destroy(viewer);
            self.tmux_viewer = null;
        }
    }

    /// This queues a render operation with the renderer thread. The render
    /// isn't guaranteed to happen immediately but it will happen as soon as
    /// practical.
    pub inline fn queueRender(self: *StreamHandler) !void {
        // Output nobody can see is not worth a thread wake: while the
        // renderer is hidden this is the entire cost of the frame, and
        // the visibility transition rebuilds from terminal state.
        if (self.renderer_visible) |v| {
            if (!v.load(.acquire)) return;
        }
        try self.renderer_wakeup.notify();
    }

    /// Change the configuration for this handler.
    pub fn changeConfig(self: *StreamHandler, config: *termio.DerivedConfig) void {
        self.osc_color_report_format = config.osc_color_report_format;
        self.selection_background = config.selection_background;
        self.selection_foreground = config.selection_foreground;
        self.bold_color = config.bold_color;
        self.clipboard_write = config.clipboard_write;
        self.clipboard_write_limit = config.clipboard_write_limit;
        self.desktop_notifications = config.desktop_notifications;
        self.mouse_reporting = config.mouse_reporting;
        self.progress_style = config.progress_style;
        self.image_storage_limit = config.image_storage_limit;
        self.link_osc8 = config.link_osc8;
        self.static_title = config.static_title;
        self.tmux_control_mode = config.tmux_control_mode;
        self.vt_window_resize_allowed = config.vt_window_resize_allowed;
        self.enquiry_response = config.enquiry_response;
        self.xt_checksum_report = config.xt_checksum_report;
        self.terminal.setDefaultCursorStyle(config.cursor_style);
        self.terminal.setDefaultCursorBlink(config.cursor_blink);
        self.terminal.setDefaultXtChecksum(config.xt_checksum_extension);

        // The config could have changed any of our colors, but the mode
        // 2031 report is sent by Termio.changeConfig. This runs on the io
        // thread, which is the only reader of the termio mailbox, so
        // sending to it here would deadlock if the mailbox were full.
    }

    /// Re-derive the colours OSC 5, 17 and 19 report after the terminal's
    /// foreground or background changed.
    ///
    /// Uncoloured bold text and selections are drawn with the CURRENT
    /// foreground and background, so a program's OSC 10/11 set changes what
    /// those replies must name. Without this the reply kept the configured
    /// colour while the screen drew the program's.
    fn rederiveReplyColors(self: *StreamHandler) void {
        termio.Termio.applyReplyColorsWith(
            self.selection_background,
            self.selection_foreground,
            self.bold_color,
            &self.terminal.colors,
        );
        self.terminal.flags.dirty.reply_colors = true;
    }

    /// Set the locale OSC 701 reports. The handler owns its copy, so a
    /// caller's buffer need not outlive this call.
    pub fn setLocale(self: *StreamHandler, value: []const u8) void {
        const n = @min(value.len, self.locale.len);
        @memcpy(self.locale[0..n], value[0..n]);
        self.locale_len = @intCast(n);
    }

    /// The locale this handler reports.
    pub fn localeName(self: *const StreamHandler) []const u8 {
        return self.locale[0..self.locale_len];
    }

    /// Answer OSC 701 with the locale this process runs under, ended the
    /// way the request was. A platform with no locale gets silence
    /// rather than an invented name.
    fn answerLocale(self: *StreamHandler, query: terminal.osc.Locale) !void {
        const locale = self.localeName();
        if (locale.len == 0) return;
        var buf: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        terminal.osc.locale.encode(&writer, locale, query.terminator) catch return;
        self.messageWriter(try termio.Message.writeReq(self.alloc, writer.buffered()));
    }

    /// Send a surface message on behalf of the child's output.
    ///
    /// This is a shared tail, so name what it hands its callers: all 22
    /// call sites in this file get `App.Mailbox.push`'s `.fail_fast`, on
    /// the pty read thread. That is right for them -- they are produced
    /// per OSC by whatever the child emits, so they arrive in exactly the
    /// stream the latch exists to stop paying for, and every one of them
    /// is either advisory or re-derivable by the next escape sequence.
    ///
    /// It is right for them *by that argument*, not because a wrapper
    /// happened to pass it. Two are worth knowing about before adding a
    /// third: a lost `.stop_command` leaves a shell-integration mark
    /// showing a command still running until the next prompt, and a lost
    /// `.clipboard_read` / `.kitty_clipboard_read` drops an OSC 52 reply
    /// the child may be waiting on. Both need a wedged app thread first,
    /// and both are recoverable by the user. A message that is neither --
    /// one shot, and nothing re-derives it -- must use
    /// `apprt.surface.Mailbox.pushRequired` instead. `.child_exited`,
    /// pushed by `Exec.processExitCommon`, is the one message in the tree
    /// that qualifies, and `apprt.surface.Message.dropAllowed` is where
    /// that classification lives now: `push` asserts on it, so a variant
    /// added here that should not be dropped is a compile error there
    /// before it is a bug.
    inline fn surfaceMessageWriter(
        self: *StreamHandler,
        msg: apprt.surface.Message,
    ) void {
        // See messageWriter which has similar logic and explains why
        // we may have to do this.
        if (self.surface_mailbox.push(msg, .{ .instant = {} }) == 0) {
            self.renderer_state.mutex.unlock(global.io());
            defer self.renderer_state.mutex.lockUncancelable(global.io());
            _ = self.surface_mailbox.pushAbortable(msg, &self.teardown);
        }
    }

    /// Send a message to the termio thread. Almost everything this handler
    /// sends is a reply to output the child produced, so once the pty write
    /// backlog is at its cap we drop it: a child that isn't draining its
    /// input isn't reading the replies either. User input doesn't come
    /// through here.
    ///
    /// Use `messageWriterRequired` for a write something is blocked on
    /// rather than merely informed by.
    inline fn messageWriter(self: *StreamHandler, msg: termio.Message) void {
        if (msg.writesToPty() and self.write_limit.atCapacity()) {
            const now = std.Io.Timestamp.now(global.io(), .awake);
            if (self.write_limit.recordDrop(now.toMilliseconds())) |n| {
                log.warn(
                    "pty write backlog full, dropped {} terminal responses",
                    .{n},
                );
            }

            msg.deinit();
            return;
        }

        // Deliberately NOT routed through `messageWriterRequired`. A
        // child that spams cursor-position queries produces a stream of
        // these, and the required budget would spend up to a minute on
        // each one while ignoring the wedge latch -- stalling the pty
        // read thread per reply, which is the per-message-not-per-stall
        // trap one level down. These are advisory; they are droppable.
        self.termio_mailbox.send(msg, self.renderer_state.mutex);
        self.termio_messaged = true;
    }

    /// Send a message the backlog cap must not drop.
    ///
    /// This runs on the pty read thread, never the UI thread, so it takes
    /// the required budget rather than the droppable one: the cost of
    /// waiting here is a stalled child, not a frozen window. It has one
    /// caller, the tmux control-mode command path.
    inline fn messageWriterRequired(
        self: *StreamHandler,
        msg: termio.Message,
    ) void {
        self.termio_mailbox.sendRequired(msg, self.renderer_state.mutex);
        self.termio_messaged = true;
    }

    pub fn vt(
        self: *StreamHandler,
        comptime action: Stream.Action.Tag,
        value: Stream.Action.Value(action),
    ) void {
        self.vtFallible(action, value) catch |err| vtFailed(action, err);
    }

    /// The stream's hook for runs it knows are printable ASCII.
    pub fn vtPrintAscii(self: *StreamHandler, bytes: []const u8) void {
        self.terminal.printSliceAscii(bytes) catch |err| vtFailed(.print_slice, err);
    }

    /// This is noinline to keep failure handling and logging out of the
    /// hot VT action path.
    noinline fn vtFailed(action: Stream.Action.Tag, err: anyerror) void {
        @branchHint(.cold);
        log.warn("error handling VT action action={} err={}", .{ action, err });
    }

    inline fn vtFallible(
        self: *StreamHandler,
        comptime action: Stream.Action.Tag,
        value: Stream.Action.Value(action),
    ) !void {
        // The branch hints here are based on real world data
        // which indicates that the most common actions are:
        //
        // 1. print
        // 2. set_attributes
        // 3. carriage_return
        // 4. line_feed
        // 5. cursor_pos
        //
        // Together, these 5 actions make up nearly 98% of
        // all actions encountered in real world scenarios.
        //
        // ref: https://github.com/qwerasd205/asciinema-stats
        switch (action) {
            .print => {
                @branchHint(.likely);
                try self.terminal.print(value.cp);
                if (!self.first_content_flagged) {
                    self.first_content_flagged = true;
                    // We hold `renderer_state.mutex` for the duration of
                    // action dispatch (see `surfaceMessageWriter`), so we can
                    // flag the shared render state directly. The renderer then
                    // emits the one-shot `.first_render` signal once this
                    // content is actually painted, rather than us emitting it
                    // here on first parse (which can race ahead of the paint
                    // when several surfaces start at once).
                    self.renderer_state.first_content = true;
                }
            },
            .print_slice => {
                @branchHint(.likely);
                try self.terminal.printSlice(value.cps);
                if (!self.first_content_flagged) {
                    self.first_content_flagged = true;
                    self.renderer_state.first_content = true;
                }
            },
            .print_repeat => try self.terminal.printRepeat(value),
            .bell => self.bell(),
            .backspace => self.terminal.backspace(),
            .horizontal_tab => self.horizontalTab(value),
            .horizontal_tab_back => self.horizontalTabBack(value),
            .linefeed => {
                @branchHint(.likely);
                try self.linefeed();
            },
            .carriage_return => {
                @branchHint(.likely);
                self.terminal.carriageReturn();
            },
            .enquiry => try self.enquiry(),
            .invoke_charset => self.terminal.invokeCharset(value.bank, value.charset, value.locking),
            .cursor_up => self.terminal.cursorUp(value.value),
            .cursor_down => self.terminal.cursorDown(value.value),
            .cursor_left => self.terminal.cursorLeft(value.value),
            .cursor_right => self.terminal.cursorRight(value.value),
            .cursor_pos => {
                @branchHint(.likely);
                self.terminal.setCursorPos(value.row, value.col);
            },
            .cursor_col => self.terminal.setCursorCol(value.value),
            .cursor_row => self.terminal.setCursorRow(value.value),
            .cursor_col_relative => self.terminal.cursorColRelative(value.value),
            .cursor_row_relative => self.terminal.cursorRowRelative(value.value),
            .cursor_style => self.terminal.setCursorStyle(value),
            .erase_display_below => self.terminal.eraseDisplay(.below, value),
            .erase_display_above => self.terminal.eraseDisplay(.above, value),
            .erase_display_complete => {
                self.terminal.scrollViewport(.{ .bottom = {} });
                self.terminal.eraseDisplay(.complete, value);
            },
            .erase_display_scrollback => self.terminal.eraseDisplay(.scrollback, value),
            .erase_display_scroll_complete => self.terminal.eraseDisplay(.scroll_complete, value),
            .erase_line_right => self.terminal.eraseLine(.right, value),
            .erase_line_left => self.terminal.eraseLine(.left, value),
            .erase_line_complete => self.terminal.eraseLine(.complete, value),
            .erase_line_right_unless_pending_wrap => self.terminal.eraseLine(.right_unless_pending_wrap, value),
            .delete_chars => self.terminal.deleteChars(value),
            .erase_chars => self.terminal.eraseChars(value),
            .insert_lines => self.terminal.insertLines(value),
            .insert_blanks => self.terminal.insertBlanks(value),
            .insert_columns => self.terminal.insertColumns(value),
            .delete_columns => self.terminal.deleteColumns(value),
            .push_colors => self.terminal.pushColors(value),
            .pop_colors => _ = self.terminal.popColors(value),
            .report_colors => {
                const report = self.terminal.reportColors();
                var buf: [32]u8 = undefined;
                var writer: std.Io.Writer = .fixed(&buf);
                writer.print(
                    "\x1b[?{d};{d}#Q",
                    .{ report.used, report.last },
                ) catch unreachable;
                self.messageWriter(try termio.Message.writeReq(
                    self.alloc,
                    writer.buffered(),
                ));
            },
            .delete_lines => self.terminal.deleteLines(value),
            .scroll_left => self.terminal.scrollLeft(value),
            .scroll_right => self.terminal.scrollRight(value),
            .select_attribute_change_extent => self.terminal.setAttributeChangeExtent(value),
            .fill_rectangle => try self.terminal.fillRectangle(value),
            .erase_rectangle => self.terminal.eraseRectangle(value, false),
            .selective_erase_rectangle => self.terminal.eraseRectangle(value, true),
            .copy_rectangle => try self.terminal.copyRectangle(value),
            .change_rectangle_attributes => try self.terminal.changeRectangleAttributes(value, false),
            .push_sgr => self.terminal.pushSgr(value),
            .pop_sgr => try self.terminal.popSgr(),
            .reverse_rectangle_attributes => try self.terminal.changeRectangleAttributes(value, true),
            .scroll_up => try self.terminal.scrollUp(value),
            .scroll_down => self.terminal.scrollDown(value),
            .tab_clear_current => self.terminal.tabClear(.current),
            .tab_clear_all => self.terminal.tabClear(.all),
            .tab_set => self.terminal.tabSet(),
            .tab_reset => self.terminal.tabReset(),
            .index => try self.index(),
            .next_line => try self.nextLine(),
            .reverse_index => try self.reverseIndex(),
            .back_index => self.terminal.backIndex(),
            .forward_index => self.terminal.forwardIndex(),
            .full_reset => try self.fullReset(),
            .soft_reset => self.terminal.softReset(),
            .set_mode => try self.setMode(value.mode, true),
            .reset_mode => try self.setMode(value.mode, false),
            .save_mode => self.terminal.modes.save(value.mode),
            .restore_mode => {
                // For restore mode we have to restore but if we set it, we
                // always have to call setMode because setting some modes have
                // side effects and we want to make sure we process those.
                const v = self.terminal.modes.restore(value.mode);
                try self.setMode(value.mode, v);
            },
            .request_mode => try self.requestMode(value.mode),
            .request_mode_unknown => try self.requestModeUnknown(value.mode, value.ansi),
            .top_and_bottom_margin => self.terminal.setTopAndBottomMargin(value.top_left, value.bottom_right),
            .left_and_right_margin => self.terminal.setLeftAndRightMargin(value.top_left, value.bottom_right),
            .left_and_right_margin_ambiguous => {
                if (self.terminal.modes.get(.enable_left_and_right_margin)) {
                    self.terminal.setLeftAndRightMargin(0, 0);
                } else {
                    self.terminal.saveCursor();
                }
            },
            .save_cursor => try self.saveCursor(),
            .restore_cursor => try self.restoreCursor(),
            .modify_key_format => try self.setModifyKeyFormat(value),
            .protected_mode_off => self.terminal.setProtectedMode(.off),
            .protected_mode_iso => self.terminal.setProtectedMode(.iso),
            .protected_mode_dec => self.terminal.setProtectedMode(.dec),
            .mouse_shift_capture => self.terminal.flags.mouse_shift_capture = if (value) .true else .false,
            .xt_checksum_extension => if (self.xt_checksum_report) {
                self.terminal.flags.xt_checksum = value.flags;
            },
            .request_xt_checksum => self.reportXtChecksum(value),
            .size_report => self.sendSizeReport(value),
            .resize_window => {
                // XTWINOPS 8: when the user allows programs to resize the
                // window, move the core grid now so size reports and the
                // terminal agree with the request before the host window
                // completes the resize (which settles the pty). Zero keeps
                // that dimension, per the action's contract. The grid is
                // bounded by max_window_grid; the surface is told the
                // request as sent, since the window is its decision.
                if (self.vt_window_resize_allowed) {
                    try self.terminal.resize(self.alloc, .{
                        .cols = if (value.columns > 0) @min(value.columns, max_window_grid) else self.terminal.cols,
                        .rows = if (value.rows > 0) @min(value.rows, max_window_grid) else self.terminal.rows,
                    });
                }
                self.surfaceMessageWriter(.{ .resize_window = value });
            },
            .xtversion => try self.reportXtversion(),
            .device_attributes => try self.deviceAttributes(value),
            .device_status => try self.deviceStatusReport(value.request),
            .kitty_keyboard_query => try self.queryKittyKeyboard(),
            .kitty_keyboard_push => {
                log.debug("pushing kitty keyboard mode: {}", .{value.flags});
                self.terminal.screens.active.kitty_keyboard.push(value.flags);
            },
            .kitty_keyboard_pop => {
                log.debug("popping kitty keyboard mode n={}", .{value});
                self.terminal.screens.active.kitty_keyboard.pop(@intCast(value));
            },
            .kitty_keyboard_set => {
                log.debug("setting kitty keyboard mode: set {}", .{value.flags});
                self.terminal.screens.active.kitty_keyboard.set(.set, value.flags);
            },
            .kitty_keyboard_set_or => {
                log.debug("setting kitty keyboard mode: or {}", .{value.flags});
                self.terminal.screens.active.kitty_keyboard.set(.@"or", value.flags);
            },
            .kitty_keyboard_set_not => {
                log.debug("setting kitty keyboard mode: not {}", .{value.flags});
                self.terminal.screens.active.kitty_keyboard.set(.not, value.flags);
            },
            .kitty_color_report => try self.kittyColorReport(value),
            .color_operation => try self.colorOperation(value.op, &value.requests, value.terminator),
            .end_hyperlink => try self.endHyperlink(),
            .active_status_display => self.terminal.status_display = value,
            .decaln => try self.decaln(),
            .window_title => try self.windowTitle(value.title),
            .report_pwd => try self.reportPwd(value.url),
            .show_desktop_notification => try self.showDesktopNotification(value.title, value.body),
            .progress_report => self.progressReport(value),
            .start_hyperlink => try self.startHyperlink(value.uri, value.id),
            .clipboard_contents => try self.clipboardContents(value.kind, value.data),
            .semantic_prompt => try self.semanticPrompt(value),
            .mouse_shape => try self.setMouseShape(value),
            .mouse_shape_reset => try self.setMouseShape(
                if (self.terminal.flags.mouse_event != .none) .default else .text,
            ),
            .configure_charset => self.configureCharset(value.slot, value.charset),
            .set_attributes => {
                @branchHint(.likely);
                self.terminal.setAttributes(value.parser()) catch |err| {
                    @branchHint(.cold);
                    log.warn("error setting attributes: {}", .{err});
                };
            },
            .dcs_hook => try self.dcsHook(value),
            .dcs_put => try self.dcsPut(value),
            .dcs_unhook => try self.dcsUnhook(),
            .apc_start => self.apc.start(),
            .apc_end => try self.apcEnd(),
            .apc_put => self.apc.feed(self.alloc, value),
            .apc_put_slice => self.apc.feedSlice(self.alloc, value.bytes),
            .kitty_clipboard => try self.kittyClipboard(value),
            .iterm2_image_transmit => try self.iterm2ImageTransmit(value),
            .iterm2_multipart_image => try self.iterm2MultipartImage(value),
            .iterm2_report_capabilities => try self.iterm2ReportCapabilities(value),
            .kitty_desktop_notification => try self.kittyDesktopNotification(value),
            .app_report => self.surfaceMessageWriter(.{ .app_report = value }),
            .locale => try self.answerLocale(value),
            .font_window_size => self.surfaceMessageWriter(.{ .font_window_size = value }),
            .title_push => try self.titlePush(value),
            .title_pop => try self.titlePop(value),
            .kitty_dnd,
            .osc_unknown,
            .program_resume,
            => {},

            .program_status => try self.programStatus(value),
        }
    }

    pub inline fn dcsHook(self: *StreamHandler, dcs: terminal.DCS) !void {
        var cmd = self.dcs.hook(self.alloc, dcs) orelse return;
        defer cmd.deinit();
        try self.dcsCommand(&cmd);
    }

    pub inline fn dcsPut(self: *StreamHandler, byte: u8) !void {
        var cmd = self.dcs.put(byte) orelse return;
        defer cmd.deinit();
        try self.dcsCommand(&cmd);
    }

    pub inline fn dcsUnhook(self: *StreamHandler) !void {
        var cmd = self.dcs.unhook() orelse return;
        defer cmd.deinit();
        try self.dcsCommand(&cmd);
    }

    fn dcsCommand(self: *StreamHandler, cmd: *terminal.dcs.Command) !void {
        // log.warn("DCS command: {}", .{cmd});
        switch (cmd.*) {
            .tmux => |tmux| tmux: {
                // If tmux control mode is disabled at the build level,
                // then this whole block shouldn't be analyzed.
                if (comptime !tmux_enabled) break :tmux;
                log.info("tmux control mode event cmd={f}", .{tmux});

                switch (tmux) {
                    .enter => {
                        // Control mode hands the session over to us: we
                        // start writing tmux commands into the pty on our
                        // own initiative. Nothing in the sequence proves
                        // tmux sent it, so it stays off until asked for.
                        if (!self.tmux_control_mode) {
                            log.info(
                                "tmux control mode is disabled by configuration, ignoring",
                                .{},
                            );
                            break :tmux;
                        }

                        // Setup our viewer state
                        assert(self.tmux_viewer == null);
                        const viewer = try self.alloc.create(terminal.tmux.Viewer);
                        errdefer self.alloc.destroy(viewer);
                        viewer.* = try .init(global.io(), self.alloc);
                        errdefer viewer.deinit();
                        self.tmux_viewer = viewer;
                        break :tmux;
                    },

                    .exit => {
                        // Free our viewer state if we have one
                        if (self.tmux_viewer) |viewer| {
                            viewer.deinit();
                            self.alloc.destroy(viewer);
                            self.tmux_viewer = null;
                        }

                        // And always break since we assert below
                        // that we're not handling an exit command.
                        break :tmux;
                    },

                    else => {},
                }

                assert(tmux != .enter);
                assert(tmux != .exit);

                const viewer = self.tmux_viewer orelse {
                    // Normal when tmux-control-mode is configured off: dcs.zig
                    // hooks and parses the tmux DCS stream unconditionally, so
                    // notifications keep arriving even though .enter above
                    // never created a viewer for them to land on. Can also
                    // happen if viewer creation itself failed.
                    log.info(
                        "received tmux control mode command without viewer: {f}",
                        .{tmux},
                    );

                    break :tmux;
                };

                for (viewer.next(.{ .tmux = tmux })) |action| {
                    log.info("tmux viewer action={f}", .{action});
                    switch (action) {
                        .exit => {
                            // We ignore this because we will fully exit when
                            // our DCS connection ends. We may want to handle
                            // this in the future to notify our GUI we're
                            // disconnected though.
                        },

                        .command => |command| {
                            assert(command.len > 0);
                            assert(command[command.len - 1] == '\n');
                            const msg = try termio.Message.writeReq(
                                self.alloc,
                                command,
                            );

                            // Not a reply: this drives the control mode
                            // session the user asked for, and tmux answers
                            // every command with a %begin/%end block the
                            // viewer waits for, so dropping one wedges the
                            // viewer.
                            //
                            // That is why this bypasses the pty write
                            // backlog cap, which drops replies freely. It
                            // is not an absolute guarantee and cannot be:
                            // waiting on the writer thread without a limit
                            // would stop this thread reading the pty, and a
                            // tmux session whose output is no longer read
                            // is wedged either way. So the command gets the
                            // required budget -- roughly a minute, and
                            // unaffected by another producer's give-up --
                            // and past that it is dropped and logged.
                            self.messageWriterRequired(msg);
                        },

                        .windows => {
                            // TODO
                        },

                        .active_window => {
                            // TODO: notify the GUI that tmux's current
                            // window changed.
                        },
                    }
                }
            },

            .xtgettcap => |*gettcap| {
                const map = comptime terminfo.ghostty.xtgettcapMap();
                while (gettcap.next()) |key| {
                    const response = map.get(key) orelse continue;
                    self.messageWriter(.{ .write_stable = response });
                }
            },

            .xtgetxres => |*req| {
                // XTGETXRES: `DCS +Q <hex name> ST` asks for one
                // resource; the reply is `DCS 1+R <hex name>=<hex value>
                // ST`, or `DCS 0+R <hex name> ST` when there is none.
                var name_buf: [128]u8 = undefined;
                const name = req.name(&name_buf) orelse return;
                const name_hex = req.data.written();
                var buf: [256]u8 = undefined;
                var writer: std.Io.Writer = .fixed(&buf);
                if (std.mem.eql(u8, name, "termName")) {
                    try terminal.dcs.Command.XTGETXRES.encode(
                        &writer,
                        name_hex,
                        build_config.term_program,
                    );
                } else if (std.mem.eql(u8, name, "saveLines")) {
                    if (self.save_lines) |lines| {
                        var dec: [32]u8 = undefined;
                        const value = std.fmt.bufPrint(&dec, "{d}", .{lines}) catch return;
                        try terminal.dcs.Command.XTGETXRES.encode(
                            &writer,
                            name_hex,
                            value,
                        );
                    } else {
                        try terminal.dcs.Command.XTGETXRES.encode(
                            &writer,
                            name_hex,
                            null,
                        );
                    }
                } else {
                    try terminal.dcs.Command.XTGETXRES.encode(
                        &writer,
                        name_hex,
                        null,
                    );
                }
                self.messageWriter(try termio.Message.writeReq(self.alloc, writer.buffered()));
            },

            .decrqss => |decrqss| {
                var response: [terminal.dcs.Command.DECRQSS.max_response_bytes]u8 = undefined;
                const encoded = try decrqss.encode(self.terminal, &response);
                const msg = try termio.Message.writeReq(
                    self.alloc,
                    encoded,
                );
                self.messageWriter(msg);
            },

            .sixel => |sixel_cmd| {
                // Sixel decode + kitty graphics dispatch. The bridge
                // owns the decoded RGBA and hands it off to kitty.
                // TODO: thread terminal bg color into ctx.bg so P1
                // mode renders against the actual background instead
                // of opaque black.
                var kcmd = terminal.sixel.synthKittyCommand(
                    self.alloc,
                    sixel_cmd,
                    .{},
                ) catch |err| {
                    switch (err) {
                        // Expected no-render paths — empty stream,
                        // oversized geometry already dropped upstream.
                        error.EmptyImage,
                        error.SixelTooLarge,
                        => log.debug("sixel skipped: {t}", .{err}),
                        // Unexpected.
                        error.OutOfMemory,
                        => log.warn("sixel dispatch failed: {t}", .{err}),
                    }
                    return;
                };
                defer kcmd.deinit(self.alloc);
                // Sixel has no response channel; drop any kitty
                // response (DEC didn't define a query path for sixel).
                _ = self.terminal.kittyGraphics(global.io(), self.alloc, &kcmd);
            },
        }
    }

    pub fn apcEnd(self: *StreamHandler) !void {
        var result = self.apc.end() orelse return;
        defer result.deinit(self.alloc);

        // log.warn("APC command: {}", .{result});
        switch (result) {
            .unknown => return,
            .kitty => |*kitty_cmd| {
                if (self.terminal.kittyGraphics(global.io(), self.alloc, kitty_cmd)) |resp| {
                    var buf: [1024]u8 = undefined;
                    var writer: std.Io.Writer = .fixed(&buf);
                    try resp.encode(&writer);
                    const final = writer.buffered();
                    if (final.len > 2) {
                        log.debug("kitty graphics response: {x}", .{final});
                        const msg = try termio.Message.writeReq(self.alloc, final);
                        self.messageWriter(msg);
                    }
                }
            },

            .glyph => |*glyph_req| {
                const resp = self.terminal.glyphProtocol(self.alloc, glyph_req);
                switch (glyph_req.*) {
                    .register, .clear => try self.queueRender(),
                    .support, .query => {},
                }

                if (resp) |r| {
                    var buf: [terminal.apc.glyph.Response.max_wire_bytes]u8 = undefined;
                    var writer: std.Io.Writer = .fixed(&buf);
                    try r.formatWire(&writer);
                    const final = writer.buffered();
                    log.debug("glyph protocol response: {x}", .{final});
                    self.messageWriter(try termio.Message.writeReq(self.alloc, final));
                }
            },
        }
    }

    inline fn bell(self: *StreamHandler) void {
        self.surfaceMessageWriter(.ring_bell);
    }

    inline fn horizontalTab(self: *StreamHandler, count: u16) void {
        for (0..count) |_| {
            const x = self.terminal.screens.active.cursor.x;
            self.terminal.horizontalTab();
            if (x == self.terminal.screens.active.cursor.x) break;
        }
    }

    inline fn horizontalTabBack(self: *StreamHandler, count: u16) void {
        for (0..count) |_| {
            const x = self.terminal.screens.active.cursor.x;
            self.terminal.horizontalTabBack();
            if (x == self.terminal.screens.active.cursor.x) break;
        }
    }

    inline fn linefeed(self: *StreamHandler) !void {
        // Small optimization: call index instead of linefeed because they're
        // identical and this avoids one layer of function call overhead.
        try self.terminal.index();
    }

    pub inline fn reverseIndex(self: *StreamHandler) !void {
        self.terminal.reverseIndex();
    }

    pub inline fn index(self: *StreamHandler) !void {
        try self.terminal.index();
    }

    pub inline fn nextLine(self: *StreamHandler) !void {
        try self.terminal.index();
        self.terminal.carriageReturn();
    }

    pub fn setModifyKeyFormat(self: *StreamHandler, format: terminal.ModifyKeyFormat) !void {
        // Mode 3 (CSI > 4;3 m) is mode 2's reports plus the keys with no
        // modifier held. The encoder reads the two flags separately, so
        // each mode sets its own and clears the other's, as the library
        // handler does. Before this had an arm for mode 3 it fell to the
        // default and the mode was lost: a plain key kept typing its
        // character where a program that asked for mode 3 expects
        // CSI 27 ; 1 ; <cp> ~.
        self.terminal.flags.modify_other_keys_2 = false;
        self.terminal.flags.modify_other_keys_3 = false;
        switch (format) {
            .other_keys_numeric => self.terminal.flags.modify_other_keys_2 = true,
            .other_keys_all => self.terminal.flags.modify_other_keys_3 = true,
            else => {},
        }
    }

    fn requestMode(self: *StreamHandler, mode: terminal.Mode) !void {
        self.sendModeReport(self.terminal.modes.getReport(.fromMode(mode)));
    }

    fn requestModeUnknown(self: *StreamHandler, mode_raw: u16, ansi: bool) !void {
        self.sendModeReport(self.terminal.modes.getReport(.{ .value = mode_raw, .ansi = ansi }));
    }

    fn reportXtChecksum(self: *StreamHandler, req: terminal.xt_checksum.Request) void {
        if (!self.xt_checksum_report) return;
        var data: termio.Message.WriteReq.Small.Array = undefined;
        var writer: std.Io.Writer = .fixed(&data);
        terminal.xt_checksum.encode(
            &writer,
            req.id,
            self.terminal.rectXtChecksum(req),
        ) catch |err| {
            log.err("error encoding checksum report err={}", .{err});
            return;
        };
        self.messageWriter(.{ .write_small = .{
            .data = data,
            .len = @intCast(writer.buffered().len),
        } });
    }

    fn sendModeReport(self: *StreamHandler, report: terminal.modes.Report) void {
        var data: termio.Message.WriteReq.Small.Array = undefined;
        var writer: std.Io.Writer = .fixed(&data);
        report.encode(&writer) catch |err| {
            log.err("error encoding mode report err={}", .{err});
            return;
        };
        self.messageWriter(.{ .write_small = .{
            .data = data,
            .len = @intCast(writer.buffered().len),
        } });
    }

    pub fn setMode(self: *StreamHandler, mode: terminal.Mode, enabled: bool) !void {
        // Note: this function doesn't need to grab the render state or
        // terminal locks because it is only called from process() which
        // grabs the lock.

        // If we are setting cursor blinking, we ignore it if we have
        // a default cursor blink setting set. This is a really weird
        // behavior so this comment will go deep into trying to explain it.
        //
        // There are two ways to set cursor blinks: DECSCUSR (CSI _ q)
        // and DEC mode 12. DECSCUSR is the modern approach and has a
        // way to revert to the "default" (as defined by the terminal)
        // cursor style and blink by doing "CSI 0 q". DEC mode 12 controls
        // blinking and is either on or off and has no way to set a
        // default. DEC mode 12 is also the more antiquated approach.
        //
        // The problem is that if the user specifies a desired default
        // cursor blink with `cursor-style-blink`, the moment a running
        // program uses DEC mode 12, the cursor blink can never be reset
        // to the default without an explicit DECSCUSR. But if a program
        // is using mode 12, it is by definition not using DECSCUSR.
        // This makes for somewhat annoying interactions where a poorly
        // (or legacy) behaved program will stop blinking, and it simply
        // never restarts.
        //
        // To get around this, we have a special case where if the user
        // specifies some explicit default cursor blink desire, we ignore
        // DEC mode 12. We allow DECSCUSR to still set the cursor blink
        // because programs using DECSCUSR usually are well behaved and
        // reset the cursor blink to the default when they exit.
        //
        // To be extra safe, users can also add a manual `CSI 0 q` to
        // their shell config when they render prompts to ensure the
        // cursor is exactly as they request.
        if (mode == .cursor_blinking and
            self.terminal.cursor.default_blink != null)
        {
            return;
        }

        // We first always set the raw mode on our mode state.
        self.terminal.modes.set(mode, enabled);

        // And then some modes require additional processing.
        switch (mode) {
            // Just noting here that autorepeat has no effect on
            // the terminal. xterm ignores this mode and so do we.
            // We know about just so that we don't log that it is
            // an unknown mode.
            .autorepeat => {},

            // Schedule a render since we changed colors
            .reverse_colors => self.terminal.flags.dirty.reverse_colors = true,

            // Origin resets cursor pos. This is called whether or not
            // we're enabling or disabling origin mode and whether or
            // not the value changed.
            .origin => self.terminal.setCursorPos(1, 1),

            .enable_left_and_right_margin => if (!enabled) {
                // When we disable left/right margin mode we need to
                // reset the left/right margins.
                self.terminal.scrolling_region.left = 0;
                self.terminal.scrolling_region.right = self.terminal.cols - 1;
            },

            .alt_screen_legacy => {
                try self.terminal.switchScreenMode(.@"47", enabled);
            },

            .alt_screen => {
                try self.terminal.switchScreenMode(.@"1047", enabled);
            },

            .alt_screen_save_cursor_clear_enter => {
                try self.terminal.switchScreenMode(.@"1049", enabled);
            },

            // Mode 1048 is xterm's conditional save cursor depending
            // on if alt screen is enabled or not (at the terminal emulator
            // level). Alt screen is always enabled for us so this just
            // does a save/restore cursor.
            .save_cursor => {
                if (enabled) {
                    self.terminal.saveCursor();
                } else {
                    self.terminal.restoreCursor();
                }
            },

            // Force resize back to the window size
            .enable_mode_3 => {
                const grid_size = self.size.grid();
                self.terminal.resize(
                    self.alloc,
                    .{
                        .cols = grid_size.columns,
                        .rows = grid_size.rows,
                    },
                ) catch |err| {
                    log.err("error updating terminal size: {}", .{err});
                };
            },

            .@"132_column" => {
                try self.terminal.deccolm(
                    self.alloc,
                    if (enabled) .@"132_cols" else .@"80_cols",
                );
                // DECCOLM applies only when mode 40 is set (deccolm
                // enforces it). The grid is then 80 or 132 columns, but
                // the host window has not moved: ask the surface to resize
                // the window to the same column count so the pty, the
                // ConPTY console and CSI 18 t follow the grid. Rows stay.
                //
                // When the user has not allowed programs to resize the
                // window, the grid must not move either: the surface would
                // refuse, leaving a 132-column grid in an 80-column window
                // that wraps every line. Mode 3 (the DECCOLM flag itself)
                // still changes, so the program reads the mode it set.
                if (self.terminal.modes.get(.enable_mode_3) and !self.vt_window_resize_allowed) {
                    const grid_size = self.size.grid();
                    self.terminal.resize(
                        self.alloc,
                        .{ .cols = grid_size.columns, .rows = grid_size.rows },
                    ) catch |err| {
                        log.err("error updating terminal size: {}", .{err});
                    };
                    return;
                }
                if (self.terminal.modes.get(.enable_mode_3)) {
                    self.surfaceMessageWriter(.{ .resize_window = .{
                        .rows = 0,
                        .columns = if (enabled) 132 else 80,
                    } });
                }
            },

            // We need to start a timer to prevent the emulator being hung
            // forever.
            .synchronized_output => {
                if (enabled) self.messageWriter(.{ .start_synchronized_output = {} });
            },

            .linefeed => {
                self.messageWriter(.{ .linefeed_mode = enabled });
            },

            .in_band_size_reports => if (enabled) self.messageWriter(.{
                .size_report = .mode_2048,
            }),

            .report_visibility => if (enabled) self.messageWriter(.{
                .visibility_report = .{
                    .visible = self.terminal.flags.visible,
                    .force = true,
                },
            }),

            // Enabling the mode reports the scheme in use now. The report is
            // forced: a program can reset the mode before the termio thread
            // drains the mailbox, and what was asked for is a report for the
            // enable, not a check of the mode's value when it is written.
            .report_color_scheme => if (enabled) self.messageWriter(.{
                .color_scheme_report = .{ .force = true },
            }),

            .focus_event => if (enabled) self.messageWriter(.{
                .focused = self.terminal.flags.focused,
            }),

            .mouse_event_x10 => {
                if (enabled) {
                    self.terminal.flags.mouse_event = .x10;
                    try self.setMouseShape(.default);
                } else {
                    self.terminal.flags.mouse_event = .none;
                    try self.setMouseShape(.text);
                }
            },
            .mouse_event_normal => {
                if (enabled) {
                    self.terminal.flags.mouse_event = .normal;
                    try self.setMouseShape(.default);
                } else {
                    self.terminal.flags.mouse_event = .none;
                    try self.setMouseShape(.text);
                }
            },
            .mouse_event_button => {
                if (enabled) {
                    self.terminal.flags.mouse_event = .button;
                    try self.setMouseShape(.default);
                } else {
                    self.terminal.flags.mouse_event = .none;
                    try self.setMouseShape(.text);
                }
            },
            .mouse_event_any => {
                if (enabled) {
                    self.terminal.flags.mouse_event = .any;
                    try self.setMouseShape(.default);
                } else {
                    self.terminal.flags.mouse_event = .none;
                    try self.setMouseShape(.text);
                }
            },

            .mouse_format_utf8 => self.terminal.flags.mouse_format = if (enabled) .utf8 else .x10,
            .mouse_format_sgr => self.terminal.flags.mouse_format = if (enabled) .sgr else .x10,
            .mouse_format_urxvt => self.terminal.flags.mouse_format = if (enabled) .urxvt else .x10,
            .mouse_format_sgr_pixels => self.terminal.flags.mouse_format = if (enabled) .sgr_pixels else .x10,

            else => {},
        }
    }

    inline fn startHyperlink(self: *StreamHandler, uri: []const u8, id: ?[]const u8) !void {
        try self.terminal.screens.active.startHyperlink(uri, id);
    }

    pub inline fn endHyperlink(self: *StreamHandler) !void {
        self.terminal.screens.active.endHyperlink();
    }

    pub fn deviceAttributes(
        self: *StreamHandler,
        req: terminal.DeviceAttributeReq,
    ) !void {
        // For the below, we quack as a VT220. We don't quack as
        // a 420 because we don't support DCS sequences.
        switch (req) {
            .primary => self.messageWriter(.{
                // 62 = Level 2 conformance
                //  4 = Sixel graphics, omitted while image storage is off
                // 22 = Color text
                // 52 = Clipboard access
                .write_stable = if (self.image_storage_limit > 0)
                    if (self.clipboard_write != .deny)
                        "\x1B[?62;4;22;52c"
                    else
                        "\x1B[?62;4;22c"
                else if (self.clipboard_write != .deny)
                    "\x1B[?62;22;52c"
                else
                    "\x1B[?62;22c",
            }),

            .secondary => self.messageWriter(.{
                .write_stable = "\x1B[>1;10;0c",
            }),

            // DA3 (DECRPTUI): a DCS frame carrying the eight-hex unit
            // id. The frame belongs to the terminal library's encoder, so
            // that is what is called: a second copy of it here would be
            // free to drift, and it already did once on the colour
            // queries. `writeReq` copies out of the stack buffer.
            .tertiary => {
                var buf: [32]u8 = undefined;
                var writer: std.Io.Writer = .fixed(&buf);
                try (terminal.device_attributes.Tertiary{}).encode(&writer);
                const msg = try termio.Message.writeReq(self.alloc, writer.buffered());
                self.messageWriter(msg);
            },
        }
    }

    /// The cursor position for a CPR/DECXCPR report, honoring origin mode
    /// (relative to the scrolling region when DECOM is set).
    fn cursorReportPos(self: *StreamHandler) struct { x: usize, y: usize } {
        return if (self.terminal.modes.get(.origin)) .{
            .x = self.terminal.screens.active.cursor.x -| self.terminal.scrolling_region.left,
            .y = self.terminal.screens.active.cursor.y -| self.terminal.scrolling_region.top,
        } else .{
            .x = self.terminal.screens.active.cursor.x,
            .y = self.terminal.screens.active.cursor.y,
        };
    }

    pub fn deviceStatusReport(
        self: *StreamHandler,
        req: terminal.device_status.Request,
    ) !void {
        switch (req) {
            .operating_status => self.messageWriter(.{ .write_stable = "\x1B[0n" }),

            .cursor_position => {
                const pos = self.cursorReportPos();

                // Response always is at least 4 chars, so this leaves the
                // remainder for the row/column as base-10 numbers. This
                // will support a very large terminal.
                //
                // This emits exactly `ESC [ <row> ; <col> R`, the shortest
                // legal CSI 6 n reply. If a reader ever sees a longer
                // payload before the `R`, the extra bytes are not from
                // here -- see #367 for the investigation. Note that the
                // mode 2048 in-band size report (`size_report.zig`) ends
                // in `t`, not `R`, and may precede this one.
                var msg: termio.Message = .{ .write_small = .{} };
                const resp = try std.mem.print(&msg.write_small.data, "\x1B[{};{}R", .{
                    pos.y + 1,
                    pos.x + 1,
                });
                msg.write_small.len = @intCast(resp.len);

                self.messageWriter(msg);
            },

            // DECXCPR: extended cursor position adds a page number. Ghostty has
            // no page memory, so the page is always 1.
            .cursor_position_extended => {
                const pos = self.cursorReportPos();

                var msg: termio.Message = .{ .write_small = .{} };
                const resp = try std.mem.print(&msg.write_small.data, "\x1B[?{};{};1R", .{
                    pos.y + 1,
                    pos.x + 1,
                });
                msg.write_small.len = @intCast(resp.len);

                self.messageWriter(msg);
            },

            .color_scheme => self.messageWriter(.{ .color_scheme_report = .{ .force = true } }),

            .visibility => self.messageWriter(.{ .visibility_report = .{
                .visible = self.terminal.flags.visible,
                .force = true,
            } }),
        }
    }

    pub inline fn decaln(self: *StreamHandler) !void {
        try self.terminal.decaln();
    }

    pub inline fn saveCursor(self: *StreamHandler) !void {
        self.terminal.saveCursor();
    }

    pub inline fn restoreCursor(self: *StreamHandler) !void {
        self.terminal.restoreCursor();
    }

    pub fn enquiry(self: *StreamHandler) !void {
        log.debug("sending enquiry response={s}", .{self.enquiry_response});
        const msg = try termio.Message.writeReq(self.alloc, self.enquiry_response);
        self.messageWriter(msg);
    }

    fn configureCharset(
        self: *StreamHandler,
        slot: terminal.CharsetSlot,
        set: terminal.Charset,
    ) void {
        self.terminal.configureCharset(slot, set);
    }

    pub fn fullReset(
        self: *StreamHandler,
    ) !void {
        self.terminal.fullReset();
        try self.setMouseShape(.text);

        // Full reset clears Kitty clipboard session grants.
        self.kitty_clipboard_grants.deinit(self.alloc);
        self.kitty_clipboard_grants = .{};

        // Reset resets our palette so we report it for mode 2031.
        self.messageWriter(.{ .color_scheme_report = .{ .force = false } });

        // Clear the progress bar
        self.progressReport(.{ .state = .remove });

        // A full reset removes every program status record. DECSTR is a
        // different action and never reaches here.
        self.programStatusEvent(.reset);
    }

    /// Record a Kitty clipboard protocol session grant so future
    /// requests with this password skip the permission prompt.
    pub fn kittyClipboardGrant(
        self: *StreamHandler,
        pw: []const u8,
        dir: terminal.kitty.clipboard.Grants.Direction,
    ) error{OutOfMemory}!void {
        try self.kitty_clipboard_grants.grant(self.alloc, pw, dir, false);
    }

    pub fn queryKittyKeyboard(self: *StreamHandler) !void {
        log.debug("querying kitty keyboard mode", .{});
        var data: termio.Message.WriteReq.Small.Array = undefined;
        const resp = try std.mem.print(&data, "\x1b[?{}u", .{
            self.terminal.screens.active.kitty_keyboard.current().int(),
        });

        self.messageWriter(.{
            .write_small = .{
                .data = data,
                .len = @intCast(resp.len),
            },
        });
    }

    pub fn reportXtversion(
        self: *StreamHandler,
    ) !void {
        log.debug("reporting XTVERSION: ghostty {s}", .{build_config.version_string});
        var buf: [288]u8 = undefined;
        const resp = try std.mem.print(
            &buf,
            "\x1BP>|{s} {s}\x1B\\",
            .{
                "ghostty",
                build_config.version_string,
            },
        );
        const msg = try termio.Message.writeReq(self.alloc, resp);
        self.messageWriter(msg);
    }

    //-------------------------------------------------------------------------
    // OSC

    fn windowTitle(self: *StreamHandler, title: []const u8) !void {
        var buf: [256]u8 = undefined;
        if (title.len >= buf.len) {
            log.warn("change title requested larger than our buffer size, ignoring", .{});
            return;
        }

        // Set the title on the terminal state. We ignore any errors since
        // we can continue to operate just fine without it.
        self.terminal.setTitle(title) catch |err| {
            log.warn("error setting title in terminal state: {}", .{err});
        };

        @memcpy(buf[0..title.len], title);
        buf[title.len] = 0;

        // Special handling for the empty title. We treat the empty title
        // as resetting to as if we never saw a title. Other terminals
        // behave this way too (e.g. iTerm2).
        if (title.len == 0) {
            // If we have a pwd then we set the title as the pwd else
            // we just set it to blank.
            if (self.terminal.getPwd()) |pwd| pwd: {
                if (pwd.len >= buf.len) break :pwd;
                @memcpy(buf[0..pwd.len], pwd);
                buf[pwd.len] = 0;
            }

            self.surfaceMessageWriter(.{ .set_title = buf });
            self.seen_title = false;
            return;
        }

        self.seen_title = true;
        self.surfaceMessageWriter(.{ .set_title = buf });
    }

    fn titlePush(self: *StreamHandler, value: u16) !void {
        try self.terminal.pushTitle(value);
    }

    fn titlePop(self: *StreamHandler, value: u16) !void {
        if (!try self.terminal.popTitle(value)) return;
        try self.windowTitle(self.terminal.getTitle() orelse "");
    }

    inline fn setMouseShape(
        self: *StreamHandler,
        shape: terminal.MouseShape,
    ) !void {
        // Avoid changing the shape if it is already set to avoid excess
        // cross-thread messaging.
        if (self.terminal.mouse_shape == shape) return;

        self.terminal.mouse_shape = shape;
        self.surfaceMessageWriter(.{ .set_mouse_shape = shape });
    }

    /// Push the mouse shape to the surface without the dedupe `setMouseShape`
    /// does. A restart resets `terminal.mouse_shape` to `.text` itself, so the
    /// field comparison cannot tell it whether the apprt is still showing the
    /// dead child's shape; this pushes unconditionally. It also must not go
    /// through `surfaceMessageWriter`, which assumes the renderer mutex is
    /// held and unlocks/relocks on a full mailbox (a UI-thread caller holds
    /// no such lock). A full mailbox drops the message: the next OSC 22 from
    /// the new child derives the shape again.
    pub fn pushMouseShape(self: *StreamHandler, shape: terminal.MouseShape) void {
        _ = self.surface_mailbox.push(
            .{ .set_mouse_shape = shape },
            .{ .instant = {} },
        );
    }

    fn clipboardContents(self: *StreamHandler, kind: u8, data: []const u8) !void {
        // Note: we ignore the "kind" field and always use the standard clipboard.
        // iTerm also appears to do this but other terminals seem to only allow
        // certain. Let's investigate more.

        const clipboard_type: apprt.Clipboard = switch (kind) {
            'c' => .standard,
            's' => .selection,
            'p' => .primary,
            else => .standard,
        };

        // Get clipboard contents
        if (data.len == 1 and data[0] == '?') {
            self.surfaceMessageWriter(.{ .clipboard_read = clipboard_type });
            return;
        }

        // Write clipboard contents
        self.surfaceMessageWriter(.{
            .clipboard_write = .{
                .req = try apprt.surface.Message.WriteReq.init(
                    self.alloc,
                    data,
                ),
                .clipboard_type = clipboard_type,
            },
        });
    }

    /// Handle one Kitty clipboard protocol (OSC 5522) packet.
    fn kittyClipboard(
        self: *StreamHandler,
        v: terminal.osc.Command.KittyClipboardProtocol,
    ) error{ OutOfMemory, WriteFailed }!void {
        const kitty_clipboard = terminal.kitty.clipboard;

        // Decode and validate the metadata. Malformed structure drops
        // the packet without a response. Invalid decoded text on a write
        // data or alias packet aborts an in-flight transaction.
        var arena: std.heap.ArenaAllocator = .init(self.alloc);
        defer arena.deinit();
        const meta = (kitty_clipboard.Metadata.parse(
            arena.allocator(),
            v.metadata,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidValue => {
                const state = self.kitty_clipboard_write orelse return;
                switch (kitty_clipboard.Metadata.operation(v.metadata) orelse return) {
                    .wdata, .walias => try self.kittyClipboardWriteFinish(
                        state,
                        .EINVAL,
                        v.terminator,
                    ),
                    .read, .write => {},
                }
                return;
            },
        }) orelse return;

        switch (meta.op) {
            .read => try self.kittyClipboardRead(
                &meta,
                v.payload orelse "",
                v.terminator,
            ),

            .write => try self.kittyClipboardWriteBegin(
                &meta,
                v.terminator,
            ),

            .wdata => try self.kittyClipboardWriteData(
                &meta,
                v.payload orelse "",
                v.terminator,
            ),

            .walias => try self.kittyClipboardWriteAlias(
                &meta,
                v.payload orelse "",
                v.terminator,
            ),
        }
    }

    fn kittyClipboardRead(
        self: *StreamHandler,
        meta: *const terminal.kitty.clipboard.Metadata,
        payload: []const u8,
        terminator: terminal.osc.Terminator,
    ) !void {
        const kitty_clipboard = terminal.kitty.clipboard;

        // Everything about the request, including the request struct
        // itself, lives in a single arena that crosses to the surface
        // thread, which owns it from the moment the message is sent.
        var arena: std.heap.ArenaAllocator = .init(self.alloc);
        errdefer arena.deinit();
        const alloc = arena.allocator();

        // The payload is the requested MIME list. A read request with
        // an undecodable payload is dropped without any response,
        // matching kitty.
        const decoded = kitty_clipboard.Payload.init(
            alloc,
            payload,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => {
                arena.deinit();
                return;
            },
        };
        if (!decoded.isValidUtf8()) {
            arena.deinit();
            return;
        }

        // The targets type ('.') asks for the listing of available
        // types rather than data. Requested types beyond the cap are
        // dropped and simply never served, which is how the protocol
        // reports an unavailable type anyway.
        var mimes_buf: [kitty_clipboard.max_read_mimes][]const u8 = undefined;
        var mimes_len: usize = 0;
        var list = false;
        var it = decoded.mimeIterator();
        while (it.next()) |mime| {
            if (std.mem.eql(u8, mime, kitty_clipboard.targets_mime)) {
                list = true;
                continue;
            }
            if (mimes_len == mimes_buf.len) continue;
            mimes_buf[mimes_len] = mime;
            mimes_len += 1;
        }

        // Per the spec a password without a name is no password. A
        // stored session grant for it lets the surface skip its
        // permission prompt.
        const pw: []const u8 = if (meta.name.len > 0) meta.pw else "";
        const granted = self.kittyClipboardReadGranted(pw, mimes_len);

        const req = try alloc.create(apprt.ClipboardRequest.KittyRead);
        const mimes = try alloc.alloc([:0]const u8, mimes_len);
        for (mimes_buf[0..mimes_len], mimes) |src, *dst| {
            dst.* = try alloc.dupeSentinel(u8, src, 0);
        }
        const id = try alloc.dupe(u8, meta.id);
        const pw_owned = try alloc.dupe(u8, pw);
        const name_owned = try alloc.dupeSentinel(u8, meta.name, 0);
        req.* = .{
            // The arena must be copied in last so it tracks every
            // allocation above.
            .arena = arena,
            .location = switch (meta.loc) {
                .primary => .primary,
                else => .standard,
            },
            .mimes = mimes,
            .list = list,
            .id = id,
            .pw = pw_owned,
            .name = name_owned,
            .granted = granted,
            .terminator = terminator,
        };

        self.surfaceMessageWriter(.{ .kitty_clipboard_read = req });
    }

    /// Whether a session grant covers a read request, consuming
    /// one-time grants. A prompt-exempt request never consults the
    /// grants: consuming a one-time paste password on a listing would
    /// burn the grant before the follow-up data read.
    fn kittyClipboardReadGranted(
        self: *StreamHandler,
        pw: []const u8,
        mimes_len: usize,
    ) bool {
        if (terminal.kitty.clipboard.readPromptExempt(mimes_len)) return false;
        return self.kitty_clipboard_grants.use(self.alloc, pw, .read);
    }

    /// Begin a Kitty clipboard write transaction (type=write).
    fn kittyClipboardWriteBegin(
        self: *StreamHandler,
        meta: *const terminal.kitty.clipboard.Metadata,
        terminator: terminal.osc.Terminator,
    ) error{ OutOfMemory, WriteFailed }!void {
        // A new write silently replaces any in-flight transaction.
        self.kittyClipboardWriteAbort();

        // A write denied by policy can never succeed, so fail the
        // transaction up front instead of spooling data we'd only
        // throw away. Later wdata packets are ignored.
        if (self.clipboard_write == .deny) {
            log.info("application attempted to write clipboard, but 'clipboard-write' is set to deny", .{});
            try self.kittyClipboardWriteStatus(
                .EPERM,
                meta.id,
                terminator,
            );
            return;
        }

        const state = try self.alloc.create(terminal.kitty.clipboard.WriteState);
        errdefer self.alloc.destroy(state);
        state.* = try .init(self.alloc, meta, .{
            .max_size = self.clipboard_write_limit,
        });
        self.kitty_clipboard_write = state;
    }

    /// Accumulate one wdata chunk, or commit the transaction when the
    /// chunk carries no MIME type.
    fn kittyClipboardWriteData(
        self: *StreamHandler,
        meta: *const terminal.kitty.clipboard.Metadata,
        payload: []const u8,
        terminator: terminal.osc.Terminator,
    ) error{ OutOfMemory, WriteFailed }!void {
        // Data without a transaction is silently ignored, matching
        // kitty.
        const state = self.kitty_clipboard_write orelse return;

        // A wdata packet without a MIME type commits the transaction.
        if (meta.mime.len == 0) return self.kittyClipboardWriteCommit(
            state,
            terminator,
        );

        state.data(
            self.alloc,
            meta,
            payload,
        ) catch |err| switch (err) {
            // Failing to spool matches kitty's EIO for a failed buffer write.
            error.OutOfMemory => {
                try self.kittyClipboardWriteFinish(
                    state,
                    .EIO,
                    terminator,
                );
                return error.OutOfMemory;
            },

            // Data over the write limit aborts the transaction and is
            // reported to the client.
            error.TooLarge => try self.kittyClipboardWriteFinish(
                state,
                .EFBIG,
                terminator,
            ),

            // An invalid base64 payload stream aborts the transaction.
            error.Invalid => try self.kittyClipboardWriteFinish(
                state,
                .EINVAL,
                terminator,
            ),
        };
    }

    /// Register aliases from a walias packet.
    fn kittyClipboardWriteAlias(
        self: *StreamHandler,
        meta: *const terminal.kitty.clipboard.Metadata,
        payload: []const u8,
        terminator: terminal.osc.Terminator,
    ) error{ OutOfMemory, WriteFailed }!void {
        // Aliases without a transaction are silently ignored. Once a
        // transaction exists, a missing target MIME type is invalid and
        // aborts the transaction.
        const state = self.kitty_clipboard_write orelse return;
        if (meta.mime.len == 0) return self.kittyClipboardWriteFinish(
            state,
            .EINVAL,
            terminator,
        );

        state.alias(
            self.alloc,
            meta,
            payload,
        ) catch |err| switch (err) {
            error.OutOfMemory => {
                try self.kittyClipboardWriteFinish(
                    state,
                    .EIO,
                    terminator,
                );
                return error.OutOfMemory;
            },

            // An undecodable alias payload aborts the transaction.
            error.Invalid => try self.kittyClipboardWriteFinish(
                state,
                .EINVAL,
                terminator,
            ),
        };
    }

    /// Commit the transaction: resolve the final contents and forward
    /// them to the surface thread, which owns policy, any permission
    /// prompt, the clipboard write itself, and the final reply.
    fn kittyClipboardWriteCommit(
        self: *StreamHandler,
        state: *terminal.kitty.clipboard.WriteState,
        terminator: terminal.osc.Terminator,
    ) error{ OutOfMemory, WriteFailed }!void {
        self.kittyClipboardWriteSend(
            state,
            terminator,
        ) catch |err| switch (err) {
            error.OutOfMemory => {
                try self.kittyClipboardWriteFinish(
                    state,
                    .EIO,
                    terminator,
                );
                return error.OutOfMemory;
            },

            // The last MIME type's payload stream was not correctly
            // padded, which aborts the transaction.
            error.Invalid => return try self.kittyClipboardWriteFinish(
                state,
                .EINVAL,
                terminator,
            ),
        };

        // The transaction is complete; the surface owns the reply.
        self.kittyClipboardWriteAbort();
    }

    fn kittyClipboardWriteSend(
        self: *StreamHandler,
        state: *terminal.kitty.clipboard.WriteState,
        terminator: terminal.osc.Terminator,
    ) error{ OutOfMemory, Invalid }!void {
        const committed = try state.commit(self.alloc);
        defer committed.deinit(self.alloc);

        // Per the spec a password without a name is no password. A
        // stored session grant for it lets the surface skip its
        // permission prompt.
        const pw: []const u8 = if (committed.name.len > 0) committed.pw else "";
        const granted = self.kitty_clipboard_grants.use(self.alloc, pw, .write);

        // Everything about the request, including the request struct
        // itself, lives in a single arena that crosses to the surface
        // thread, which owns it from the moment the message is sent.
        var arena: std.heap.ArenaAllocator = .init(self.alloc);
        errdefer arena.deinit();
        const alloc = arena.allocator();

        const req = try alloc.create(apprt.ClipboardRequest.KittyWrite);
        const contents = try alloc.alloc(
            apprt.ClipboardContent,
            committed.contents.len,
        );
        for (committed.contents, contents) |src, *dst| dst.* = .{
            .mime = try alloc.dupeSentinel(u8, src.mime, 0),
            .data = try alloc.dupeSentinel(u8, src.data, 0),
        };
        const id = try alloc.dupe(u8, committed.id);
        const pw_owned = try alloc.dupe(u8, pw);
        const name_owned = try alloc.dupeSentinel(u8, committed.name, 0);
        req.* = .{
            // The arena must be copied in last so it tracks every
            // allocation above.
            .arena = arena,
            .location = switch (committed.loc) {
                .primary => .primary,
                else => .standard,
            },
            .contents = contents,
            .id = id,
            .pw = pw_owned,
            .name = name_owned,
            .granted = granted,
            .terminator = terminator,
        };

        self.surfaceMessageWriter(.{ .kitty_clipboard_write = req });
    }

    /// Answer the write transaction with its final status and drop it.
    /// The id echoed is the one from the transaction's opening write
    /// packet, matching kitty.
    fn kittyClipboardWriteFinish(
        self: *StreamHandler,
        state: *const terminal.kitty.clipboard.WriteState,
        status: terminal.kitty.clipboard.Status,
        terminator: terminal.osc.Terminator,
    ) error{ OutOfMemory, WriteFailed }!void {
        defer self.kittyClipboardWriteAbort();
        try self.kittyClipboardWriteStatus(status, state.id, terminator);
    }

    /// Reply to a write transaction with a single status packet.
    fn kittyClipboardWriteStatus(
        self: *StreamHandler,
        status: terminal.kitty.clipboard.Status,
        id: []const u8,
        terminator: terminal.osc.Terminator,
    ) error{ OutOfMemory, WriteFailed }!void {
        var stream: std.Io.Writer.Allocating = .init(self.alloc);
        defer stream.deinit();
        try (terminal.kitty.clipboard.Response{
            .op = .write,
            .status = status,
            .id = id,
            .terminator = terminator,
        }).encode(&stream.writer);
        self.messageWriter(.{ .write_alloc = .{
            .alloc = self.alloc,
            .data = try stream.toOwnedSlice(),
        } });
    }

    /// Drop any in-flight write transaction without responding.
    pub fn kittyClipboardWriteAbort(self: *StreamHandler) void {
        if (self.kitty_clipboard_write) |state| {
            state.deinit(self.alloc);
            self.alloc.destroy(state);
            self.kitty_clipboard_write = null;
        }
    }

    fn semanticPrompt(
        self: *StreamHandler,
        cmd: Stream.Action.SemanticPrompt,
    ) !void {
        switch (cmd.action) {
            .end_input_start_output => {
                self.surfaceMessageWriter(.start_command);
            },

            .end_command => {
                // The specification seems to not specify the type but
                // other terminals accept 32-bits, but exit codes are really
                // bytes, so we just do our best here.
                const code: u8 = code: {
                    const raw: i32 = cmd.readOption(.exit_code) orelse 0;
                    break :code std.math.cast(u8, raw) orelse 1;
                };

                self.surfaceMessageWriter(.{ .stop_command = code });
            },

            .end_prompt_start_input => {
                self.surfaceMessageWriter(.prompt_input);
            },

            // A new shell prompt ends every working and blocked program
            // status record. Shells start one with A, with N, or with a
            // primary P alone (Ghostty's zsh integration once a theme
            // rebuilt PS1, bash under ble.sh), as upstream reads them. A
            // secondary, right or continuation P is the same prompt going
            // on. The terminal still handles the marks themselves below.
            .fresh_line_new_prompt,
            .new_command,
            => self.programStatusEvent(.prompt_start),
            .prompt_start => switch (cmd.readOption(.prompt_kind) orelse .initial) {
                .initial => self.programStatusEvent(.prompt_start),
                .right, .continuation, .secondary => {},
            },

            // Handled by Terminal, no special handling by us
            .end_prompt_start_input_terminate_eol,
            .fresh_line,
            => {},
        }

        // We do this last so failures are still processed correctly
        // above.
        try self.terminal.semanticPrompt(cmd);
    }

    /// Adopt a directory a child reported.
    ///
    /// Three sequences land here and the action does not say which: OSC 7
    /// (a file:// URL), OSC 9;9 (a raw path) and OSC 7777 (a raw path out of
    /// the prompt report). The parameter is named `url` because the action's
    /// field is, and it is only a URL on the first of those, so the warnings
    /// below name the set rather than guessing. The value may arrive wrapped
    /// in double quotes (conhost synthesizes OSC 9;9 that way); that is
    /// unwrapped first, so every arm below works on the bare path.
    fn reportPwd(self: *StreamHandler, url: []const u8) !void {
        // conhost wraps the path in double quotes when it synthesizes
        // OSC 9;9 itself (`ESC]9;9;"C:\dir"BEL`), one pair at every
        // PowerShell prompt. A Windows path cannot contain a double quote,
        // so a value that both starts and ends with one is always the
        // wrapper and never the directory's own name: strip exactly one
        // pair, before every arm, so the quoted form takes the same road
        // as the raw one -- through the Windows-arm checks and the dedupe,
        // neither of which the wrapper may bypass. (The one value this
        // could misread is a POSIX directory both starting and ending with
        // a quote at its root; parity with the shells that emit the
        // wrapper wins.)
        const pwd = if (url.len >= 2 and url[0] == '"' and url[url.len - 1] == '"')
            url[1 .. url.len - 1]
        else
            url;

        // Special handling for the empty URL. We treat the empty URL
        // as resetting the pwd as if we never saw a pwd. I can't find any
        // other terminal that does this but it seems like a reasonable
        // behavior that enables some useful features. For example, the macOS
        // proxy icon can be hidden when a program reports it doesn't know
        // the pwd rather than showing a stale pwd.
        if (pwd.len == 0) {
            // Blank value can never fail because no allocs happen.
            self.terminal.setPwd("") catch unreachable;

            // If we haven't seen a title, we're using the pwd as our title.
            // Set it to blank which will reset our title behavior.
            if (!self.seen_title) {
                try self.windowTitle("");
                assert(!self.seen_title);
            }

            // Report the change.
            self.surfaceMessageWriter(.{ .pwd_change = .{ .stable = "" } });
            return;
        }

        // A Windows-native shell reports a raw path, not a URL: cmd has no way
        // to build one (its `PROMPT $p` token expands to `C:\dir` and nothing
        // else), and the PowerShell integration follows suit on OSC 9;9. There
        // is no scheme to check and no POSIX translation applies -- but a raw
        // path can still name a host, in the `\\server\` prefix, and that host
        // gets the same locality check the URL arm gives its own. A reported
        // cwd is spawned into, and Windows authenticates to whatever server a
        // UNC directory names, so adopting a remote one on the strength of
        // bytes alone would let anything writing to the pty pick who receives
        // the user's credentials.
        if (comptime builtin.target.os.tag == .windows) {
            if (internal_os.posix_path.isWindowsAbsolute(pwd)) {
                const host = internal_os.posix_path.pathHost(pwd) catch {
                    log.warn("reported pwd (OSC 7/9;9/7777) names no directory we can use", .{});
                    return;
                };
                switch (host) {
                    .local => {},
                    .server => |name| if (!internal_os.posix_path.hostIsLocal(name)) {
                        log.warn("reported pwd (OSC 7/9;9/7777) UNC host ({s}) must be local", .{name});
                        return;
                    },
                }
                return self.setPwdReported(pwd);
            }
        }

        // Attempt to parse this file-style URI using options appropriate
        // for this OSC 7 context (e.g. kitty-shell-cwd expects the full,
        // unencoded path).
        const uri: std.Uri = internal_os.uri.parse(pwd, .{
            .mac_address = comptime builtin.target.os.tag != .macos,
            .raw_path = std.mem.startsWith(u8, pwd, "kitty-shell-cwd://"),
        }) catch |e| {
            log.warn("invalid url in reported pwd (OSC 7/9;9/7777): {}", .{e});
            return;
        };

        if (!std.mem.eql(u8, "file", uri.scheme) and
            !std.mem.eql(u8, "kitty-shell-cwd", uri.scheme))
        {
            log.warn("reported pwd (OSC 7/9;9/7777) scheme must be file or kitty-shell-cwd, got: {s}", .{uri.scheme});
            return;
        }

        // Every Windows surface is one we spawned ourselves, so the host is as
        // local as it gets -- skip the check (the same trust basis ghostty
        // applies to its own ssh sessions). What the surface kind decides on
        // Windows is the translation below, not whether we listen at all.
        if (comptime builtin.target.os.tag != .windows) {
            var host_buffer: [std.Io.net.HostName.max_len]u8 = undefined;
            const host = osc7Host(uri, &host_buffer) catch |err| switch (err) {
                error.UriMissingHost => {
                    log.warn("OSC 7 uri must contain a hostname: {}", .{err});
                    return;
                },
                error.NameTooLong => {
                    log.warn("failed to get full hostname for OSC 7 validation: {}", .{err});
                    return;
                },
            };

            // OSC 7 is a little sketchy because anyone can send any value from
            // any host (such an SSH session). The best practice terminals follow
            // is to valid the hostname to be local.
            const host_valid = internal_os.hostname.isLocal(host) catch |err| switch (err) {
                error.PermissionDenied,
                error.Unexpected,
                => {
                    log.warn("failed to get hostname for OSC 7 validation: {}", .{err});
                    return;
                },
            };
            if (!host_valid) {
                log.warn("OSC 7 host ({s}) must be local", .{host});
                return;
            }
        }

        // We need the raw path, which might require unescaping. We try to
        // avoid making any heap allocations by using the stack first.
        var arena_alloc: std.heap.ArenaAllocator = .init(self.alloc);
        var stack_alloc_buf: [1024]u8 = undefined;
        var stack_alloc: std.heap.BufferFirstAllocator = .init(&stack_alloc_buf, arena_alloc.allocator());
        defer arena_alloc.deinit();
        // One allocator for the path and its translation: `reported` lives in
        // the same buffer-first arena as `path`.
        const salloc = stack_alloc.allocator();
        const path = try uri.path.toRawMaybeAlloc(salloc);

        // On Windows the URL path is in the reporting shell's own vocabulary;
        // translate it to its Windows form so the title and inherited cwd are
        // usable. Which translator depends on the surface kind: a POSIX
        // emulation reports a POSIX path (WSL UNC vs MSYS2/Cygwin install
        // root), while a native shell reports `/c:/dir`, already Windows-shaped
        // once the URI's own path root is dropped. `reported` shares `path`'s
        // stack-fallback arena, and setPwd/WriteReq copy synchronously, so the
        // lifetime matches the untranslated path.
        const reported = if (comptime builtin.target.os.tag == .windows)
            (if (self.osc7) |ctx| switch (ctx) {
                .wsl => |w| internal_os.posix_path.wslToWindows(salloc, path, w.distro),
                .rooted => |r| internal_os.posix_path.rootedToWindows(salloc, path, r.install_root),
            } else internal_os.posix_path.uriPathToWindows(salloc, path)) catch |err| {
                log.warn("reported pwd (OSC 7/9;9/7777) path translation failed: {}", .{err});
                return;
            }
        else
            path;

        return self.setPwdReported(reported);
    }

    /// Whether `path` can be a directory name at all, as opposed to bytes a
    /// program wrote to the pty hoping we would render them.
    ///
    /// Three rules, and they are not the same rule:
    ///
    /// NUL is refused everywhere. No filesystem admits it, and it is the one
    /// byte that makes the two sides of the C ABI disagree: the slice keeps
    /// its full length while `[*:0]const u8` truncates, so the app runtime
    /// acts on a prefix of what the terminal believes.
    ///
    /// Invalid UTF-8 is refused everywhere. An unpaired surrogate or a stray
    /// C1 byte survives to the ABI and comes back as U+FFFD on the other
    /// side -- the same two-readings-of-one-value problem as NUL, arriving
    /// by a different road. This is the half that makes the claim of parity
    /// with the OSC 7777 parser true: that parser validates UTF-8 too.
    ///
    /// The remaining C0 and DEL are refused ONLY on Windows, where Win32
    /// cannot create such a directory, so a report containing one is
    /// necessarily a fabrication. On a POSIX filesystem every byte but NUL
    /// and `/` is a legal filename character: refusing `/tmp/a<TAB>b` there
    /// would discard a real directory and -- worse -- leave the terminal
    /// confidently holding the PREVIOUS one, which then seeds new tabs and
    /// resolves relative paths. A hostile newline on POSIX is a real but
    /// lesser problem, and it belongs to whatever renders the value, not to
    /// the record of where the shell is.
    fn isPlausiblePwd(path: []const u8) bool {
        if (!std.unicode.utf8ValidateSlice(path)) return false;
        for (path) |b| {
            if (b == 0) return false;
            if (comptime builtin.target.os.tag == .windows) {
                if (b < 0x20 or b == 0x7f) return false;
            }
        }
        return true;
    }

    /// Commit a fully-resolved pwd: the terminal's own state, the surface
    /// notification, and the title when no shell has claimed one. Shared by
    /// every arm of `reportPwd` so a raw Windows path and a translated URL
    /// land identically.
    fn setPwdReported(self: *StreamHandler, reported: []const u8) !void {
        // A directory is bytes off the pty, and nothing upstream of here
        // filters them. The VT parser drops raw C0, but an OSC 7 URL is
        // percent-decoded AFTER that, so `%0A`, `%1B` and `%07` arrive as
        // real bytes; the parse table admits DEL and C1 as payload, so an
        // OSC 9;9 path needs no encoding trick at all. This is the one
        // funnel every reporting arm reaches -- the raw Windows path, the
        // translated URL and OSC 7777 -- so the rule lands on all of them.
        //
        // Checked BEFORE the debug log, so the bytes this refuses are not
        // the ones written to a log sink.
        if (!isPlausiblePwd(reported)) {
            // Once per surface: the dedupe below cannot suppress this,
            // because a refused path never becomes the known one, and a
            // shell that reports one does so at every prompt forever.
            if (!self.pwd_refused) {
                self.pwd_refused = true;
                log.warn("ignoring reported pwd: not a plausible directory name", .{});
            }
            return;
        }

        log.debug("terminal pwd: {s}", .{reported});

        // One prompt reports its directory three times: OSC 7 and OSC 9;9
        // both carry it and OSC 7777 carries it again. Only the first is
        // news. Each of the others otherwise costs a copy, a heap
        // allocation and a cross-thread message to tell the surface a value
        // it already holds, plus a second cross-thread message and a
        // 256-byte title buffer to set the title to what it already says.
        //
        // The return is whole-function, following `setMouseShape` in this
        // file, because the title needs nothing either: the only title this
        // function ever sets is the one derived from the pwd, so an
        // unchanged pwd is an unchanged title. A title an application set
        // stops us anyway (`seen_title`), and the one thing that can clear
        // `seen_title` behind our back -- an empty OSC 0/2 -- already
        // re-derives the title from the pwd itself.
        //
        // It also stops a directory too long to be a title from re-logging
        // its refusal on every prompt, forever, for a user standing in a
        // deep tree: it is refused once per directory now.
        //
        // `pwd_reported` rather than the pwd alone, because the pwd slot is
        // pre-seeded at spawn without a surface message. See its docs.
        const known = self.terminal.getPwd();
        if (self.pwd_reported and
            known != null and
            std.mem.eql(u8, known.?, reported)) return;
        self.pwd_reported = true;

        try self.terminal.setPwd(reported);

        // Report it to the surface. If creating our write request fails
        // then we just ignore it.
        if (apprt.surface.Message.WriteReq.init(self.alloc, reported)) |req| {
            self.surfaceMessageWriter(.{ .pwd_change = req });
        } else |err| {
            log.warn("error notifying surface of pwd change err={}", .{err});
        }

        // If we haven't seen a title, use our pwd as the title. The reset
        // after the call is load-bearing: `windowTitle` sets `seen_title`,
        // and a title we derived ourselves must not count as one an
        // application set, or the window would stop tracking the folder.
        if (!self.seen_title) {
            try self.windowTitle(reported);
            self.seen_title = false;
        }
    }

    fn colorOperation(
        self: *StreamHandler,
        op: terminal.osc.color.Operation,
        requests: *const terminal.osc.color.List,
        terminator: terminal.osc.Terminator,
    ) !void {
        // We'll need op one day if we ever implement reporting special colors.
        _ = op;

        // return early if there is nothing to do
        if (requests.count() == 0) return;

        // One OSC can carry a few hundred queries, and each one adds around
        // thirty bytes of reply. A fixed reply buffer meant an ordinary
        // full palette query failed the whole sequence partway through: no
        // reply at all, after any sets in the same OSC had already been
        // applied. The reply grows on demand instead, up to
        // `color_report_limit`; past that we stop answering rather than
        // keep buffering whatever the caller asks us to.
        var response: std.Io.Writer.Allocating = .init(self.alloc);
        defer response.deinit();
        var refused_queries: usize = 0;

        var it = requests.constIterator(0);
        while (it.next()) |req| {
            switch (req.*) {
                .set => |set| {
                    switch (set.target) {
                        .palette => |i| {
                            self.terminal.flags.dirty.palette = true;
                            self.terminal.colors.palette.set(i, set.color);
                        },
                        .dynamic => |dynamic| switch (dynamic) {
                            .foreground => {
                                self.terminal.colors.foreground.set(set.color);
                                self.rederiveReplyColors();
                            },
                            .background => {
                                self.terminal.colors.background.set(set.color);
                                self.rederiveReplyColors();
                            },
                            .cursor => self.terminal.colors.cursor.set(set.color),
                            .highlight_background => {
                                self.terminal.flags.dirty.reply_colors = true;
                                self.terminal.colors.highlight_background.set(set.color);
                            },
                            .highlight_foreground => {
                                self.terminal.flags.dirty.reply_colors = true;
                                self.terminal.colors.highlight_foreground.set(set.color);
                            },
                            .pointer_foreground,
                            .pointer_background,
                            .tektronix_foreground,
                            .tektronix_background,
                            .tektronix_cursor,
                            => log.info("setting dynamic color {s} not implemented", .{
                                @tagName(dynamic),
                            }),
                        },
                        .special => |special| switch (special) {
                            .bold => {
                                self.terminal.flags.dirty.reply_colors = true;
                                self.terminal.colors.bold.set(set.color);
                            },
                            .underline, .blink, .reverse, .italic => log.info(
                                "setting special color {s} not implemented",
                                .{@tagName(special)},
                            ),
                        },
                    }

                    // Notify the surface of the color change
                    self.surfaceMessageWriter(.{ .color_change = .{
                        .target = set.target,
                        .color = set.color,
                    } });
                },

                .reset => |target| switch (target) {
                    .palette => |i| {
                        self.terminal.flags.dirty.palette = true;
                        self.terminal.colors.palette.reset(i);

                        self.surfaceMessageWriter(.{
                            .color_change = .{
                                .target = target,
                                .color = self.terminal.colors.palette.current[i],
                            },
                        });
                    },
                    .dynamic => |dynamic| switch (dynamic) {
                        .foreground => {
                            self.terminal.colors.foreground.reset();
                            self.rederiveReplyColors();

                            if (self.terminal.colors.foreground.default) |c| {
                                self.surfaceMessageWriter(.{ .color_change = .{
                                    .target = target,
                                    .color = c,
                                } });
                            }
                        },
                        .background => {
                            self.terminal.colors.background.reset();
                            self.rederiveReplyColors();

                            if (self.terminal.colors.background.default) |c| {
                                self.surfaceMessageWriter(.{ .color_change = .{
                                    .target = target,
                                    .color = c,
                                } });
                            }
                        },
                        .cursor => {
                            self.terminal.colors.cursor.reset();

                            if (self.terminal.colors.cursor.default) |c| {
                                self.surfaceMessageWriter(.{ .color_change = .{
                                    .target = target,
                                    .color = c,
                                } });
                            }
                        },
                        // A reset restores the colour the app initialised
                        // from the selection configuration, which is what
                        // the renderer draws when no program has set an
                        // override. Nothing is announced: a highlight
                        // change is not a change-notification kind.
                        .highlight_background => {
                            self.terminal.flags.dirty.reply_colors = true;
                            self.terminal.colors.highlight_background.reset();
                        },
                        .highlight_foreground => {
                            self.terminal.flags.dirty.reply_colors = true;
                            self.terminal.colors.highlight_foreground.reset();
                        },
                        .pointer_foreground,
                        .pointer_background,
                        .tektronix_foreground,
                        .tektronix_background,
                        .tektronix_cursor,
                        => log.warn("resetting dynamic color {s} not implemented", .{
                            @tagName(dynamic),
                        }),
                    },
                    .special => |special| switch (special) {
                        .bold => {
                            self.terminal.flags.dirty.reply_colors = true;
                            self.terminal.colors.bold.reset();
                        },
                        .underline, .blink, .reverse, .italic => log.info(
                            "resetting special color {s} not implemented",
                            .{@tagName(special)},
                        ),
                    },
                },

                .reset_palette => {
                    const mask = &self.terminal.colors.palette.mask;
                    var mask_it = mask.iterator(.{});
                    while (mask_it.next()) |i| {
                        self.terminal.flags.dirty.palette = true;
                        self.terminal.colors.palette.reset(@intCast(i));
                        self.surfaceMessageWriter(.{
                            .color_change = .{
                                .target = .{ .palette = @intCast(i) },
                                .color = self.terminal.colors.palette.current[i],
                            },
                        });
                    }
                    mask.* = .empty;
                },

                .reset_special => {
                    self.terminal.flags.dirty.reply_colors = true;
                    self.terminal.colors.bold.reset();
                },

                .query => |kind| report: {
                    // Fire validation log before the early-return so we capture
                    // OSC 11 arrival regardless of osc-color-report-format.
                    if (kind == .dynamic and kind.dynamic == .background) {
                        log_validate.info("osc11 from pty: kind=query", .{});
                    }

                    if (self.osc_color_report_format == .none) break :report;

                    // Once the reply is full we stop for the rest of the
                    // sequence rather than squeezing in a later, shorter
                    // answer, so what a program gets back is always a prefix
                    // of what it asked for and never has a hole in it.
                    if (refused_queries > 0) {
                        refused_queries += 1;
                        break :report;
                    }

                    // One lookup for both answer paths. `colorForXterm`
                    // decides what a colour without a value answers, and
                    // null is silence: a target this terminal has no
                    // colour for is not reported, here or in the library.
                    const color = self.terminal.colorForXterm(kind) orelse
                        break :report;

                    // Each answer is built on its own so the shared reply
                    // only ever grows by a whole one. The buffer is sized
                    // against the formats below at compile time, so these
                    // prints cannot fail.
                    var answer_buf: [color_answer_buf_len]u8 = undefined;
                    var answer: std.Io.Writer = .fixed(&answer_buf);

                    switch (self.osc_color_report_format) {
                        .@"16-bit" => switch (kind) {
                            .palette => |i| try answer.print(
                                color_report_fmt.palette_16,
                                .{
                                    i,
                                    @as(u16, color.r) * 257,
                                    @as(u16, color.g) * 257,
                                    @as(u16, color.b) * 257,
                                },
                            ),
                            .dynamic => |dynamic| try answer.print(
                                color_report_fmt.dynamic_16,
                                .{
                                    @backingInt(dynamic),
                                    @as(u16, color.r) * 257,
                                    @as(u16, color.g) * 257,
                                    @as(u16, color.b) * 257,
                                },
                            ),
                            .special => |special| try answer.print(
                                color_report_fmt.special_16,
                                .{
                                    @backingInt(special),
                                    @as(u16, color.r) * 257,
                                    @as(u16, color.g) * 257,
                                    @as(u16, color.b) * 257,
                                },
                            ),
                        },

                        .@"8-bit" => switch (kind) {
                            .palette => |i| try answer.print(
                                color_report_fmt.palette_8,
                                .{
                                    i,
                                    @as(u16, color.r),
                                    @as(u16, color.g),
                                    @as(u16, color.b),
                                },
                            ),
                            .dynamic => |dynamic| try answer.print(
                                color_report_fmt.dynamic_8,
                                .{
                                    @backingInt(dynamic),
                                    @as(u16, color.r),
                                    @as(u16, color.g),
                                    @as(u16, color.b),
                                },
                            ),
                            .special => |special| try answer.print(
                                color_report_fmt.special_8,
                                .{
                                    @backingInt(special),
                                    @as(u16, color.r),
                                    @as(u16, color.g),
                                    @as(u16, color.b),
                                },
                            ),
                        },

                        .none => unreachable,
                    }

                    try answer.writeAll(terminator.string());

                    // Checked before the write, so the reply is never
                    // allocated past the limit in the first place, and cut
                    // between answers rather than inside one: a half written
                    // OSC is worse for the program than a missing one. Sets
                    // and resets later in the same sequence still apply.
                    const reply = answer.buffered();
                    if (response.writer.end + reply.len > color_report_limit) {
                        refused_queries += 1;
                        break :report;
                    }

                    try response.writer.writeAll(reply);
                },
            }
        }

        if (refused_queries > 0) log.warn(
            "color report hit the {d} byte limit, {d} queries unanswered",
            .{ color_report_limit, refused_queries },
        );

        if (response.writer.end > 0) {
            // If any of the operations were reports, finalize the report
            // string and send it to the terminal.
            const msg = try termio.Message.writeReq(self.alloc, response.writer.buffered());
            self.messageWriter(msg);
        }
    }

    fn showDesktopNotification(
        self: *StreamHandler,
        title: []const u8,
        body: []const u8,
    ) !void {
        self.surfaceMessageWriter(.{
            .desktop_notification = .init(title, body),
        });
    }

    /// iTerm2 OSC 1337 Capabilities query.
    ///
    /// iTerm2 defines the list as concatenated codes from a fixed table
    /// (T, Cw, Lr, M, Sc, U, Aw, Uw, Ts, B, F, Gs, Go, Sy, H, No, Sx, P),
    /// and a code is present only for a feature the build honours. This
    /// build emits them in that order:
    ///   - T3: direct colour, both `38;2;r;g;b` and the colon form;
    ///   - Cw: clipboard writes, only while `clipboard-write` is not deny;
    ///   - Lr: DECSLRM;
    ///   - M: mouse reporting, only while `mouse-reporting` is enabled;
    ///   - Sc7: DECSCUSR, all seven cursor styles (shapes 1-6 and default);
    ///   - U: basic Unicode;
    ///   - Ts3: title stacks and title setting, only while no static `title`
    ///     is configured;
    ///   - B, F, Gs, Go, Sy: bracketed paste, focus reporting, strikethrough,
    ///     overline, and synchronized output;
    ///   - H: hyperlinks, only while `link-osc8` is enabled;
    ///   - No: notifications, only while `desktop-notifications` is enabled;
    ///   - Sx: sixel, only while `image-storage-limit` is above zero;
    ///   - P: progress (OSC 9;4), only while `progress-style` is enabled.
    ///
    /// iTerm2's table gives `F` two meanings at two positions: focus
    /// reporting after B, and File after Sx. Only inline
    /// `OSC 1337;File=inline=1` transmissions are honoured and the
    /// download-to-disk form has no analog, so the second `F` is omitted;
    /// the `F` above is focus reporting only.
    ///
    /// `Aw` is omitted because ambiguous width renders as one cell. `Uw` is
    /// omitted from this reply even though `TERM_FEATURES` states `Uw18`;
    /// the reply does not encode a Unicode version. Cell-size
    /// reporting is a separate iTerm2 escape (`OSC 1337 ; ReportCellSize`)
    /// and has no entry in the table.
    ///
    /// The reply ends the way the request did: a program that ends with ST
    /// may be reading for ST and never consume a BEL.
    fn iterm2ReportCapabilities(
        self: *StreamHandler,
        query: terminal.osc.Iterm2ReportCapabilities,
    ) !void {
        var buf: [128]u8 = undefined;
        var len: usize = 0;
        const append = struct {
            fn bytes(dst: []u8, at: *usize, text: []const u8) void {
                @memcpy(dst[at.*..][0..text.len], text);
                at.* += text.len;
            }
        };

        append.bytes(&buf, &len, "\x1b]1337;Capabilities=");
        append.bytes(&buf, &len, "T3");
        if (self.clipboard_write != .deny) append.bytes(&buf, &len, "Cw");
        append.bytes(&buf, &len, "Lr");
        if (self.mouse_reporting) append.bytes(&buf, &len, "M");
        append.bytes(&buf, &len, "Sc7U");
        if (!self.static_title) append.bytes(&buf, &len, "Ts3");
        append.bytes(&buf, &len, "BFGsGoSy");
        if (self.link_osc8) append.bytes(&buf, &len, "H");
        if (self.desktop_notifications) append.bytes(&buf, &len, "No");
        if (self.image_storage_limit > 0) append.bytes(&buf, &len, "Sx");
        if (self.progress_style) append.bytes(&buf, &len, "P");
        append.bytes(&buf, &len, query.terminator.string());

        const msg = try termio.Message.writeReq(self.alloc, buf[0..len]);
        self.messageWriter(msg);
    }

    /// Kitty desktop notifications (OSC 99).
    ///
    /// Two things arrive on this one sequence and they are answered
    /// separately. `p=?` is a capability query: it shows nothing and its
    /// reply must echo the caller's `i=` identifier, which is what lets a
    /// program tell its own reply from another's. Any other payload is a
    /// notification to show.
    ///
    /// Scope: plain `p=title` (and `p=body`) payloads are shown. A base64
    /// payload (`e=1`), icon payloads, and the `d=` done-batching rule are
    /// logged and dropped rather than half-decoded; they were never
    /// delivered before either, because the stream discarded this OSC.
    ///
    /// The `o=` occasion is honoured: `unfocused` shows only when the
    /// window lacks keyboard focus, and `invisible` only when it is also
    /// not visible. Both are the terminal's own flags, written by the
    /// surface on a focus or visibility change. The capability reply
    /// lists the occasions implemented, as the spec requires, and
    /// `o=always` when there are none.
    fn kittyDesktopNotification(
        self: *StreamHandler,
        v: terminal.osc.Command.KittyDesktopNotification,
    ) !void {
        switch (v.readOption(.p)) {
            .query => {
                // Echoing `i` needs no escaping: `readOption` accepts it
                // only if every byte is in `valid_identifier_characters`
                // (letters, digits, `-`, `_`, `+`, `.`) and yields null
                // otherwise, so a `:`, `;` or terminator cannot be in it.
                const id = v.readOption(.i) orelse "";
                const reply = try std.fmt.allocPrint(
                    self.alloc,
                    "\x1b]99;i={s}:p=?;p=title:o=always,unfocused,invisible{s}",
                    .{ id, v.terminator.string() },
                );
                // `writeReq` copies the reply, so it is this function's to
                // free, and the free is registered before the call that can
                // fail: a failed allocation there must not leak the reply.
                defer self.alloc.free(reply);
                const msg = try termio.Message.writeReq(self.alloc, reply);
                self.messageWriter(msg);
            },

            .title, .body => {
                if (v.readOption(.e)) {
                    log.info("OSC 99 base64 payload not implemented", .{});
                    return;
                }
                if (!occasionHonored(v.readOption(.o), self.terminal.flags)) return;
                try self.showDesktopNotification(v.payload, "");
            },

            .alive, .close, .buttons, .icon, .unknown => log.debug(
                "OSC 99 payload type not implemented: {t}",
                .{v.readOption(.p)},
            ),
        }
    }

    /// Send a report to the pty.
    pub fn sendSizeReport(self: *StreamHandler, style: terminal.SizeReportStyle) void {
        switch (style) {
            .csi_14_t => self.messageWriter(.{ .size_report = .csi_14_t }),
            .csi_16_t => self.messageWriter(.{ .size_report = .csi_16_t }),
            .csi_18_t => self.messageWriter(.{ .size_report = .csi_18_t }),
            .csi_19_t => self.messageWriter(.{ .size_report = .csi_19_t }),
            .csi_21_t => self.surfaceMessageWriter(.{ .report_title = .csi_21_t }),
            .iterm2_report_cell_size => self.messageWriter(.{
                .size_report = .iterm2_report_cell_size,
            }),
        }
    }

    fn kittyColorReport(
        self: *StreamHandler,
        request: terminal.kitty.color.OSC,
    ) !void {
        var stream: std.Io.Writer.Allocating = .init(self.alloc);
        defer stream.deinit();
        const writer = &stream.writer;

        for (request.list.items) |item| {
            switch (item) {
                .query => |key| {
                    // If the writer buffer is empty, we need to write our prefix
                    if (stream.written().len == 0) try writer.writeAll("\x1b]21");

                    const color: terminal.color.RGB = switch (key) {
                        .palette => |palette| self.terminal.colors.palette.current[palette],
                        .special => |special| switch (special) {
                            .foreground => self.terminal.colors.foreground.get(),
                            .background => self.terminal.colors.background.get(),
                            .cursor => self.terminal.colors.cursor.get(),
                            else => {
                                log.warn("ignoring unsupported kitty color protocol key: {f}", .{key});
                                continue;
                            },
                        },
                    } orelse {
                        try writer.print(";{f}=", .{key});
                        continue;
                    };

                    try writer.print(
                        ";{f}=rgb:{x:0>2}/{x:0>2}/{x:0>2}",
                        .{ key, color.r, color.g, color.b },
                    );
                },
                .set => |v| switch (v.key) {
                    .palette => |palette| {
                        self.terminal.flags.dirty.palette = true;
                        self.terminal.colors.palette.set(palette, v.color);
                    },

                    .special => |special| switch (special) {
                        .foreground => self.terminal.colors.foreground.set(v.color),
                        .background => self.terminal.colors.background.set(v.color),
                        .cursor => self.terminal.colors.cursor.set(v.color),
                        else => {
                            log.warn(
                                "ignoring unsupported kitty color protocol key: {f}",
                                .{v.key},
                            );
                            continue;
                        },
                    },
                },
                .reset => |key| switch (key) {
                    .palette => |palette| {
                        self.terminal.flags.dirty.palette = true;
                        self.terminal.colors.palette.reset(palette);
                    },

                    .special => |special| switch (special) {
                        .foreground => self.terminal.colors.foreground.reset(),
                        .background => self.terminal.colors.background.reset(),
                        .cursor => self.terminal.colors.cursor.reset(),
                        else => {
                            log.warn(
                                "ignoring unsupported kitty color protocol key: {f}",
                                .{key},
                            );
                            continue;
                        },
                    },
                },
            }
        }

        // If we had any writes to our buffer, we queue them now
        if (stream.written().len > 0) {
            try writer.writeAll(request.terminator.string());
            self.messageWriter(.{
                .write_alloc = .{
                    .alloc = self.alloc,
                    .data = try stream.toOwnedSlice(),
                },
            });
        }

        // Note: we don't have to do a queueRender here because every
        // processed stream will queue a render once it is done processing
        // the read() syscall.
    }

    /// Program status protocol (OSC 7501). Nothing happens unless the
    /// embedder opted in (termio.program_status): an embedder that keeps no
    /// records must not claim support, so the query goes unanswered and
    /// reports are dropped here rather than forwarded to nobody.
    ///
    /// The reply goes down the pty's input as VT bytes, the one path a
    /// reply can take: the bundled conpty passes an OSC on its input through
    /// to the child. It must not be wrapped as win32 input mode keys with
    /// Escape as VK_ESCAPE, because conhost drops the key-down of a
    /// VK_ESCAPE record and the reply reaches the program without its
    /// leading Escape. Under the in-box conhost fallback the reply is
    /// consumed on the way and the query goes unanswered.
    ///
    /// A reply is typed into every reader of the console, not only the
    /// program that asked, so it is rate limited by `ReplyBudget`. Longer
    /// than one pty write, it goes out as two; conhost reassembles an
    /// escape sequence across writes.
    fn programStatus(
        self: *StreamHandler,
        cmd: terminal.osc.Command.ProgramStatus,
    ) !void {
        if (!self.program_status.load(.acquire)) return;
        switch (cmd) {
            // The only bytes this protocol ever writes back: the fixed
            // reply, ended with the query's own terminator. The body is the
            // library's `query_reply`, the same one libghostty-vt and every
            // other terminal that answers send; a program that reads the
            // accepted states and kinds from the reply needs them here.
            .query => |terminator| {
                if (!self.reply_budget.take(self.replyNowMs())) {
                    self.replyBudgetExhausted();
                    return;
                }
                self.messageWriter(.{ .write_stable = switch (terminator) {
                    .bel => "\x1b]7501;" ++ terminal.osc.program_status.query_reply ++ "\x07",
                    .st => "\x1b]7501;" ++ terminal.osc.program_status.query_reply ++ "\x1b\\",
                } });
            },

            .report => |report| {
                const owned = try apprt.action.ProgramStatus.Owned.create(self.alloc, report);
                self.surfaceMessageWriter(.{ .program_status = .{ .report = owned } });
            },
        }
    }

    /// The reply budget's clock: the test override if one is set, else the
    /// monotonic clock `messageWriter` already reads on this thread.
    fn replyNowMs(self: *const StreamHandler) u64 {
        return self.reply_now_ms orelse @max(
            0,
            std.Io.Timestamp.now(global.io(), .awake).toMilliseconds(),
        );
    }

    /// A support query the reply budget refused. Counted and warned about
    /// on its own: the pty write backlog is not full here, so the backlog
    /// message would send an operator looking for a stall that isn't there.
    fn replyBudgetExhausted(self: *StreamHandler) void {
        self.reply_budget_dropped += 1;

        const now = self.replyNowMs();
        if (self.reply_budget_warned_ms) |last| {
            if (now -| last < ReplyBudget.interval_ms) return;
        }
        self.reply_budget_warned_ms = now;
        log.warn("OSC 7501 reply budget exhausted, dropped {} support queries", .{
            self.reply_budget_dropped,
        });
        self.reply_budget_dropped = 0;
    }

    /// Start the reply budget over: full, with no drops carried in from a
    /// previous run. `Surface.restartChildInner` calls this, so the child a
    /// restart starts (into a new pseudoconsole) does not begin with an
    /// empty budget or with the last run's count of refused queries waiting
    /// to be reported. Nothing else resets it: a deep idle does not, because
    /// a quiet child causes one, and a bound a child can refill caps
    /// nothing.
    pub fn resetReplyBudget(self: *StreamHandler) void {
        self.reply_budget = .{};
        self.reply_budget_dropped = 0;
        self.reply_budget_warned_ms = null;
    }

    /// Support queries refused since the last warning. For tests.
    fn replyBudgetPendingDrops(self: *const StreamHandler) usize {
        return self.reply_budget_dropped;
    }

    /// The last warning's clock, null when none. For tests.
    fn replyBudgetWarnedAt(self: *const StreamHandler) ?u64 {
        return self.reply_budget_warned_ms;
    }

    /// A lifetime event for the embedder's program status records, sent
    /// only while it opted in.
    fn programStatusEvent(
        self: *StreamHandler,
        comptime event: enum { reset, prompt_start },
    ) void {
        if (!self.program_status.load(.acquire)) return;
        self.surfaceMessageWriter(.{ .program_status = switch (event) {
            .reset => .reset,
            .prompt_start => .prompt_start,
        } });
    }

    /// Display a GUI progress report.
    fn progressReport(self: *StreamHandler, report: terminal.osc.Command.ProgressReport) void {
        self.surfaceMessageWriter(.{ .progress_report = report });
    }

    /// Handle an iTerm2 OSC 1337 File= inline image. The transmit
    /// carries the raw base64 payload plus parsed geometry hints; we
    /// decode + synthesize a kitty graphics transmit_and_display
    /// command so it goes through the same image storage and renderer
    /// path that the kitty graphics protocol uses.
    fn iterm2ImageTransmit(
        self: *StreamHandler,
        transmit: terminal.osc.Command.Iterm2ImageTransmit,
    ) !void {
        var cmd = iterm2_parser.synthKittyCommand(
            self.alloc,
            transmit,
        ) catch |err| {
            log.warn("iterm2 inline image dropped: {t}", .{err});
            return;
        };
        defer cmd.deinit(self.alloc);

        // iTerm2's File= protocol has no response channel, unlike the
        // kitty graphics APC. We drop the response.
        _ = self.terminal.kittyGraphics(global.io(), self.alloc, &cmd);
    }

    /// Handle one event from an iTerm2 OSC 1337 multipart File=
    /// transfer. The assembler stitches chunks across OSCs; on FileEnd
    /// it returns an Iterm2ImageTransmit whose payload we own and
    /// must free. We hand it straight to the same synth + dispatch
    /// path the single-shot File= handler uses.
    fn iterm2MultipartImage(
        self: *StreamHandler,
        event: terminal.osc.Command.Iterm2MultipartEvent,
    ) !void {
        const assembled = self.multipart_iterm2.handleEvent(
            self.alloc,
            event,
        ) catch |err| {
            log.warn("iterm2 multipart image dropped: {t}", .{err});
            return;
        };

        const transmit = assembled orelse return;
        defer self.alloc.free(transmit.payload);

        try self.iterm2ImageTransmit(transmit);
    }
};

/// Whether a notification asked for on this occasion is honored now.
/// The kitty spec: `always` always honors the request; `unfocused` when
/// the window does not have keyboard focus; `invisible` when it is also
/// not visible to the user. An unknown visibility is stored as visible,
/// so an unreadable state errs toward showing.
fn occasionHonored(
    occasion: kitty_notification_parser.Occasion,
    flags: @FieldType(terminal.Terminal, "flags"),
) bool {
    return switch (occasion) {
        .always => true,
        .unfocused => !flags.focused,
        .invisible => !flags.focused and !flags.visible,
    };
}

/// Everything a `StreamHandler` needs in order to exist, owned by one test.
///
/// The handler below is built with a struct literal that names every field,
/// rather than with `undefined` plus whichever fields a test happens to
/// reach. That is the whole point of this type: a field added to
/// `StreamHandler` is a compile error here, in one place, until someone
/// gives it a value a test can stand behind -- instead of becoming a wild
/// read inside whatever shared helper reaches it first.
///
/// Both directions of that have already bitten inside a single rebase. Two
/// colour tests reached a `write_limit` that other work had added and they
/// had never set, and a `tmux_control_mode` gate silently changed what an
/// older test exercised. Neither was visible to a reviewer of either change.
///
/// The dependencies here are real -- a real terminal, a real mailbox, a real
/// renderer wakeup -- so a path a test did not think about does something
/// defined rather than something arbitrary. A test that needs a different
/// value assigns it after `init`.
const TestHandler = struct {
    /// Home for handler allocations a test cannot account for individually;
    /// see `useArena`. Always created, used only on request.
    arena: std.heap.ArenaAllocator,

    term: terminal.Terminal,
    size: renderer.Size,
    mutex: std.Io.Mutex,
    renderer_state: renderer.State,
    renderer_wakeup: xev.Async,
    renderer_visible: std.atomic.Value(bool),
    termio_mailbox: termio.Mailbox,
    write_limit: termio.WriteLimit,
    app_mailbox: *App.Mailbox.Queue,
    rt_app: apprt.App,
    handler: StreamHandler,

    /// What the surface would have acted on; see `drain`.
    const Counts = struct {
        pwd: usize = 0,
        title: usize = 0,
        resize_count: usize = 0,
        resize_rows: u16 = 0,
        resize_columns: u16 = 0,
    };

    /// `alloc` owns the harness and is also the handler's allocator, so a
    /// path that leaks fails the test.
    fn init(self: *TestHandler, alloc: Allocator) !void {
        self.arena = .init(alloc);
        errdefer self.arena.deinit();

        self.term = try terminal.Terminal.init(global.io(), alloc, .{
            .cols = 80,
            .rows = 24,
        });
        errdefer self.term.deinit(alloc);

        self.termio_mailbox = try termio.Mailbox.initSPSC(alloc);
        errdefer self.termio_mailbox.deinit(alloc);

        self.app_mailbox = try App.Mailbox.Queue.create(alloc);
        errdefer self.app_mailbox.destroy(alloc);

        self.renderer_wakeup = try .init();
        errdefer self.renderer_wakeup.deinit();

        // Nothing below reads these, but a grid that could exist is a better
        // answer to a future reader than one that could not.
        self.size = .{
            .screen = .{ .width = 800, .height = 480 },
            .cell = .{ .width = 10, .height = 20 },
            .padding = .{},
        };

        self.mutex = .init;
        self.mutex.lockUncancelable(global.io());
        self.renderer_state = .{ .mutex = &self.mutex, .terminal = &self.term };

        // Visible, so `queueRender` takes the wake rather than the early
        // return: a path no test asks about should be the one a real surface
        // takes.
        self.renderer_visible = .init(true);
        self.write_limit = .{};
        self.rt_app = .{};

        self.handler = .{
            .alloc = alloc,
            .size = &self.size,
            .terminal = &self.term,
            .termio_mailbox = &self.termio_mailbox,
            .write_limit = &self.write_limit,
            .surface_mailbox = .{
                // Never dereferenced: the mailbox only carries the pointer
                // through to the app thread, which these tests stand in for.
                .surface = undefined,
                .app = .{ .rt_app = &self.rt_app, .mailbox = self.app_mailbox },
            },
            .first_content_flagged = false,
            .renderer_state = &self.renderer_state,
            .renderer_wakeup = &self.renderer_wakeup,
            .renderer_visible = &self.renderer_visible,
            .enquiry_response = "",
            .osc7 = null,
            .osc_color_report_format = .@"16-bit",
            .clipboard_write = .allow,
            .clipboard_write_limit = 64 * 1024 * 1024,
            .desktop_notifications = true,
            .mouse_reporting = true,
            .progress_style = true,
            .image_storage_limit = 320 * 1000 * 1000,
            .link_osc8 = true,
            .static_title = false,
            .tmux_control_mode = false,
            .xt_checksum_report = false,
            .apc = .{},
            .dcs = .{},
            .multipart_iterm2 = .{},
            .tmux_viewer = if (StreamHandler.tmux_enabled) null else {},
            .kitty_clipboard_grants = .{},
            .kitty_clipboard_write = null,
            .termio_messaged = false,
            .seen_title = false,
            .pwd_reported = false,
            .pwd_refused = false,
            .teardown = .init(false),
            // The test's clock for the reply budget, advanced by assignment.
            .reply_now_ms = 0,
        };
    }

    fn deinit(self: *TestHandler, alloc: Allocator) void {
        self.handler.deinit();
        self.mutex.unlock(global.io());
        self.renderer_wakeup.deinit();
        self.termio_mailbox.deinit(alloc);
        self.app_mailbox.destroy(alloc);
        self.term.deinit(alloc);
        self.arena.deinit();
    }

    /// Route the handler's allocations through an arena this harness frees
    /// wholesale.
    ///
    /// The pwd path hands an owned payload to the app mailbox, and a test
    /// that only counts messages never takes ownership of it, so the testing
    /// allocator would report a leak the shipped code does not have: there,
    /// the app thread owns and releases it.
    fn useArena(self: *TestHandler) void {
        self.handler.alloc = self.arena.allocator();
    }

    /// Drive raw bytes through a real `Stream`, so what a test counts is what
    /// an actual burst produces and not a hand-called method.
    fn feed(self: *TestHandler, input: []const u8) void {
        var stream: terminal.Stream(*StreamHandler) = .init(.{
            .handler = &self.handler,
        });
        for (input) |c| stream.next(c);
    }

    /// Drain the app mailbox and count what the surface would have acted on.
    fn drain(self: *TestHandler) Counts {
        var counts: Counts = .{};
        while (self.app_mailbox.pop(global.io())) |msg| switch (msg) {
            .surface_message => |sm| switch (sm.message) {
                .pwd_change => counts.pwd += 1,
                .set_title => counts.title += 1,
                .resize_window => |v| {
                    counts.resize_count += 1;
                    counts.resize_rows = v.rows;
                    counts.resize_columns = v.columns;
                },
                else => {},
            },
            else => {},
        };
        return counts;
    }

    /// Drive raw bytes through a stream built the way the SHIPPED app
    /// builds its own (`Termio.zig`: with an allocator), so an OSC whose
    /// capture is allocating grows onto the heap exactly as it does in
    /// the product. `feed` passes no allocator, which caps every capture
    /// at the parser's fixed 2048-byte buffer; a bound observed only
    /// through `feed` can be a property of this harness.
    fn feedAlloc(self: *TestHandler, input: []const u8) void {
        var stream: terminal.Stream(*StreamHandler) = .init(.{
            .allocator = self.handler.alloc,
            .handler = &self.handler,
        });
        defer {
            // Not `stream.deinit`: that calls `handler.deinit` too, and
            // the handler is the test's to tear down, once. The parser's
            // own deinit frees the capture and nothing else, and a stream
            // that ended on its terminator already holds none.
            stream.parser.osc_parser.deinit();
        }
        for (input) |c| stream.next(c);
    }

    /// Append to `out` everything the handler has queued for the pty since the
    /// last call, in order. The parser's answers to a program's queries are the
    /// real ones, so a test that wants to know what this terminal says asks the
    /// parser through this rather than reading a constant out of the file that
    /// answers.
    fn ptyWrites(self: *TestHandler, out: *std.ArrayList(u8), alloc: Allocator) !void {
        while (self.termio_mailbox.spsc.queue.pop(global.io())) |msg| {
            defer msg.deinit();
            const command: termio.Message.WriteReq = switch (msg) {
                .write_small => |v| .{ .small = v },
                .write_stable => |v| .{ .stable = v },
                .write_alloc => |v| .{ .alloc = v },
                else => continue,
            };
            try out.appendSlice(alloc, command.slice());
        }
    }

    /// Count and discard the desktop notifications the handler has
    /// queued for the app since the last call. That message is what the
    /// apprt shows, so a test that asks whether a notification was shown
    /// reads this rather than inferring it from the parser's state.
    fn notifications(self: *TestHandler) usize {
        var n: usize = 0;
        while (self.app_mailbox.pop(global.io())) |msg| switch (msg) {
            .surface_message => |sm| switch (sm.message) {
                .desktop_notification => n += 1,
                else => {},
            },
            else => {},
        };
        return n;
    }
};

/// Returns the raw (percent-decoded) host of an OSC 7 URI.
///
/// This deliberately does not check that the host is a valid RFC 1123
/// hostname. The host only has to match the local hostname (see
/// `internal_os.hostname.isLocal`), and local hostnames are often not
/// valid RFC 1123 hostnames: macOS allows names like "Foo's MacBook Pro",
/// some systems use underscores, and some report a MAC address.
fn osc7Host(
    uri: std.Uri,
    buffer: *[std.Io.net.HostName.max_len]u8,
) error{ UriMissingHost, NameTooLong }![]const u8 {
    const component = uri.host orelse return error.UriMissingHost;
    return component.toRaw(buffer) catch |err| switch (err) {
        error.NoSpaceLeft => error.NameTooLong,
    };
}

test "osc7Host accepts hostnames that are not RFC 1123" {
    const testing = std.testing;

    const Case = struct {
        url: []const u8,
        host: []const u8,
        mac_address: bool = false,
    };
    const cases = [_]Case{
        .{ .url = "kitty-shell-cwd://Foo MacBook Pro/tmp", .host = "Foo MacBook Pro" },
        .{ .url = "file://Foo's MacBook Pro/tmp", .host = "Foo's MacBook Pro" },
        .{ .url = "file://my_host/tmp", .host = "my_host" },
        .{ .url = "file://h%C3%B6st/tmp", .host = "höst" },
        .{ .url = "file://example.com/tmp", .host = "example.com" },
        .{
            .url = "file://12:34:56:78:90:aa/tmp",
            .host = "12:34:56:78:90:aa",
            .mac_address = true,
        },
    };

    for (cases) |case| {
        const uri = try internal_os.uri.parse(case.url, .{
            .mac_address = case.mac_address,
            .raw_path = std.mem.startsWith(u8, case.url, "kitty-shell-cwd://"),
        });
        var buf: [std.Io.net.HostName.max_len]u8 = undefined;
        try testing.expectEqualStrings(case.host, try osc7Host(uri, &buf));
    }
}

test "osc7Host requires a host" {
    const testing = std.testing;

    const uri = try internal_os.uri.parse("file:///tmp", .{});
    var buf: [std.Io.net.HostName.max_len]u8 = undefined;
    try testing.expectError(error.UriMissingHost, osc7Host(uri, &buf));
}

test "XTGETXRES: the apprt answers termName, and says saveLines has no value" {
    const testing = std.testing;
    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);

    var answered: std.ArrayList(u8) = .empty;
    defer answered.deinit(testing.allocator);

    // terminfo.dev's row asks saveLines first; no line limit is set, so
    // the honest answer is status 0.
    th.feedAlloc("\x1bP+Q736176654c696e6573\x1b\\");
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings("\x1bP0+R736176654c696e6573\x1b\\", answered.items);

    th.feedAlloc("\x1bP+Q7465726d4e616d65\x1b\\");
    answered.clearRetainingCapacity();
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings(
        "\x1bP1+R7465726d4e616d65=77696e747479\x1b\\",
        answered.items,
    );
}

test "OSC 701: the apprt answers with the locale it runs under" {
    const testing = std.testing;
    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);

    th.handler.setLocale("en-US");
    th.feedAlloc("\x1b]701;?\x07");

    var answered: std.ArrayList(u8) = .empty;
    defer answered.deinit(testing.allocator);
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings("\x1b]701;en-US\x07", answered.items);
}

test "OSC 701: a platform with no locale answers nothing" {
    // Silence, not an invented name: the query asks which locale the
    // terminal runs under.
    const testing = std.testing;
    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);

    th.handler.setLocale("");
    th.feedAlloc("\x1b]701;?\x07");

    var answered: std.ArrayList(u8) = .empty;
    defer answered.deinit(testing.allocator);
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqual(@as(usize, 0), answered.items.len);
}

test "OSC 7777: a query reaches the surface with the request's terminator" {
    const testing = std.testing;
    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);

    th.feedAlloc("\x1b]7777;?\x1b\\");

    var seen: ?terminal.osc.Terminator = null;
    while (th.app_mailbox.pop(global.io())) |msg| switch (msg) {
        .surface_message => |sm| switch (sm.message) {
            .font_window_size => |query| seen = query.terminator,
            else => {},
        },
        else => {},
    };
    // Name a dropped query as a failure. Unwrapping `seen` would crash on
    // it instead, and a crash reads as a broken test rather than as the
    // parser having dropped the sequence.
    try testing.expect(seen != null);
    try testing.expectEqual(terminal.osc.Terminator.st, seen.?);
}

test "XTREPORTCOLORS: the apprt answers with the palette stack's numbers" {
    // The same row through the stream the shipped app builds.
    const testing = std.testing;
    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);

    var answered: std.ArrayList(u8) = .empty;
    defer answered.deinit(testing.allocator);

    th.feedAlloc("\x1b[#R");
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings("\x1b[?0;0#Q", answered.items);

    th.feedAlloc("\x1b[#P");
    th.feedAlloc("\x1b[#R");
    answered.clearRetainingCapacity();
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings("\x1b[?1;1#Q", answered.items);

    th.feedAlloc("\x1b[#Q");
    th.feedAlloc("\x1b[#R");
    answered.clearRetainingCapacity();
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings("\x1b[?0;1#Q", answered.items);
}

test "OSC 99: the capability query is answered with the caller's identifier" {
    const testing = std.testing;

    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);

    // The form the capability probe sends: an identifier, `p=?`, and ST.
    // The reply has to echo the identifier, which is how a program tells
    // its own reply from another program's, name a payload type it
    // supports, and, as the spec requires, list the occasions it honours.
    th.feed("\x1b]99;i=7c1d3a60-1f2e-4b5a-9c8d-0e1f2a3b4c5d:p=?;\x1b\\");

    var answered: std.ArrayList(u8) = .empty;
    defer answered.deinit(testing.allocator);
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings(
        "\x1b]99;i=7c1d3a60-1f2e-4b5a-9c8d-0e1f2a3b4c5d:p=?;p=title:o=always,unfocused,invisible\x1b\\",
        answered.items,
    );
}

test "OSC 99: the reply ends with the terminator the query used" {
    const testing = std.testing;

    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);

    // A program that terminates with BEL may not be reading for ST.
    th.feed("\x1b]99;i=abc:p=?;\x07");

    var answered: std.ArrayList(u8) = .empty;
    defer answered.deinit(testing.allocator);
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings(
        "\x1b]99;i=abc:p=?;p=title:o=always,unfocused,invisible\x07",
        answered.items,
    );
}

test "OSC 99: an identifier that is not an identifier is not echoed" {
    const testing = std.testing;

    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);

    // `@` is allowed in a metadata value and refused by the identifier
    // check, so nothing of it reaches the reply. The identifier is
    // echoed into a reply a program parses by its structure, so an
    // unchecked one could add or replace fields.
    th.feed("\x1b]99;i=a@b:p=?;\x1b\\");

    var answered: std.ArrayList(u8) = .empty;
    defer answered.deinit(testing.allocator);
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings(
        "\x1b]99;i=:p=?;p=title:o=always,unfocused,invisible\x1b\\",
        answered.items,
    );
}

test "OSC 99: an identifier too long for the parser gets no reply, and the last size under the bound is echoed whole" {
    // The reply echoes the caller's `i=`, and in the shipped app the OSC
    // 99 capture is ALLOCATING, so the parser bounds the metadata at
    // `MAX_METADATA_BYTES`. The payload has its own bound, and for a
    // query it is empty. Without this bound a program would size this
    // reply at will, up to the parser's general 8 MiB ceiling.
    //
    // Both halves run through `feedAlloc`, the stream the app builds.
    // Through `feed`, which passes no allocator, the capture stops at the
    // parser's fixed 2048-byte buffer, and a long identifier is dropped
    // for a reason that does not exist in the product.
    const testing = std.testing;

    // Well past the bound: no reply, and so nothing to copy, queue or
    // split into write nodes on the io thread.
    {
        var th: TestHandler = undefined;
        try th.init(testing.allocator);
        defer th.deinit(testing.allocator);

        var sequence: std.ArrayList(u8) = .empty;
        defer sequence.deinit(testing.allocator);
        try sequence.appendSlice(testing.allocator, "\x1b]99;i=");
        try sequence.appendNTimes(testing.allocator, 'a', 4096);
        try sequence.appendSlice(testing.allocator, ":p=?;\x1b\\");
        th.feedAlloc(sequence.items);

        var answered: std.ArrayList(u8) = .empty;
        defer answered.deinit(testing.allocator);
        try th.ptyWrites(&answered, testing.allocator);
        try testing.expectEqual(@as(usize, 0), answered.items.len);
    }

    // The bound's edge, from both sides. The metadata is `i=` + the
    // identifier + `:p=?` and the check is `>`, so the longest identifier
    // still answered makes the metadata exactly the bound, and one byte
    // more is refused. The overhead is taken from the literals rather
    // than counted by hand.
    const prefix = "i=";
    const suffix = ":p=?";
    const longest: usize = kitty_notification_parser.MAX_METADATA_BYTES - prefix.len - suffix.len;
    for ([_]usize{ longest, longest + 1 }) |id_len| {
        var th: TestHandler = undefined;
        try th.init(testing.allocator);
        defer th.deinit(testing.allocator);

        var sequence: std.ArrayList(u8) = .empty;
        defer sequence.deinit(testing.allocator);
        try sequence.appendSlice(testing.allocator, "\x1b]99;" ++ prefix);
        try sequence.appendNTimes(testing.allocator, 'a', id_len);
        try sequence.appendSlice(testing.allocator, suffix ++ ";\x1b\\");
        th.feedAlloc(sequence.items);

        var answered: std.ArrayList(u8) = .empty;
        defer answered.deinit(testing.allocator);
        try th.ptyWrites(&answered, testing.allocator);
        if (id_len != longest) {
            try testing.expectEqual(@as(usize, 0), answered.items.len);
            continue;
        }

        // At the bound: echoed whole, not truncated. A caller uses `i=`
        // to tell its own reply from another program's, so a cut-down
        // identifier is worse than none.
        var expected: std.ArrayList(u8) = .empty;
        defer expected.deinit(testing.allocator);
        try expected.appendSlice(testing.allocator, "\x1b]99;" ++ prefix);
        try expected.appendNTimes(testing.allocator, 'a', id_len);
        try expected.appendSlice(testing.allocator, suffix ++ ";p=title:o=always,unfocused,invisible\x1b\\");
        try testing.expectEqualStrings(expected.items, answered.items);
    }
}

test "OSC 99: a reply the PTY copy cannot allocate leaves no leak" {
    const testing = std.testing;
    // The reply buffer's free must be registered before the fallible
    // `writeReq`; a defer placed after that call leaks the reply
    // when the copy fails. `vt` logs a handler error instead of returning
    // it, so the proof is the testing allocator's own leak report, not an
    // error value.
    //
    // The stream is built with the testing allocator and only the handler
    // with the failing one, so nothing the parser captures can be what
    // gets refused. On the query path `allocPrint` asks the handler's
    // allocator twice (54 bytes for a writer sized to the format string,
    // then a larger block as it formats the reply; both observed in a
    // trace), and the copy `writeReq` makes of the finished reply is the
    // third. The third is refused. The count and the refused length are
    // both asserted below, so a path that allocates differently fails
    // here by name instead of passing without ever having refused the
    // copy.
    const CopyFailer = struct {
        child: std.mem.Allocator,
        count: usize = 0,
        refused_len: usize = 0,

        fn allocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            } };
        }

        fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.count += 1;
            if (self.count == 3) {
                self.refused_len = len;
                return null;
            }
            return self.child.rawAlloc(len, alignment, ret_addr);
        }

        fn resize(
            ctx: *anyopaque,
            memory: []u8,
            alignment: std.mem.Alignment,
            new_len: usize,
            ret_addr: usize,
        ) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.child.rawResize(memory, alignment, new_len, ret_addr);
        }

        fn remap(
            ctx: *anyopaque,
            memory: []u8,
            alignment: std.mem.Alignment,
            new_len: usize,
            ret_addr: usize,
        ) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.child.rawRemap(memory, alignment, new_len, ret_addr);
        }

        fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.child.rawFree(memory, alignment, ret_addr);
        }
    };

    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);
    // The handler frees through this field at teardown; put the real
    // allocator back first.
    defer th.handler.alloc = testing.allocator;

    var failer: CopyFailer = .{ .child = testing.allocator };
    th.handler.alloc = failer.allocator();

    const id: [1000]u8 = @splat('a');
    var sequence: std.ArrayList(u8) = .empty;
    defer sequence.deinit(testing.allocator);
    try sequence.appendSlice(testing.allocator, "\x1b]99;i=");
    try sequence.appendSlice(testing.allocator, &id);
    try sequence.appendSlice(testing.allocator, ":p=?;\x1b\\");

    // Built as `feedAlloc` builds it, with the capture allocator kept off
    // the failing one; the deinit is the parser's alone, for the reason
    // given there.
    var stream: terminal.Stream(*StreamHandler) = .init(.{
        .allocator = testing.allocator,
        .handler = &th.handler,
    });
    defer stream.parser.osc_parser.deinit();
    for (sequence.items) |c| stream.next(c);

    // Exactly three allocations reached the handler's allocator, and the
    // refused one was as long as the reply: that is the copy.
    try testing.expectEqual(@as(usize, 3), failer.count);
    try testing.expectEqual(@as(usize, "\x1b]99;i=".len +
        id.len +
        ":p=?;p=title:o=always,unfocused,invisible".len +
        "\x1b\\".len), failer.refused_len);

    // No reply reached the PTY, and the testing allocator reports no leak
    // at the end of this test: the reply was freed before the copy failed.
    var answered: std.ArrayList(u8) = .empty;
    defer answered.deinit(testing.allocator);
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqual(@as(usize, 0), answered.items.len);
}

test "OSC 99: the o= occasion decides whether a notification is shown" {
    // The kitty spec: `o=unfocused` honours the request only when the
    // window lacks keyboard focus, and `o=invisible` only when it is also
    // not visible. The flags are the terminal's own, which the surface
    // writes on a focus or visibility change; a test sets them directly.
    const Case = struct { occasion: []const u8, focused: bool, visible: bool, shown: bool };
    const cases = [_]Case{
        // A focused window is sent an unfocused-only notification, and
        // nothing is shown.
        .{ .occasion = "unfocused", .focused = true, .visible = true, .shown = false },
        .{ .occasion = "unfocused", .focused = false, .visible = true, .shown = true },
        .{ .occasion = "unfocused", .focused = false, .visible = false, .shown = true },
        .{ .occasion = "invisible", .focused = true, .visible = true, .shown = false },
        .{ .occasion = "invisible", .focused = false, .visible = true, .shown = false },
        .{ .occasion = "invisible", .focused = false, .visible = false, .shown = true },
        // The default occasion honours the request whatever the window's
        // state, so the cases above are the occasion's doing and not the
        // window's.
        .{ .occasion = "always", .focused = true, .visible = true, .shown = true },
        .{ .occasion = "always", .focused = false, .visible = false, .shown = true },
    };

    const testing = std.testing;
    for (cases) |case| {
        var th: TestHandler = undefined;
        try th.init(testing.allocator);
        defer th.deinit(testing.allocator);
        th.term.flags.focused = case.focused;
        th.term.flags.visible = case.visible;

        var seq: [64]u8 = undefined;
        const input = try std.fmt.bufPrint(&seq, "\x1b]99;o={s}:p=title;x\x07", .{case.occasion});
        th.feedAlloc(input);

        // What the apprt would show is the message queued for it, so
        // that is what is counted: never the parser's own state.
        const shown = th.notifications();
        try testing.expectEqual(@as(usize, if (case.shown) 1 else 0), shown);
    }
}

test "OSC 1337: the capabilities query is answered with the supported list" {
    const testing = std.testing;

    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);

    // The form terminfo.dev's osc1337-capabilities sends. Clipboard
    // writes are allowed by default in this harness, so Cw is present.
    // Cell-size reporting is a separate escape and has no code.
    th.feed("\x1b]1337;Capabilities\x07");

    var answered: std.ArrayList(u8) = .empty;
    defer answered.deinit(testing.allocator);
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings(
        "\x1b]1337;Capabilities=T3CwLrMSc7UTs3BFGsGoSyHNoSxP\x07",
        answered.items,
    );
}

test "OSC 1337: the capabilities reply advertises the supported codes" {
    const testing = std.testing;

    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);

    var answered: std.ArrayList(u8) = .empty;
    defer answered.deinit(testing.allocator);

    const prefix = "\x1b]1337;Capabilities=";

    // BEL-terminated query: the list is non-empty and carries the codes
    // for the features this build honours, in iTerm2's table order.
    th.feed("\x1b]1337;Capabilities\x07");
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expect(std.mem.startsWith(u8, answered.items, prefix));
    try testing.expect(std.mem.endsWith(u8, answered.items, "\x07"));
    const bel_list = answered.items[prefix.len .. answered.items.len - 1];
    try testing.expect(bel_list.len > 0);
    for ([_][]const u8{
        "T3", "Cw", "Lr", "M",  "Sc7", "U",  "Ts3", "B",
        "F",  "Gs", "Go", "Sy", "H",   "No", "Sx",  "P",
    }) |code| {
        try testing.expect(std.mem.indexOf(u8, bel_list, code) != null);
    }
    // Ambiguous width and Unicode version are not advertised: this build
    // renders ambiguous as one cell and has no version to state.
    try testing.expect(std.mem.indexOf(u8, bel_list, "Aw") == null);
    try testing.expect(std.mem.indexOf(u8, bel_list, "Uw") == null);

    // ST-terminated query still ends with ST and carries the same list.
    var st: std.ArrayList(u8) = .empty;
    defer st.deinit(testing.allocator);
    th.feed("\x1b]1337;Capabilities\x1b\\");
    try th.ptyWrites(&st, testing.allocator);
    try testing.expect(std.mem.startsWith(u8, st.items, prefix));
    try testing.expect(std.mem.endsWith(u8, st.items, "\x1b\\"));
    try testing.expectEqualStrings(bel_list, st.items[prefix.len .. st.items.len - 2]);

    // Clipboard denied: Cw is withheld, everything else stays.
    th.handler.clipboard_write = .deny;
    var denied: std.ArrayList(u8) = .empty;
    defer denied.deinit(testing.allocator);
    th.feed("\x1b]1337;Capabilities\x07");
    try th.ptyWrites(&denied, testing.allocator);
    try testing.expectEqualStrings(
        "\x1b]1337;Capabilities=T3LrMSc7UTs3BFGsGoSyHNoSxP\x07",
        denied.items,
    );
}

test "OSC 1337: the capabilities reply withholds features disabled by config" {
    const testing = std.testing;

    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);

    var answered: std.ArrayList(u8) = .empty;
    defer answered.deinit(testing.allocator);

    // Each setting removes only the code for the feature it disables.
    th.handler.mouse_reporting = false;
    th.handler.desktop_notifications = false;
    th.handler.progress_style = false;
    th.feed("\x1b]1337;Capabilities\x07");
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings(
        "\x1b]1337;Capabilities=T3CwLrSc7UTs3BFGsGoSyHSx\x07",
        answered.items,
    );
    answered.clearRetainingCapacity();

    th.handler.mouse_reporting = true;
    th.feed("\x1b]1337;Capabilities\x07");
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings(
        "\x1b]1337;Capabilities=T3CwLrMSc7UTs3BFGsGoSyHSx\x07",
        answered.items,
    );
    answered.clearRetainingCapacity();

    th.handler.desktop_notifications = true;
    th.feed("\x1b]1337;Capabilities\x07");
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings(
        "\x1b]1337;Capabilities=T3CwLrMSc7UTs3BFGsGoSyHNoSx\x07",
        answered.items,
    );
    answered.clearRetainingCapacity();

    th.handler.progress_style = true;
    th.feed("\x1b]1337;Capabilities\x07");
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings(
        "\x1b]1337;Capabilities=T3CwLrMSc7UTs3BFGsGoSyHNoSxP\x07",
        answered.items,
    );

    // Clipboard deny still withholds Cw beside the disabled settings.
    th.handler.clipboard_write = .deny;
    th.handler.desktop_notifications = false;
    answered.clearRetainingCapacity();
    th.feed("\x1b]1337;Capabilities\x07");
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings(
        "\x1b]1337;Capabilities=T3LrMSc7UTs3BFGsGoSyHSxP\x07",
        answered.items,
    );

    // Zero image storage, a static title, and disabled OSC 8 links each
    // remove their own code too.
    th.handler.clipboard_write = .allow;
    th.handler.desktop_notifications = true;
    th.handler.image_storage_limit = 0;
    answered.clearRetainingCapacity();
    th.feed("\x1b]1337;Capabilities\x07");
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings(
        "\x1b]1337;Capabilities=T3CwLrMSc7UTs3BFGsGoSyHNoP\x07",
        answered.items,
    );
    answered.clearRetainingCapacity();

    th.handler.image_storage_limit = 320 * 1000 * 1000;
    th.handler.static_title = true;
    th.feed("\x1b]1337;Capabilities\x07");
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings(
        "\x1b]1337;Capabilities=T3CwLrMSc7UBFGsGoSyHNoSxP\x07",
        answered.items,
    );
    answered.clearRetainingCapacity();

    th.handler.static_title = false;
    th.handler.link_osc8 = false;
    th.feed("\x1b]1337;Capabilities\x07");
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings(
        "\x1b]1337;Capabilities=T3CwLrMSc7UTs3BFGsGoSyNoSxP\x07",
        answered.items,
    );
}

test "OSC 1337: the reply ends with the terminator the query used" {
    // A program that ends its request with ST may be reading for ST and
    // never consume a BEL. The reply ends the way the request did, which
    // is what this file already does for OSC 99 and the colour queries.
    const testing = std.testing;

    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);

    th.feed("\x1b]1337;Capabilities\x1b\\");

    var answered: std.ArrayList(u8) = .empty;
    defer answered.deinit(testing.allocator);
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings(
        "\x1b]1337;Capabilities=T3CwLrMSc7UTs3BFGsGoSyHNoSxP\x1b\\",
        answered.items,
    );
}

test "OSC 1337: a capabilities reply-shaped sequence is not answered" {
    const testing = std.testing;

    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);

    // `Capabilities=<list>` is the shape of the reply, not of the query.
    // Answering it would let one terminal's reply trigger another's. The
    // empty list is covered too, because that is this build's own reply:
    // if it were a query, a program echoing the reply would loop.
    th.feed("\x1b]1337;Capabilities=ReportCellSize\x07");
    th.feed("\x1b]1337;Capabilities=\x07");

    var answered: std.ArrayList(u8) = .empty;
    defer answered.deinit(testing.allocator);
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqual(@as(usize, 0), answered.items.len);
}

// The colour queries below are the apprt's own report path, which is the
// one the shipped app answers on. The library has its own tests for its
// path; these go through `ptyWrites` so what they assert is the bytes a
// program would receive from this one.
//
// Every sequence here goes through `feedAlloc`, the stream the app
// builds. A colour OSC with a body is captured only when the parser has
// an allocator, and `feed` passes none: through it every colour set and
// every numbered colour query is dropped before it reaches the handler.
// So each test that asserts silence also sets a colour and asks for it,
// and expects the reply: that is what shows its queries arrived at all.

test "OSC 17 and 19: the apprt answers the configured selection colours, a set one, and a reset back to them" {
    const testing = std.testing;

    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);

    // What Termio leaves for an unconfigured selection: the selection
    // background is the foreground, the selection foreground the
    // background.
    th.term.colors.foreground = .init(.{ .r = 0x0d, .g = 0x0e, .b = 0x0f });
    th.term.colors.background = .init(.{ .r = 0x0a, .g = 0x0b, .b = 0x0c });
    th.term.colors.highlight_background = .init(.{ .r = 0x0d, .g = 0x0e, .b = 0x0f });
    th.term.colors.highlight_foreground = .init(.{ .r = 0x0a, .g = 0x0b, .b = 0x0c });

    var answered: std.ArrayList(u8) = .empty;
    defer answered.deinit(testing.allocator);

    // With no program set, each query answers the configured default,
    // and each reply ends the way its query did.
    th.feedAlloc("\x1b]17;?\x07");
    th.feedAlloc("\x1b]19;?\x1b\\");
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings(
        "\x1b]17;rgb:0d0d/0e0e/0f0f\x07\x1b]19;rgb:0a0a/0b0b/0c0c\x1b\\",
        answered.items,
    );

    // A program's set overrides it.
    answered.clearRetainingCapacity();
    th.feedAlloc("\x1b]17;rgb:11/22/33\x1b\\");
    th.feedAlloc("\x1b]19;rgb:44/55/66\x1b\\");
    th.feedAlloc("\x1b]17;?\x07");
    th.feedAlloc("\x1b]19;?\x07");
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings(
        "\x1b]17;rgb:1111/2222/3333\x07\x1b]19;rgb:4444/5555/6666\x07",
        answered.items,
    );

    // OSC 117 / 119 restore the configured default, not silence: the app
    // gave both a value at init.
    answered.clearRetainingCapacity();
    th.feedAlloc("\x1b]117\x1b\\");
    th.feedAlloc("\x1b]119\x1b\\");
    th.feedAlloc("\x1b]17;?\x07");
    th.feedAlloc("\x1b]19;?\x07");
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings(
        "\x1b]17;rgb:0d0d/0e0e/0f0f\x07\x1b]19;rgb:0a0a/0b0b/0c0c\x07",
        answered.items,
    );
}

test "OSC 5: the apprt answers the configured bold colour, a set one, and a reset back to it" {
    const testing = std.testing;

    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);

    // What Termio leaves for an unconfigured `bold-color`: the foreground,
    // because bold text with no colour of its own is drawn in the
    // foreground. (xterm's `colorBD` is a resource xterm does not draw
    // with unless OSC 6 is on, and there is no OSC 6 here.)
    th.term.colors.foreground = .init(.{ .r = 0x0d, .g = 0x0e, .b = 0x0f });
    th.term.colors.bold = .init(.{ .r = 0x0d, .g = 0x0e, .b = 0x0f });

    var answered: std.ArrayList(u8) = .empty;
    defer answered.deinit(testing.allocator);

    // Index 0 is bold; both terminators are answered with the default.
    th.feedAlloc("\x1b]5;0;?\x07");
    th.feedAlloc("\x1b]5;0;?\x1b\\");
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings(
        "\x1b]5;0;rgb:0d0d/0e0e/0f0f\x07\x1b]5;0;rgb:0d0d/0e0e/0f0f\x1b\\",
        answered.items,
    );

    // The other specials have no colour of their own.
    for ([_][]const u8{
        "\x1b]5;1;?\x07",
        "\x1b]5;2;?\x07",
        "\x1b]5;3;?\x07",
        "\x1b]5;4;?\x07",
    }) |query| {
        answered.clearRetainingCapacity();
        th.feedAlloc(query);
        try th.ptyWrites(&answered, testing.allocator);
        try testing.expectEqual(@as(usize, 0), answered.items.len);
    }

    // A program's set overrides the default; OSC 105 restores it.
    th.feedAlloc("\x1b]5;0;rgb:11/22/33\x1b\\");
    answered.clearRetainingCapacity();
    th.feedAlloc("\x1b]5;0;?\x07");
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings("\x1b]5;0;rgb:1111/2222/3333\x07", answered.items);

    answered.clearRetainingCapacity();
    th.feedAlloc("\x1b]105\x1b\\");
    th.feedAlloc("\x1b]5;0;?\x07");
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings("\x1b]5;0;rgb:0d0d/0e0e/0f0f\x07", answered.items);
}

test "OSC 17 and 19: the apprt answers the current colours when unset" {
    const testing = std.testing;

    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);

    // An unset highlight colour follows the terminal's CURRENT foreground
    // and background, which is what the renderer draws a selection with.
    // Before the reply tracked OSC 10/11 it could not disagree with the
    // screen here; it now must name the colour the screen uses.
    th.feedAlloc("\x1b]11;rgb:0a/0b/0c\x1b\\");
    th.feedAlloc("\x1b]10;rgb:0d/0e/0f\x1b\\");

    var answered: std.ArrayList(u8) = .empty;
    defer answered.deinit(testing.allocator);
    try th.ptyWrites(&answered, testing.allocator);
    answered.clearRetainingCapacity();

    // The selection background is the foreground and the selection
    // foreground the background, each terminated as its query was.
    th.feedAlloc("\x1b]17;?\x07");
    th.feedAlloc("\x1b]19;?\x1b\\");
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings(
        "\x1b]17;rgb:0d0d/0e0e/0f0f\x07\x1b]19;rgb:0a0a/0b0b/0c0c\x1b\\",
        answered.items,
    );

    // A program's set still wins on its own side; the other keeps the
    // background fallback.
    answered.clearRetainingCapacity();
    th.feedAlloc("\x1b]17;rgb:11/22/33\x1b\\");
    th.feedAlloc("\x1b]17;?\x07");
    th.feedAlloc("\x1b]19;?\x07");
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings(
        "\x1b]17;rgb:1111/2222/3333\x07\x1b]19;rgb:0a0a/0b0b/0c0c\x07",
        answered.items,
    );
}

test "OSC 5: the apprt answers bold with the current foreground and the rest stay silent" {
    const testing = std.testing;

    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);

    // xterm numbers its special colours from 0: bold, underline, blink,
    // reverse, italic. Only bold has a colour this build draws with, and
    // that is the terminal's current foreground: bold text with no colour
    // of its own is drawn in it. The other four are drawn without a colour
    // of their own (a reversed cell is the foreground and background
    // swapped), so they stay silent.
    th.feedAlloc("\x1b]10;rgb:0d/0e/0f\x1b\\");

    var answered: std.ArrayList(u8) = .empty;
    defer answered.deinit(testing.allocator);
    try th.ptyWrites(&answered, testing.allocator);
    answered.clearRetainingCapacity();

    // Index 0 answers the foreground, in terminfo.dev's form and in the
    // string-terminated one.
    th.feedAlloc("\x1b]5;0;?\x07");
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings("\x1b]5;0;rgb:0d0d/0e0e/0f0f\x07", answered.items);

    answered.clearRetainingCapacity();
    th.feedAlloc("\x1b]5;0;?\x1b\\");
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings("\x1b]5;0;rgb:0d0d/0e0e/0f0f\x1b\\", answered.items);

    // Indices 1 to 4 are silent, one at a time so a reply has nowhere to
    // hide.
    for (1..5) |i| {
        answered.clearRetainingCapacity();
        var query: [16]u8 = undefined;
        const form = try std.fmt.bufPrint(&query, "\x1b]5;{d};?\x07", .{i});
        th.feedAlloc(form);
        try th.ptyWrites(&answered, testing.allocator);
        try testing.expectEqual(@as(usize, 0), answered.items.len);
    }

    // A numbered colour query on the same stream does reach the handler
    // and is answered, so the silence above is the apprt's decision and
    // not the harness dropping the sequence.
    answered.clearRetainingCapacity();
    th.feedAlloc("\x1b]10;?\x07");
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings("\x1b]10;rgb:0d0d/0e0e/0f0f\x07", answered.items);
}

test "OSC 10: a program's new foreground is what OSC 5 and 17 report" {
    // Uncoloured bold text and selections fall back to the terminal's
    // CURRENT foreground. Once a program sets OSC 10, that is the
    // program's colour, so the reply must follow: answering the configured
    // colour would name one the screen does not draw with.
    const testing = std.testing;

    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);

    // What Termio leaves: a foreground and background, and the derived
    // colours from no selection or bold configuration.
    th.term.colors.foreground = .init(.{ .r = 0x0d, .g = 0x0e, .b = 0x0f });
    th.term.colors.background = .init(.{ .r = 0x0a, .g = 0x0b, .b = 0x0c });
    termio.Termio.applyReplyColorsWith(null, null, null, &th.term.colors);

    var answered: std.ArrayList(u8) = .empty;
    defer answered.deinit(testing.allocator);

    th.feedAlloc("\x1b]10;rgb:aa/bb/cc\x1b\\");
    th.feedAlloc("\x1b]5;0;?\x07");
    th.feedAlloc("\x1b]17;?\x07");
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings(
        "\x1b]5;0;rgb:aaaa/bbbb/cccc\x07\x1b]17;rgb:aaaa/bbbb/cccc\x07",
        answered.items,
    );

    // And a reset restores the configured foreground for both.
    answered.clearRetainingCapacity();
    th.feedAlloc("\x1b]110\x1b\\");
    th.feedAlloc("\x1b]5;0;?\x07");
    th.feedAlloc("\x1b]17;?\x07");
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings(
        "\x1b]5;0;rgb:0d0d/0e0e/0f0f\x07\x1b]17;rgb:0d0d/0e0e/0f0f\x07",
        answered.items,
    );
}

test "colour queries: the apprt is silent, not a panic, when no colour is set" {
    const testing = std.testing;

    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);

    // No foreground and no background at all: neither an override nor a
    // default. The app's own init always sets both, so this state is not
    // reached in the shipped app; it is what a library embedder, or a
    // failed theme, can hand the handler. Each query below used to unwrap
    // one of them with `.?`, which is a panic rather than silence.
    th.term.colors.foreground = .unset;
    th.term.colors.background = .unset;
    th.term.colors.cursor = .unset;
    th.term.colors.highlight_background = .unset;
    th.term.colors.highlight_foreground = .unset;

    var answered: std.ArrayList(u8) = .empty;
    defer answered.deinit(testing.allocator);

    // The highlight queries, which used to unwrap the background and the
    // foreground as fallbacks; the foreground and background themselves;
    // the cursor, which falls back to the foreground; and a special
    // colour, which used to unwrap the foreground outright.
    for ([_][]const u8{
        "\x1b]17;?\x07",
        "\x1b]19;?\x07",
        "\x1b]10;?\x07",
        "\x1b]11;?\x07",
        "\x1b]12;?\x07",
        "\x1b]5;0;?\x07",
        "\x1b]17;?\x1b\\",
        "\x1b]10;?\x1b\\",
    }) |query| {
        th.feedAlloc(query);
        try th.ptyWrites(&answered, testing.allocator);
        try testing.expectEqual(@as(usize, 0), answered.items.len);
    }

    // The queries do reach the handler: with a foreground set again, it
    // is answered. So the silence above is the handler's decision and
    // not a sequence dropped on the way.
    th.feedAlloc("\x1b]10;rgb:0d/0e/0f\x1b\\");
    th.feedAlloc("\x1b]10;?\x07");
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings("\x1b]10;rgb:0d0d/0e0e/0f0f\x07", answered.items);
}

test "kitty clipboard read: targets-only never consumes a one-time grant" {
    const testing = std.testing;

    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);
    const handler = &th.handler;

    try handler.kitty_clipboard_grants.grant(testing.allocator, "otp", .read, true);

    // A listing request must not burn the one-time paste password...
    try testing.expect(!handler.kittyClipboardReadGranted("otp", 0));
    // ...so the follow-up data read is still granted, exactly once.
    try testing.expect(handler.kittyClipboardReadGranted("otp", 1));
    try testing.expect(!handler.kittyClipboardReadGranted("otp", 1));
}

test "kitty clipboard write: oversized text replies EFBIG" {
    const testing = std.testing;

    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);
    const handler = &th.handler;
    handler.clipboard_write_limit = 4;

    const begin: terminal.kitty.clipboard.Metadata = .{
        .op = .write,
        .id = "macos",
    };
    try handler.kittyClipboardWriteBegin(&begin, .st);
    const state = handler.kitty_clipboard_write.?;
    try state.data(
        testing.allocator,
        &.{ .op = .wdata, .mime = "text/plain" },
        "SGVsbA==", // "Hell"
    );
    try testing.expectError(error.TooLarge, state.data(
        testing.allocator,
        &.{ .op = .wdata, .mime = "text/plain" },
        "bw==", // "o"
    ));
    try handler.kittyClipboardWriteFinish(state, .EFBIG, .st);
    try testing.expect(handler.kitty_clipboard_write == null);

    const response = th.termio_mailbox.spsc.queue.pop(global.io());
    try testing.expect(response != null);
    const msg = response.?;
    defer msg.deinit();
    switch (msg) {
        .write_alloc => |v| try testing.expectEqualStrings(
            "\x1B]5522;type=write:status=EFBIG:id=macos\x1B\\",
            v.data,
        ),
        else => try testing.expect(false),
    }

    // Teardown leaves no transaction that could be committed and
    // forwarded to the macOS clipboard path.
    try testing.expect(th.termio_mailbox.spsc.queue.pop(global.io()) == null);
}

test "a reader parked on a full app mailbox lets go when teardown latches" {
    // #1266: closing a tab joins its pty reader on the UI thread, and the
    // UI thread is the only drain of the app mailbox. A reader parked on
    // a full mailbox at that moment used to hold the join -- and the
    // window -- for its whole background budget (240 windows of 250 ms).
    // This is that shape: the reader is already inside its wait when the
    // close latches teardown, the way `Exec.stopReadThread` does before
    // every join of the reader. With the token honoured the push gives up within
    // one attempt window; without it this test waits out the minute and
    // fails on the elapsed time.
    const testing = std.testing;
    const io = global.io();
    var h: TestHandler = undefined;
    try h.init(testing.allocator);
    defer h.deinit(testing.allocator);
    h.useArena();

    // A UI thread that is busy elsewhere: every slot taken, none drained.
    var queued: App.Mailbox.Queue.Size = 0;
    while (h.app_mailbox.push(io, .{ .quit = {} }, .{ .instant = {} }) > 0) queued += 1;
    defer _ = h.drain();

    // The close, from the joining side: wait until the reader is parked
    // on the queue, then latch teardown, as `Exec.stopReadThread` does
    // before it joins.
    //
    // The poll is bounded so that a future change that stops the reader
    // parking (it drops, or pushes somewhere else) cannot hang the suite:
    // past the deadline the flag is raised anyway, the reader is released
    // either way, and the assertions below decide.
    const Closer = struct {
        fn run(queue: *App.Mailbox.Queue, flag: *std.atomic.Value(bool)) void {
            const thread_io = global.io();
            const started = std.Io.Timestamp.now(thread_io, .awake);
            while (started.untilNow(thread_io, .awake).toMilliseconds() < 10 * std.time.ms_per_s) {
                queue.mutex.lockUncancelable(thread_io);
                const parked = queue.not_full_waiters > 0;
                queue.mutex.unlock(thread_io);
                if (parked) break;
                std.Thread.yield() catch {};
            }
            flag.store(true, .release);
        }
    };
    const closer = try std.Thread.spawn(
        .{},
        Closer.run,
        .{ h.app_mailbox, &h.handler.teardown },
    );

    // The reader: a fresh shell setting its title.
    const start = std.Io.Timestamp.now(io, .awake);
    h.feed("\x1b]2;pwsh\x07");
    const elapsed_ms = start.untilNow(io, .awake).toMilliseconds();
    closer.join();

    // A latched run is bounded by the closer's 10 s parked-detection
    // poll plus one 250 ms wake window; an unlatched run waits out all
    // 240 windows, 60 s of absolute-deadline timed waits that load can
    // only lengthen. Any bound between those totals separates the two
    // states under load: 30 s clears the latched worst case with margin
    // and only a latch that never fired (or a whole-process suspension)
    // can cross it. The bound moves if the 10 s poll ever grows.
    try testing.expect(elapsed_ms < 30 * std.time.ms_per_s);
    // Given up, not delivered: the queue is exactly as full as it was.
    try testing.expectEqual(queued, h.app_mailbox.len);
}

test "tmux control mode commands survive a full pty write backlog" {
    if (comptime !StreamHandler.tmux_enabled) return error.SkipZigTest;

    const testing = std.testing;

    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);
    const handler = &th.handler;

    // A backlog that is already at its cap.
    th.write_limit = .{ .max = 1 };
    th.write_limit.queued(1);

    // Control mode is opt-in now, and this test's subject is the write
    // backlog, not the gate: it asks what happens to a command inside a
    // session the user did ask for. The gate has its own test below.
    handler.tmux_control_mode = true;

    // A terminal reply is refused at the cap...
    handler.messageWriter(.{ .write_stable = "\x1B[0n" });
    try testing.expect(th.termio_mailbox.spsc.queue.pop(global.io()) == null);

    // ...but a control mode command is not a reply: tmux answers each
    // one with a %begin/%end block the viewer waits for, so dropping it
    // wedges a session the user asked for.
    var enter: terminal.dcs.Command = .{ .tmux = .enter };
    try handler.dcsCommand(&enter);
    var block_end: terminal.dcs.Command = .{ .tmux = .{ .block_end = "" } };
    try handler.dcsCommand(&block_end);
    var session_changed: terminal.dcs.Command = .{ .tmux = .{ .session_changed = .{
        .id = 1,
        .name = "first",
    } } };
    try handler.dcsCommand(&session_changed);

    const queued = th.termio_mailbox.spsc.queue.pop(global.io());
    try testing.expect(queued != null);
    const msg = queued.?;
    defer msg.deinit();
    const command: termio.Message.WriteReq = switch (msg) {
        .write_small => |v| .{ .small = v },
        .write_stable => |v| .{ .stable = v },
        .write_alloc => |v| .{ .alloc = v },
        else => return error.TestUnexpectedResult,
    };
    try testing.expect(std.mem.startsWith(
        u8,
        command.slice(),
        "display-message",
    ));
}

test "pwd: one prompt's OSC 7, 9;9 and 7777 burst reports once" {
    // The burst is Windows-shaped: OSC 9;9 and OSC 7777 both carry a raw
    // Windows path, and only the Windows arm of reportPwd adopts one.
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var h: TestHandler = undefined;
    try h.init(testing.allocator);
    defer h.deinit(testing.allocator);
    h.useArena();

    // What the shipped PowerShell integration writes for one prompt in
    // C:\Users\me, in the order it writes it. The OSC 7 URL spells the drive
    // lower and percent-encodes the path; the other two carry the raw path.
    // All three name one directory, so the surface hears about it once.
    h.feed(
        "\x1b]7;file://MYPC/c:/Users/me\x07" ++
            "\x1b]9;9;C:\\Users\\me\x07" ++
            "\x1b]7777;p;7B2276223A312C22637764223A22433A5C5C55736572735C5C6D65222C2265786974223A302C227368656C6C223A2270777368227D\x07",
    );

    const first = h.drain();
    try testing.expectEqual(@as(usize, 1), first.pwd);
    try testing.expectEqual(@as(usize, 1), first.title);
    try testing.expectEqualStrings("C:\\Users\\me", h.handler.terminal.getPwd().?);

    // A second identical prompt is not news either.
    h.feed("\x1b]9;9;C:\\Users\\me\x07");
    const again = h.drain();
    try testing.expectEqual(@as(usize, 0), again.pwd);
    try testing.expectEqual(@as(usize, 0), again.title);

    // A genuinely new directory is, once, on both counts.
    h.feed(
        "\x1b]7;file://MYPC/c:/Users/me/src\x07" ++
            "\x1b]9;9;C:\\Users\\me\\src\x07",
    );
    const moved = h.drain();
    try testing.expectEqual(@as(usize, 1), moved.pwd);
    try testing.expectEqual(@as(usize, 1), moved.title);
    try testing.expectEqualStrings("C:\\Users\\me\\src", h.handler.terminal.getPwd().?);
}

test "pwd: conhost's quoted OSC 9;9 path is adopted" {
    // conhost synthesizes its own OSC 9;9 for every shell session it
    // proxies, and it wraps the path in double quotes:
    // `ESC]9;9;"C:\dir"BEL`. Windows paths cannot contain a double quote,
    // so the wrapper is unambiguous and the value inside it is the
    // directory; Windows Terminal adopts the same bytes. Before the strip
    // in `reportPwd`, this was a "invalid url in reported pwd" warn at
    // every PowerShell prompt, and the surface kept a stale directory.
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var h: TestHandler = undefined;
    try h.init(testing.allocator);
    defer h.deinit(testing.allocator);
    h.useArena();

    // The quoted drive path, with the space that makes the wrapper
    // necessary for a shell that does not escape it.
    h.feed("\x1b]9;9;\"C:\\Users\\x\\with space\"\x07");
    const first = h.drain();
    try testing.expectEqual(@as(usize, 1), first.pwd);
    try testing.expectEqual(@as(usize, 1), first.title);
    try testing.expectEqualStrings("C:\\Users\\x\\with space", h.handler.terminal.getPwd().?);

    // The same quoted report at the next prompt is not news: the stripped
    // value goes through the ordinary dedupe, not around it.
    h.feed("\x1b]9;9;\"C:\\Users\\x\\with space\"\x07");
    const again = h.drain();
    try testing.expectEqual(@as(usize, 0), again.pwd);
    try testing.expectEqual(@as(usize, 0), again.title);

    // The unquoted form the fork's own integration writes is unchanged.
    h.feed("\x1b]9;9;C:\\Users\\x\\with space\\src\x07");
    const moved = h.drain();
    try testing.expectEqual(@as(usize, 1), moved.pwd);
    try testing.expectEqual(@as(usize, 1), moved.title);
    try testing.expectEqualStrings("C:\\Users\\x\\with space\\src", h.handler.terminal.getPwd().?);
}

test "pwd: what counts as a plausible directory name" {
    // Runs on every platform, unlike the end-to-end test below, which needs
    // the Windows raw-path arm. The defect this guards is NOT Windows-only:
    // an OSC 7 URL is percent-decoded on every platform, so `%00` reached
    // the pwd everywhere.
    const testing = std.testing;

    // Always fine, whatever the host.
    try testing.expect(StreamHandler.isPlausiblePwd("C:\\Users\\me"));
    try testing.expect(StreamHandler.isPlausiblePwd("/home/me/src"));
    // High bytes are UTF-8 continuations, not controls.
    try testing.expect(StreamHandler.isPlausiblePwd("/home/me/\u{00e9}t\u{00e9}"));
    try testing.expect(StreamHandler.isPlausiblePwd("/home/me/\u{1f600}"));

    // Refused everywhere: NUL truncates at the C ABI, so the two sides of
    // the boundary would hold different paths...
    try testing.expect(!StreamHandler.isPlausiblePwd("/home/me\x00evil"));
    // ...and invalid UTF-8 comes back as U+FFFD on the far side, which is
    // the same disagreement arriving by another road. An unpaired
    // surrogate, and a stray C1 byte:
    try testing.expect(!StreamHandler.isPlausiblePwd("/home/me/\xed\xa0\x80"));
    try testing.expect(!StreamHandler.isPlausiblePwd("/home/me/\x9b"));

    // The rest of C0 and DEL are a Windows rule, because Win32 cannot
    // create such a directory -- so a report carrying one is necessarily a
    // fabrication. On POSIX they are legal filename bytes, and refusing
    // them would drop a real directory AND leave the previous one standing.
    const legal_on_posix = [_][]const u8{ "/home/me/a\tb", "/home/me/a\nb", "/home/me/a\x1bb", "/home/me/a\x7fb" };
    for (legal_on_posix) |path| {
        try testing.expectEqual(
            comptime builtin.target.os.tag != .windows,
            StreamHandler.isPlausiblePwd(path),
        );
    }
}

test "pwd: a reported directory carrying control characters is refused" {
    // The VT parser drops raw C0 before an OSC string is assembled, which is
    // why this went unnoticed: OSC 7 percent-decodes AFTER that, so `%0A`,
    // `%1B` and `%07` travel as ordinary ASCII and become real control bytes
    // in the path. OSC 9;9 needs no trick -- the parse table admits DEL as
    // payload. Either way the surface must keep the directory it had.
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var h: TestHandler = undefined;
    try h.init(testing.allocator);
    defer h.deinit(testing.allocator);
    h.useArena();

    // A good directory first, so a refusal has something it must not replace
    // -- and so this cannot pass merely because nothing was ever set.
    h.feed("\x1b]9;9;C:\\Users\\me\x07");
    _ = h.drain();
    try testing.expectEqualStrings("C:\\Users\\me", h.handler.terminal.getPwd().?);

    // A newline, an ESC and a BEL -- all reached through percent-decoding,
    // all past the parser's C0 filter. The decoded ESC never re-enters the
    // parser; it lands in the pwd, and from there in the title buffer.
    h.feed("\x1b]7;file://MYPC/c:/Users/me%0A%1B]0;X%07evil\x07");
    // A raw DEL, which the parse table hands through as payload.
    h.feed("\x1b]9;9;C:\\Users\\me\x7fevil\x07");
    // And a NUL, which is legal in the slice but truncates at the C ABI, so
    // the two sides of the boundary would disagree about the path.
    h.feed("\x1b]7;file://MYPC/c:/Users/me%00evil\x07");

    const refused = h.drain();
    try testing.expectEqual(@as(usize, 0), refused.pwd);
    try testing.expectEqual(@as(usize, 0), refused.title);
    try testing.expectEqualStrings("C:\\Users\\me", h.handler.terminal.getPwd().?);

    // The guard refuses those bytes, not every path after them.
    h.feed("\x1b]9;9;C:\\Users\\me\\src\x07");
    try testing.expectEqual(@as(usize, 1), h.drain().pwd);
    try testing.expectEqualStrings("C:\\Users\\me\\src", h.handler.terminal.getPwd().?);
}

test "pwd: a title an application set survives the next prompt's burst" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var h: TestHandler = undefined;
    try h.init(testing.allocator);
    defer h.deinit(testing.allocator);
    h.useArena();

    // The window title tracks the folder until an application claims it.
    // That is the behaviour the dedupe must not disturb in either direction:
    // the folder still sets the title while no one else has, and stops the
    // moment someone does.
    h.feed("\x1b]9;9;C:\\Users\\me\x07");
    try testing.expectEqual(@as(usize, 1), h.drain().title);
    try testing.expect(!h.handler.seen_title);

    h.feed("\x1b]0;vim\x07");
    _ = h.drain();
    try testing.expect(h.handler.seen_title);

    // A new directory still moves the pwd, and no longer touches the title.
    h.feed("\x1b]9;9;C:\\Users\\me\\src\x07");
    const after = h.drain();
    try testing.expectEqual(@as(usize, 1), after.pwd);
    try testing.expectEqual(@as(usize, 0), after.title);
    try testing.expectEqualStrings("vim", h.handler.terminal.getTitle().?);
}

test "pwd: the first report of a session is not swallowed by the spawn cwd" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var h: TestHandler = undefined;
    try h.init(testing.allocator);
    defer h.deinit(testing.allocator);
    h.useArena();

    // `Exec.initTerminal` seeds the pwd slot from the subprocess's own
    // working directory and sends no surface message, so the first prompt in
    // that directory matches a value the surface was never told. Comparing
    // the pwd alone would drop the first `pwd_change` of every session.
    try h.term.setPwd("C:\\Users\\me");

    h.feed("\x1b]9;9;C:\\Users\\me\x07");
    const counts = h.drain();
    try testing.expectEqual(@as(usize, 1), counts.pwd);
    try testing.expectEqual(@as(usize, 1), counts.title);
}

test "stream handler refuses and frees an owned write at the backlog cap" {
    const testing = std.testing;

    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);
    const handler = &th.handler;

    // A backlog that is already at its cap, so every advisory write is
    // refused rather than queued.
    th.write_limit = .{ .max = 1 };
    th.write_limit.queued(1);

    // Longer than WriteReq's inline capacity, so this is a .write_alloc
    // that owns its bytes. Refusing it has to free them: the testing
    // allocator fails the test if the drop path forgets.
    const data: []const u8 = "\x1B]11;rgb:1111/2222/3333\x1B\\" ++ "\x1B]11;rgb:1111/2222/3333\x1B\\" ++ "\x1B]11;rgb:1111/2222/3333\x1B\\" ++ "\x1B]11;rgb:1111/2222/3333\x1B\\";
    const msg = try termio.Message.writeReq(testing.allocator, data);
    try testing.expect(msg == .write_alloc);

    handler.messageWriter(msg);
    try testing.expect(th.termio_mailbox.spsc.queue.pop(global.io()) == null);
}

test "color operation: every query in one OSC is answered" {
    const testing = std.testing;

    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);
    const handler = &th.handler;

    // A colour reply is advisory, so it goes out on the droppable path and
    // `messageWriter` weighs it against the pty write backlog. The harness
    // leaves the limit empty, which is the state this test is about: nothing
    // outstanding, so the question is whether every query is answered, not
    // whether a full backlog refuses them.
    handler.osc_color_report_format = .@"16-bit";

    // Enough replies to overflow any fixed reply buffer. A program can
    // legitimately query the whole palette in one sequence.
    const count = 100;
    var requests: terminal.osc.color.List = .{};
    defer requests.deinit(testing.allocator);
    for (0..count) |i| try requests.append(testing.allocator, .{
        .query = .{ .palette = @intCast(i) },
    });

    try handler.colorOperation(.osc_4, &requests, .st);

    const response = th.termio_mailbox.spsc.queue.pop(global.io());
    try testing.expect(response != null);
    const msg = response.?;
    defer msg.deinit();
    switch (msg) {
        .write_alloc => |v| try testing.expectEqual(
            @as(usize, count),
            std.mem.count(u8, v.data, "\x1b]4;"),
        ),
        else => try testing.expect(false),
    }
}

test "color operation: a full palette query is answered in full" {
    const testing = std.testing;

    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);
    const handler = &th.handler;

    // The harness leaves the backlog empty, so nothing is refused for a
    // reason this test is not about.
    handler.osc_color_report_format = .@"16-bit";

    // The whole palette in one sequence, in the widest report format, is the
    // largest reply a program has any reason to ask for.
    var requests: terminal.osc.color.List = .{};
    defer requests.deinit(testing.allocator);
    for (0..256) |i| try requests.append(testing.allocator, .{
        .query = .{ .palette = @intCast(i) },
    });

    try handler.colorOperation(.osc_4, &requests, .st);

    const response = th.termio_mailbox.spsc.queue.pop(global.io());
    try testing.expect(response != null);
    const msg = response.?;
    defer msg.deinit();
    switch (msg) {
        .write_alloc => |v| {
            try testing.expectEqual(
                @as(usize, 256),
                std.mem.count(u8, v.data, "\x1b]4;"),
            );
            try testing.expect(std.mem.startsWith(u8, v.data, "\x1b]4;0;rgb:"));
            try testing.expect(std.mem.indexOf(u8, v.data, "\x1b]4;255;rgb:") != null);

            // The bound has to sit well clear of this, not just above it.
            try testing.expect(v.data.len * 4 < color_report_limit);
        },
        else => try testing.expect(false),
    }
}

test "color operation: the reply to one OSC is bounded" {
    const testing = std.testing;

    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);
    const handler = &th.handler;

    // The harness leaves the backlog empty, so the reply is cut by
    // `color_report_limit` and not by the pty write backlog. The two bounds
    // are independent and this test is the first one's.
    handler.osc_color_report_format = .@"16-bit";

    // Far more queries than there are colours to ask about, which is what a
    // sequence built to make us allocate looks like: without a bound the
    // reply is proportional to the query count.
    const count = 20000;
    var requests: terminal.osc.color.List = .{};
    defer requests.deinit(testing.allocator);
    for (0..count) |i| try requests.append(testing.allocator, .{
        .query = .{ .palette = @intCast(i % 256) },
    });

    try handler.colorOperation(.osc_4, &requests, .st);

    const response = th.termio_mailbox.spsc.queue.pop(global.io());
    try testing.expect(response != null);
    const msg = response.?;
    defer msg.deinit();
    switch (msg) {
        .write_alloc => |v| {
            try testing.expect(v.data.len <= color_report_limit);

            // Cutting the reply between answers rather than inside one means
            // every answer the program does get is still parseable.
            try testing.expect(std.mem.endsWith(u8, v.data, "\x1b\\"));
            try testing.expectEqual(
                std.mem.count(u8, v.data, "\x1b]4;"),
                std.mem.count(u8, v.data, "\x1b\\"),
            );
        },
        else => try testing.expect(false),
    }
}

test "tmux control mode: a program cannot enter it unless configured" {
    if (comptime !StreamHandler.tmux_enabled) return error.SkipZigTest;

    const testing = std.testing;

    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);
    const handler = &th.handler;

    var enter: terminal.dcs.Command = .{ .tmux = .enter };
    try handler.dcsCommand(&enter);
    try testing.expect(handler.tmux_viewer == null);

    // With the option on, the existing behaviour is unchanged.
    handler.tmux_control_mode = true;
    try handler.dcsCommand(&enter);
    try testing.expect(handler.tmux_viewer != null);

    var exit: terminal.dcs.Command = .{ .tmux = .exit };
    try handler.dcsCommand(&exit);
    try testing.expect(handler.tmux_viewer == null);
}

test "DA1: what the parser answers is what the pty reader sends" {
    // conpty's startup request is answered by the pty reader before the parser
    // ever sees it, with a string of its own (src/termio/conpty_handshake.zig),
    // and a reply that drifted from the terminal's own would tell conpty
    // something this terminal does not say about itself. So the two are pinned
    // against each other here - against a real parser run, not against a
    // second copy of the literal, which stays green through any edit to either
    // file (deblasis/wintty#1268).
    //
    // The claim is scoped to the deny arm, and that is the whole of it: a
    // build that allows clipboard writes answers with 52 in the list, and the
    // reader sends the deny form to conpty regardless, because a handshake
    // answered with more than the terminal would claim is the worse of the two.
    const testing = std.testing;

    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);

    var answered: std.ArrayList(u8) = .empty;
    defer answered.deinit(testing.allocator);

    // With clipboard writes allowed the answer carries 52, so the deny arm
    // below is answering for a config that exists rather than for every one.
    th.handler.clipboard_write = .allow;
    th.feed("\x1b[c");
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings("\x1b[?62;4;22;52c", answered.items);

    answered.clearRetainingCapacity();
    th.handler.clipboard_write = .deny;
    th.feed("\x1b[c");
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings(conpty_handshake.DA1_REPLY, answered.items);

    // Zero image storage omits the sixel capability from DA1 as well.
    th.handler.clipboard_write = .allow;
    th.handler.image_storage_limit = 0;
    answered.clearRetainingCapacity();
    th.feed("\x1b[c");
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings("\x1b[?62;22;52c", answered.items);

    answered.clearRetainingCapacity();
    th.handler.clipboard_write = .deny;
    th.feed("\x1b[c");
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings("\x1b[?62;22c", answered.items);
}

test "DA3: the apprt answers with the library's framed tertiary reply" {
    // DECRPTUI. The reply is a DCS frame carrying an eight-hex unit id,
    // not a DA1-shaped answer. All zeros, the conventional emulator
    // answer: this terminal has no unit id, and the encoder's default is
    // zero. The frame is owned by the terminal library's encoder; this
    // pins that the apprt sends exactly what that encoder produces for
    // this build, so the two answer paths cannot drift apart.
    const testing = std.testing;

    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);

    th.feed("\x1b[=c");

    var answered: std.ArrayList(u8) = .empty;
    defer answered.deinit(testing.allocator);
    try th.ptyWrites(&answered, testing.allocator);

    var expected: [40]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&expected);
    try (terminal.device_attributes.Tertiary{}).encode(&writer);
    try testing.expectEqualStrings(writer.buffered(), answered.items);
    try testing.expectEqualStrings("\x1bP!|00000000\x1b\\", answered.items);
}

test "conpty handshake: a request split at the seam leaves the parser nothing to abort" {
    // The reader-shaped composition: conpty's preamble cut mid-request the
    // way a pipe read can deliver it, the reader's own filter over each
    // chunk, and every filtered chunk handed to one real parser, in order.
    // After the request the child's first output arrives, and it opens with
    // ordinary text, not with an ESC: whatever the first chunk rode out with
    // must not be sitting in the parser's CSI state, or the banner's first
    // byte is consumed as a sequence final and never renders. Behind it run
    // the two protocol subjects the recorded window exercised: an OSC 7 cwd
    // the tab reports, and a DECRQM 2026 asked inside the batch that set it
    // (the DECRPM report for set is 1; 2 is reset).
    const testing = std.testing;

    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);
    th.useArena();

    var hs: conpty_handshake.Handshake = .{};
    var stream: terminal.Stream(*StreamHandler) = .init(.{ .handler = &th.handler });

    // The reader's layout: the chunk lives at CARRY_MAX in the reader's
    // buffer, with the reserved head behind it.
    var buf: [conpty_handshake.CARRY_MAX + 128]u8 = undefined;

    const head = "\x1b[1t\x1b[";
    @memcpy(buf[conpty_handshake.CARRY_MAX..][0..head.len], head);
    stream.nextSlice(hs.filter(&buf, head.len).bytes);

    const rest = "cMicrosoft Windows [Version 10.0.26300.4605]\r\n" ++
        "\x1b]7;file://mvt/C:/mvt-cwd-7\x1b\\" ++
        "\x1b[?2026h\x1b[?2026$p";
    @memcpy(buf[conpty_handshake.CARRY_MAX..][0..rest.len], rest);
    const second = hs.filter(&buf, rest.len);
    try testing.expect(second.reply);
    stream.nextSlice(second.bytes);

    // The banner reaches the screen whole.
    const text = try th.handler.terminal.plainString(testing.allocator);
    defer testing.allocator.free(text);
    try testing.expect(
        std.mem.indexOf(u8, text, "Microsoft Windows [Version 10.0.26300.4605]") != null,
    );

    // The request never reached the parser, so it answers DA1 zero times:
    // the only pty write is the DECRPM report for the mode the batch set.
    var answered: std.ArrayList(u8) = .empty;
    defer answered.deinit(testing.allocator);
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings("\x1b[?2026;1$y", answered.items);

    // The tab's cwd is the one the OSC 7 reported. The URL's host is
    // deliberately not this machine's: on Windows the surface is one we
    // spawned, and the host check is skipped by design.
    if (comptime builtin.target.os.tag == .windows) {
        const pwd = th.handler.terminal.getPwd() orelse "";
        try testing.expectEqualStrings("C:\\mvt-cwd-7", pwd);
    }
}

/// What one program status message carried, copied out so the owned report
/// can be released the way a real surface releases it.
const SeenProgramStatus = struct {
    event: apprt.action.ProgramStatus.Event,
    state: apprt.action.ProgramStatus.State = .idle,
    kind: apprt.action.ProgramStatus.Kind = .none,
    progress: i8 = -1,
    id: [128]u8 = undefined,
    id_len: usize = 0,
    app: [32]u8 = undefined,
    app_len: usize = 0,
    title: [192]u8 = undefined,
    title_len: usize = 0,
    message: [256]u8 = undefined,
    message_len: usize = 0,
};

/// Drain the app mailbox and collect every program status message, freeing
/// owned reports. Other messages are released and ignored.
fn drainProgramStatus(th: *TestHandler, out: []SeenProgramStatus) usize {
    var n: usize = 0;
    while (th.app_mailbox.pop(global.io())) |msg| switch (msg) {
        .surface_message => |sm| {
            switch (sm.message) {
                .program_status => |ps| {
                    var seen: SeenProgramStatus = .{ .event = switch (ps) {
                        .report => .report,
                        .reset => .reset,
                        .prompt_start => .prompt_start,
                    } };
                    if (ps == .report) {
                        const r = &ps.report.report;
                        seen.state = r.state;
                        seen.kind = r.kind;
                        seen.progress = r.progress;
                        seen.id_len = r.id_len;
                        @memcpy(seen.id[0..r.id_len], r.idSlice());
                        seen.app_len = r.app_len;
                        @memcpy(seen.app[0..r.app_len], r.appSlice());
                        seen.title_len = r.title_len;
                        @memcpy(seen.title[0..r.title_len], r.titleSlice());
                        seen.message_len = @min(r.message_len, seen.message.len);
                        @memcpy(seen.message[0..seen.message_len], r.messageSlice()[0..seen.message_len]);
                    }
                    if (n < out.len) out[n] = seen;
                    n += 1;
                },
                else => {},
            }
            sm.message.deinit();
        },
        else => {},
    };
    return n;
}

test "program status: the embedder has not opted in by default" {
    // The process-wide default every surface starts from. OSS and sponsor
    // never call ghostty_app_set_program_status, so this is what they run.
    try std.testing.expect(!termio.program_status.enabled.load(.acquire));

    var th: TestHandler = undefined;
    try th.init(std.testing.allocator);
    defer th.deinit(std.testing.allocator);
    try std.testing.expectEqual(
        @as(*const std.atomic.Value(bool), &termio.program_status.enabled),
        th.handler.program_status,
    );
}

test "program status: not opted in, the query gets no reply and nothing reaches the surface" {
    const testing = std.testing;
    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);
    var enabled: std.atomic.Value(bool) = .init(false);
    th.handler.program_status = &enabled;

    th.feed("\x1b]7501;?\x1b\\" ++ "\x1b]7501;?\x07" ++
        "\x1b]7501;state=blocked:kind=permission:msg=QXBwbHk/\x1b\\" ++
        "\x1b]133;A\x07" ++ "\x1bc");

    var answered: std.ArrayList(u8) = .empty;
    defer answered.deinit(testing.allocator);
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expect(std.mem.indexOf(u8, answered.items, "7501") == null);

    var seen: [8]SeenProgramStatus = undefined;
    try testing.expectEqual(@as(usize, 0), drainProgramStatus(&th, &seen));
}

test "program status: opted in, the reply is the spec body, ended with the query's own terminator" {
    // What the app's pty reader sends must be byte-identical to what
    // libghostty-vt's handler writes (stream_terminal.zig, the
    // `program_status` query arm): both compose
    // `osc.program_status.query_reply`, so a drift in either is a drift in
    // this string. Asserting against a second literal here would only prove
    // the file agrees with itself.
    const testing = std.testing;
    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);
    var enabled: std.atomic.Value(bool) = .init(true);
    th.handler.program_status = &enabled;
    const reply = "\x1b]7501;" ++ terminal.osc.program_status.query_reply;

    var answered: std.ArrayList(u8) = .empty;
    defer answered.deinit(testing.allocator);

    th.feed("\x1b]7501;?\x1b\\");
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings(reply ++ "\x1b\\", answered.items);

    answered.clearRetainingCapacity();
    th.feed("\x1b]7501;?\x07");
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings(reply ++ "\x07", answered.items);

    // The query is not a report.
    var seen: [8]SeenProgramStatus = undefined;
    try testing.expectEqual(@as(usize, 0), drainProgramStatus(&th, &seen));

    // Turning it off again takes effect on the next query.
    enabled.store(false, .release);
    answered.clearRetainingCapacity();
    th.feed("\x1b]7501;?\x1b\\");
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings("", answered.items);
}

/// Count the OSC 7501 replies among what the handler queued for the pty.
/// `ptyWrites` concatenates every queued write, so replies are counted by
/// their introducer rather than assumed to be one write each.
fn countReplies(answered: []const u8) usize {
    return std.mem.count(u8, answered, "\x1b]7501;");
}

test "program status: a burst of queries gets the burst allowance, then silence" {
    // A reply is typed into every reader of the console (ConPTY cannot
    // address only the asker), so an unbounded reply count is unbounded
    // typed input. One read carrying a thousand queries is answered a
    // bounded number of times. The test owns the clock, so this is the same
    // number on a loaded machine as on an idle one.
    const testing = std.testing;
    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);
    var enabled: std.atomic.Value(bool) = .init(true);
    th.handler.program_status = &enabled;

    var query: std.ArrayList(u8) = .empty;
    defer query.deinit(testing.allocator);
    for (0..1000) |_| try query.appendSlice(testing.allocator, "\x1b]7501;?\x1b\\");
    th.feed(query.items);

    var answered: std.ArrayList(u8) = .empty;
    defer answered.deinit(testing.allocator);
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqual(
        @as(usize, StreamHandler.ReplyBudget.burst),
        countReplies(answered.items),
    );
}

test "program status: the reply budget refills one per interval" {
    const testing = std.testing;
    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);
    var enabled: std.atomic.Value(bool) = .init(true);
    th.handler.program_status = &enabled;
    const budget = StreamHandler.ReplyBudget;

    var answered: std.ArrayList(u8) = .empty;
    defer answered.deinit(testing.allocator);

    // Empty the budget.
    for (0..budget.burst) |_| th.feed("\x1b]7501;?\x1b\\");
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqual(@as(usize, budget.burst), countReplies(answered.items));

    // One interval short of the last refill point: still nothing.
    th.handler.reply_now_ms = th.handler.reply_now_ms.? + budget.interval_ms - 1;
    th.feed("\x1b]7501;?\x1b\\");
    answered.clearRetainingCapacity();
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqual(@as(usize, 0), countReplies(answered.items));

    // On the interval: exactly one more, and a second query in the same
    // instant is refused.
    th.handler.reply_now_ms = th.handler.reply_now_ms.? + 1;
    th.feed("\x1b]7501;?\x1b\\" ++ "\x1b]7501;?\x1b\\");
    answered.clearRetainingCapacity();
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqual(@as(usize, 1), countReplies(answered.items));
}

test "program status: a long idle refills the budget to the allowance, not past it" {
    const testing = std.testing;
    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);
    var enabled: std.atomic.Value(bool) = .init(true);
    th.handler.program_status = &enabled;
    const budget = StreamHandler.ReplyBudget;

    // Empty it, then let forty intervals pass.
    var answered: std.ArrayList(u8) = .empty;
    defer answered.deinit(testing.allocator);
    for (0..budget.burst) |_| th.feed("\x1b]7501;?\x1b\\");
    try th.ptyWrites(&answered, testing.allocator);
    th.handler.reply_now_ms = th.handler.reply_now_ms.? + 40 * budget.interval_ms;

    var query: std.ArrayList(u8) = .empty;
    defer query.deinit(testing.allocator);
    for (0..100) |_| try query.appendSlice(testing.allocator, "\x1b]7501;?\x1b\\");
    th.feed(query.items);
    // Only what the idle period allowed: the first drain above already
    // holds the replies that emptied the budget.
    answered.clearRetainingCapacity();
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqual(@as(usize, budget.burst), countReplies(answered.items));
}

test "program status: the budget never refuses another terminal response" {
    // The budget gates exactly one call site, the 7501 reply. With the
    // budget empty, a cursor position report asked for in the same breath
    // is still answered. (User keystrokes never enter the handler at all:
    // they go Surface.keyCallback -> the termio mailbox directly.)
    const testing = std.testing;
    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);
    var enabled: std.atomic.Value(bool) = .init(true);
    th.handler.program_status = &enabled;

    for (0..StreamHandler.ReplyBudget.burst) |_| th.feed("\x1b]7501;?\x1b\\");
    var answered: std.ArrayList(u8) = .empty;
    defer answered.deinit(testing.allocator);
    try th.ptyWrites(&answered, testing.allocator);

    th.feed("\x1b[6n");
    answered.clearRetainingCapacity();
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expect(std.mem.startsWith(u8, answered.items, "\x1b["));
    try testing.expect(std.mem.endsWith(u8, answered.items, "R"));

    // ...while the 7501 reply, same instant, is still refused.
    th.feed("\x1b]7501;?\x1b\\");
    answered.clearRetainingCapacity();
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqual(@as(usize, 0), countReplies(answered.items));
}

test "program status: the budget is per surface" {
    const testing = std.testing;
    var a: TestHandler = undefined;
    try a.init(testing.allocator);
    defer a.deinit(testing.allocator);
    var b: TestHandler = undefined;
    try b.init(testing.allocator);
    defer b.deinit(testing.allocator);
    var enabled: std.atomic.Value(bool) = .init(true);
    a.handler.program_status = &enabled;
    b.handler.program_status = &enabled;

    // Surface A spends its whole budget.
    for (0..StreamHandler.ReplyBudget.burst) |_| a.feed("\x1b]7501;?\x1b\\");
    var spent: std.ArrayList(u8) = .empty;
    defer spent.deinit(testing.allocator);
    try a.ptyWrites(&spent, testing.allocator);
    try testing.expectEqual(
        @as(usize, StreamHandler.ReplyBudget.burst),
        countReplies(spent.items),
    );

    // Surface B, same instant, still has all of its allowance.
    b.feed("\x1b]7501;?\x1b\\");
    var fresh: std.ArrayList(u8) = .empty;
    defer fresh.deinit(testing.allocator);
    try b.ptyWrites(&fresh, testing.allocator);
    try testing.expectEqual(@as(usize, 1), countReplies(fresh.items));
}

test "program status: a run answers at most its total, then stops" {
    // One reply a second is still typed input every second, and a cmd.exe
    // input line stops at 8191 characters. Paced at the rate limit, a run
    // still stops after ReplyBudget.per_run replies.
    const testing = std.testing;
    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);
    var enabled: std.atomic.Value(bool) = .init(true);
    th.handler.program_status = &enabled;
    const budget = StreamHandler.ReplyBudget;

    var answered: std.ArrayList(u8) = .empty;
    defer answered.deinit(testing.allocator);

    for (0..budget.per_run) |_| {
        th.feed("\x1b]7501;?\x1b\\");
        th.handler.reply_now_ms = th.handler.reply_now_ms.? + budget.interval_ms;
    }
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqual(@as(usize, budget.per_run), countReplies(answered.items));

    // One more interval, one more query: the rate allows it, the run does not.
    th.feed("\x1b]7501;?\x1b\\");
    th.handler.reply_now_ms = th.handler.reply_now_ms.? + budget.interval_ms;
    answered.clearRetainingCapacity();
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqual(@as(usize, 0), countReplies(answered.items));

    // A new run answers again.
    th.handler.resetReplyBudget();
    th.feed("\x1b]7501;?\x1b\\");
    answered.clearRetainingCapacity();
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqual(@as(usize, 1), countReplies(answered.items));
}

test "program status: a new child's restart reaches the budget" {
    // The budget only learns a run ended through Surface.restartChildInner.
    // A Surface needs an app, a window and a backend, so nothing in this
    // suite builds one, and deleting that one call would leave every other
    // test green. This pins the call the suite cannot reach.
    try std.testing.expect(
        std.mem.indexOf(u8, @embedFile("../Surface.zig"), "handler.resetReplyBudget();") != null,
    );
}

test "program status: a deep idle does not refill the budget" {
    // The idle tracker fires on inactivity, which a quiet child causes. A
    // refill there would let a child spend one run's replies, wait out the
    // timer, and spend another run's -- reopening the bound. The positive
    // test above pins where the reset is; this pins where it is not.
    try std.testing.expect(
        std.mem.indexOf(u8, @embedFile("Termio.zig"), ".resetReplyBudget(") == null,
    );
}

test "program status: a restarted surface starts with a full budget" {
    // A new child commonly queries as it starts. It must not inherit an
    // empty budget from whatever ran before it on the same surface.
    const testing = std.testing;
    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);
    var enabled: std.atomic.Value(bool) = .init(true);
    th.handler.program_status = &enabled;

    for (0..StreamHandler.ReplyBudget.burst) |_| th.feed("\x1b]7501;?\x1b\\");
    var answered: std.ArrayList(u8) = .empty;
    defer answered.deinit(testing.allocator);
    try th.ptyWrites(&answered, testing.allocator);

    // `Surface.restartChildInner` refills the budget through this, at the
    // same instant, so only the refill can explain what follows.
    th.handler.resetReplyBudget();
    th.feed("\x1b]7501;?\x1b\\");
    answered.clearRetainingCapacity();
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqual(@as(usize, 1), countReplies(answered.items));
}

test "program status: a refill clears the drop count" {
    // Drops are reported per run. A new run must not open with a count of
    // queries the previous one had refused.
    const testing = std.testing;
    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);
    var enabled: std.atomic.Value(bool) = .init(true);
    th.handler.program_status = &enabled;

    // Spend the budget, then refuse several more inside one interval.
    for (0..StreamHandler.ReplyBudget.burst + 5) |_| th.feed("\x1b]7501;?\x1b\\");
    var answered: std.ArrayList(u8) = .empty;
    defer answered.deinit(testing.allocator);
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqual(@as(usize, StreamHandler.ReplyBudget.burst), countReplies(answered.items));
    try testing.expect(th.handler.replyBudgetPendingDrops() > 0);

    th.handler.resetReplyBudget();
    try testing.expectEqual(@as(usize, 0), th.handler.replyBudgetPendingDrops());
    try testing.expectEqual(@as(?u64, null), th.handler.replyBudgetWarnedAt());
}

test "program status: opted in, a report reaches the surface with every field" {
    const testing = std.testing;
    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);
    var enabled: std.atomic.Value(bool) = .init(true);
    th.handler.program_status = &enabled;

    // "Plan" and "Apply?"
    th.feed("\x1b]7501;state=blocked:kind=permission:progress=40:id=a/b" ++
        ":app=terraform:title=UGxhbg==:msg=QXBwbHk/\x07");
    // Absent values are empty, none, or -1; kind is only read when blocked.
    th.feed("\x1b]7501;state=done:kind=auth:progress=10\x1b\\");
    th.feed("\x1b]7501;state=clear:id=a\x1b\\");

    var seen: [8]SeenProgramStatus = undefined;
    try testing.expectEqual(@as(usize, 3), drainProgramStatus(&th, &seen));

    const r = seen[0];
    try testing.expectEqual(apprt.action.ProgramStatus.Event.report, r.event);
    try testing.expectEqual(apprt.action.ProgramStatus.State.blocked, r.state);
    try testing.expectEqual(apprt.action.ProgramStatus.Kind.permission, r.kind);
    try testing.expectEqual(@as(i8, 40), r.progress);
    try testing.expectEqualStrings("a/b", r.id[0..r.id_len]);
    try testing.expectEqualStrings("terraform", r.app[0..r.app_len]);
    try testing.expectEqualStrings("Plan", r.title[0..r.title_len]);
    try testing.expectEqualStrings("Apply?", r.message[0..r.message_len]);

    const d = seen[1];
    try testing.expectEqual(apprt.action.ProgramStatus.State.done, d.state);
    try testing.expectEqual(apprt.action.ProgramStatus.Kind.none, d.kind);
    try testing.expectEqual(@as(i8, -1), d.progress);
    try testing.expectEqual(@as(usize, 0), d.id_len);
    try testing.expectEqual(@as(usize, 0), d.app_len);
    try testing.expectEqual(@as(usize, 0), d.title_len);
    try testing.expectEqual(@as(usize, 0), d.message_len);

    try testing.expectEqual(apprt.action.ProgramStatus.State.clear, seen[2].state);
    try testing.expectEqualStrings("a", seen[2].id[0..seen[2].id_len]);

    // Nothing from a report is ever written back.
    var answered: std.ArrayList(u8) = .empty;
    defer answered.deinit(testing.allocator);
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expect(std.mem.indexOf(u8, answered.items, "7501") == null);
}

test "program status: opted in, RIS is a reset and OSC 133 A a prompt start; DECSTR is neither" {
    const testing = std.testing;
    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);
    var enabled: std.atomic.Value(bool) = .init(true);
    th.handler.program_status = &enabled;

    th.feed("\x1b[!p"); // DECSTR
    var seen: [8]SeenProgramStatus = undefined;
    try testing.expectEqual(@as(usize, 0), drainProgramStatus(&th, &seen));

    th.feed("\x1b]133;A\x07");
    try testing.expectEqual(@as(usize, 1), drainProgramStatus(&th, &seen));
    try testing.expectEqual(apprt.action.ProgramStatus.Event.prompt_start, seen[0].event);

    // A shell may start its prompt without an A: Ghostty's own zsh
    // integration sends only P;k=i once a theme rebuilt PS1, and bash
    // under ble.sh does the same. N and a primary P are a new prompt too.
    for ([_][]const u8{
        "\x1b]133;P;k=i\x07",
        "\x1b]133;P\x07",
        "\x1b]133;N\x07",
    }) |mark| {
        th.feed(mark);
        try testing.expectEqual(@as(usize, 1), drainProgramStatus(&th, &seen));
        try testing.expectEqual(apprt.action.ProgramStatus.Event.prompt_start, seen[0].event);
    }

    // The other prompt marks are not a new prompt: a secondary, right or
    // continuation prompt is the same prompt going on.
    th.feed("\x1b]133;B\x07\x1b]133;C\x07\x1b]133;D;0\x07");
    th.feed("\x1b]133;P;k=s\x07\x1b]133;P;k=r\x07\x1b]133;P;k=c\x07");
    try testing.expectEqual(@as(usize, 0), drainProgramStatus(&th, &seen));

    th.feed("\x1bc");
    try testing.expectEqual(@as(usize, 1), drainProgramStatus(&th, &seen));
    try testing.expectEqual(apprt.action.ProgramStatus.Event.reset, seen[0].event);
}

test "program status: a flood of invalid reports reaches nothing" {
    const testing = std.testing;
    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);
    var enabled: std.atomic.Value(bool) = .init(true);
    th.handler.program_status = &enabled;

    const bad = [_][]const u8{
        "\x1b]7501;id=x\x1b\\", // no state
        "\x1b]7501;state=sleeping\x1b\\", // unknown state
        // Not base64. (A byte outside the value set, like `msg=!!!`, is a
        // malformed pair: skipped, and the rest of the report stands.)
        "\x1b]7501;state=working:msg=A\x1b\\",
        "\x1b]7501;state=working:msg=AQ==\x1b\\", // decodes to a control char
        "\x1b]7501;state=working:id=a//b\x1b\\", // empty id segment
        "\x1b]7501;?x\x1b\\", // not the query
    };
    var i: usize = 0;
    while (i < 200) : (i += 1) for (bad) |b| th.feed(b);

    var seen: [8]SeenProgramStatus = undefined;
    try testing.expectEqual(@as(usize, 0), drainProgramStatus(&th, &seen));
    var answered: std.ArrayList(u8) = .empty;
    defer answered.deinit(testing.allocator);
    try th.ptyWrites(&answered, testing.allocator);
    try testing.expectEqualStrings("", answered.items);
}

test "tmux active_window notification is handled" {
    if (comptime !StreamHandler.tmux_enabled) return error.SkipZigTest;

    const testing = std.testing;

    var mailbox = try termio.Mailbox.initSPSC(testing.allocator);
    defer mailbox.deinit(testing.allocator);

    var mutex: std.Io.Mutex = .init;
    mutex.lockUncancelable(global.io());
    defer mutex.unlock(global.io());

    var renderer_state: renderer.State = .{
        .mutex = &mutex,
        .terminal = undefined,
    };
    var handler: StreamHandler = undefined;
    handler.alloc = testing.allocator;
    handler.termio_mailbox = &mailbox;
    handler.renderer_state = &renderer_state;
    handler.termio_messaged = false;
    handler.tmux_viewer = null;
    handler.tmux_control_mode = true;
    defer if (handler.tmux_viewer) |viewer| {
        viewer.deinit();
        testing.allocator.destroy(viewer);
        handler.tmux_viewer = null;
    };

    var enter_cmd: terminal.dcs.Command = .{ .tmux = .enter };
    try handler.dcsCommand(&enter_cmd);
    try testing.expect(handler.tmux_viewer != null);

    var startup: terminal.dcs.Command = .{ .tmux = .{ .block_end = "" } };
    try handler.dcsCommand(&startup);

    var session: terminal.dcs.Command = .{ .tmux = .{
        .session_changed = .{ .id = 7, .name = "main" },
    } };
    try handler.dcsCommand(&session);
    try testing.expect(handler.termio_messaged);
    if (mailbox.spsc.queue.pop(global.io())) |msg| msg.deinit();

    // %session-window-changed for our session reaches the active_window
    // arm. That arm does not write to the PTY.
    handler.termio_messaged = false;
    var changed: terminal.dcs.Command = .{ .tmux = .{
        .session_window_changed = .{ .session_id = 7, .window_id = 3 },
    } };
    try handler.dcsCommand(&changed);
    try testing.expect(!handler.termio_messaged);
    try testing.expect(mailbox.spsc.queue.pop(global.io()) == null);
    try testing.expect(handler.tmux_viewer != null);

    // Other sessions and pane changes must not write either.
    var other: terminal.dcs.Command = .{ .tmux = .{
        .session_window_changed = .{ .session_id = 99, .window_id = 1 },
    } };
    try handler.dcsCommand(&other);
    var pane: terminal.dcs.Command = .{ .tmux = .{
        .window_pane_changed = .{ .window_id = 3, .pane_id = 1 },
    } };
    try handler.dcsCommand(&pane);
    try testing.expect(!handler.termio_messaged);
    try testing.expect(mailbox.spsc.queue.pop(global.io()) == null);
}

test "CSI > 4: the apprt sets modifyOtherKeys mode 3, and only mode 3, from CSI > 4;3 m" {
    const testing = std.testing;
    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);

    // The sequence the terminfo suite's modify-other-keys-3 row sends.
    // The library handler sets the mode 3 flag for it; before the apprt
    // did too, the encoder read mode 3 as off and a plain key kept typing
    // its character where the row expects CSI 27 ; 1 ; <cp> ~.
    th.feed("\x1b[>4;3m");
    try testing.expect(th.term.flags.modify_other_keys_3);
    try testing.expect(!th.term.flags.modify_other_keys_2);

    // Mode 2 replaces mode 3, as it does in the library.
    th.feed("\x1b[>4;2m");
    try testing.expect(!th.term.flags.modify_other_keys_3);
    try testing.expect(th.term.flags.modify_other_keys_2);

    // Mode 3 replaces mode 2.
    th.feed("\x1b[>4;3m");
    try testing.expect(th.term.flags.modify_other_keys_3);
    try testing.expect(!th.term.flags.modify_other_keys_2);

    // The reset forms clear both, the way the library's handler does.
    th.feed("\x1b[>4m");
    try testing.expect(!th.term.flags.modify_other_keys_3);
    try testing.expect(!th.term.flags.modify_other_keys_2);

    th.feed("\x1b[>4;3m");
    th.feed("\x1b[>4;0m");
    try testing.expect(!th.term.flags.modify_other_keys_3);
    try testing.expect(!th.term.flags.modify_other_keys_2);
}

test "mode 2031: enabling it reports the color scheme once" {
    const testing = std.testing;
    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);

    // Enabling the mode stores it and asks for the current scheme, the
    // same way mode 2033 reports visibility when it is enabled. The
    // report itself is written by the termio thread from the surface's
    // theme, so what the handler queues is the request, forced: the mode
    // may be reset before the termio thread drains the mailbox.
    th.feed("\x1b[?2031h");
    try testing.expect(th.term.modes.get(.report_color_scheme));

    const msg = th.termio_mailbox.spsc.queue.pop(global.io()) orelse
        return error.TestUnexpectedResult;
    defer msg.deinit();
    try testing.expect(msg == .color_scheme_report);
    try testing.expectEqual(true, msg.color_scheme_report.force);
    try testing.expect(th.termio_mailbox.spsc.queue.pop(global.io()) == null);

    // Disabling the mode stores that and says nothing.
    th.feed("\x1b[?2031l");
    try testing.expect(!th.term.modes.get(.report_color_scheme));
    try testing.expect(th.termio_mailbox.spsc.queue.pop(global.io()) == null);

    // Enable and reset in one write still reports the enable: the queued
    // request carries force, so the reset cannot suppress it later.
    th.feed("\x1b[?2031h\x1b[?2031l");
    try testing.expect(!th.term.modes.get(.report_color_scheme));
    const reset_msg = th.termio_mailbox.spsc.queue.pop(global.io()) orelse
        return error.TestUnexpectedResult;
    defer reset_msg.deinit();
    try testing.expect(reset_msg == .color_scheme_report);
    try testing.expectEqual(true, reset_msg.color_scheme_report.force);
    try testing.expect(th.termio_mailbox.spsc.queue.pop(global.io()) == null);
}

test "DECCOLM resizes the grid and asks the surface to follow" {
    const testing = std.testing;
    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);

    // Mode 40 is required: without it DECCOLM is ignored and no window
    // resize is requested.
    th.feed("\x1b[?3h");
    try testing.expectEqual(@as(usize, 80), th.term.cols);
    var counts = th.drain();
    try testing.expectEqual(@as(usize, 0), counts.resize_count);

    // With mode 40 set, each DECCOLM change resizes the grid and asks the
    // surface to resize its window to the same column count (rows kept).
    th.feed("\x1b[?40h\x1b[?3l");
    try testing.expectEqual(@as(usize, 80), th.term.cols);
    counts = th.drain();
    try testing.expectEqual(@as(usize, 1), counts.resize_count);
    try testing.expectEqual(@as(u16, 80), counts.resize_columns);
    try testing.expectEqual(@as(u16, 0), counts.resize_rows);

    th.feed("\x1b[?3h");
    try testing.expectEqual(@as(usize, 132), th.term.cols);
    counts = th.drain();
    try testing.expectEqual(@as(usize, 1), counts.resize_count);
    try testing.expectEqual(@as(u16, 132), counts.resize_columns);
    try testing.expectEqual(@as(u16, 0), counts.resize_rows);

    th.feed("\x1b[?3l");
    try testing.expectEqual(@as(usize, 80), th.term.cols);
    counts = th.drain();
    try testing.expectEqual(@as(usize, 1), counts.resize_count);
    try testing.expectEqual(@as(u16, 80), counts.resize_columns);
}

test "DECCOLM with window resize refused leaves the grid at the window's width" {
    const testing = std.testing;
    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);
    th.handler.vt_window_resize_allowed = false;

    // The user kept the window size under their own control. A program's
    // DECCOLM must not move the grid out from under the window it refused
    // to resize: a 132-column grid in an 80-column window wraps every line
    // and reports a size the window does not show.
    th.feed("\x1b[?40h\x1b[?3h");
    try testing.expectEqual(@as(usize, 80), th.term.cols);
    const counts = th.drain();
    try testing.expectEqual(@as(usize, 0), counts.resize_count);
}

test "XTWINOPS 8 resizes the core grid only when window resize is allowed" {
    const testing = std.testing;
    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);

    // Refused by config: the surface still sees the request (it owns the
    // refusal and its log), but the core grid does not move ahead of it.
    th.handler.vt_window_resize_allowed = false;
    th.feed("\x1b[8;22;74t");
    try testing.expectEqual(@as(usize, 80), th.term.cols);
    try testing.expectEqual(@as(usize, 24), th.term.rows);
    var counts = th.drain();
    try testing.expectEqual(@as(usize, 1), counts.resize_count);
    try testing.expectEqual(@as(u16, 22), counts.resize_rows);
    try testing.expectEqual(@as(u16, 74), counts.resize_columns);

    // Allowed: the core grid follows the request immediately so size
    // reports answer with it while the host window resize is in flight.
    th.handler.vt_window_resize_allowed = true;
    th.feed("\x1b[8;22;74t");
    try testing.expectEqual(@as(usize, 74), th.term.cols);
    try testing.expectEqual(@as(usize, 22), th.term.rows);
    counts = th.drain();
    try testing.expectEqual(@as(usize, 1), counts.resize_count);
    try testing.expectEqual(@as(u16, 22), counts.resize_rows);
    try testing.expectEqual(@as(u16, 74), counts.resize_columns);
}

test "XTWINOPS 8 clamps the core grid before the host answers" {
    const testing = std.testing;
    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);
    th.handler.vt_window_resize_allowed = true;

    // A pane picks both numbers. The grid is grown here, in the terminal,
    // before the host has said whether its window can move at all, and a
    // host that declines (maximized, multi-tab, quick terminal) never
    // snaps it back. So the request is bounded to 500 in each dimension:
    // 250,000 cells, a few megabytes with row data, against the billions
    // the u16 maximum asks for.
    th.feed("\x1b[8;400;400t");
    try testing.expectEqual(@as(usize, 400), th.term.rows);
    try testing.expectEqual(@as(usize, 400), th.term.cols);

    th.feed("\x1b[8;60000;60000t");
    try testing.expectEqual(@as(usize, 500), th.term.rows);
    try testing.expectEqual(@as(usize, 500), th.term.cols);
    try testing.expect(
        @as(usize, th.term.rows) * @as(usize, th.term.cols) <= 500 * 500,
    );

    // The surface still sees every request as sent, the clamped one
    // included: it owns the window, and its refusal or its own clamp is
    // its decision.
    const counts = th.drain();
    try testing.expectEqual(@as(usize, 2), counts.resize_count);
}

test "a handler built with no config lets a program resize the grid, as the default config does" {
    const testing = std.testing;
    var th: TestHandler = undefined;
    try th.init(testing.allocator);
    defer th.deinit(testing.allocator);

    // The product always hands the handler its config, so this default is
    // never the one a user runs. It should still agree with the config's:
    // a handler that says no where the default says yes makes a test of
    // the default behaviour test something else.
    th.feed("\x1b[8;22;74t");
    try testing.expectEqual(@as(usize, 74), th.term.cols);
    try testing.expectEqual(@as(usize, 22), th.term.rows);
}

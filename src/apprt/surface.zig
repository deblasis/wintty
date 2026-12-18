const std = @import("std");
const meta_compat = @import("../meta_compat.zig");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

const apprt = @import("../apprt.zig");
const build_config = @import("../build_config.zig");
const App = @import("../App.zig");
const Surface = @import("../Surface.zig");
const global = @import("../global.zig");
const renderer = @import("../renderer.zig");
const terminal = @import("../terminal/main.zig");
const Config = @import("../config.zig").Config;
const MessageData = @import("../datastruct/main.zig").MessageData;

/// The message types that can be sent to a single surface.
pub const Message = union(enum) {
    /// Represents a write request. Magic number comes from the max size
    /// we want this union to be.
    pub const WriteReq = MessageData(u8, 255);

    /// A program status protocol (OSC 7501) event for the app thread.
    pub const ProgramStatus = union(enum) {
        /// An owned copy of one report. The receiver destroys it.
        report: *apprt.action.ProgramStatus.Owned,
        /// A full reset (RIS): every record is gone.
        reset,
        /// A new shell prompt (OSC 133 A): working and blocked records end.
        prompt_start,

        /// What the user's reset keybinding sends: the same full reset a
        /// program's RIS is, when the embedder keeps records. The binding
        /// resets the terminal directly rather than through the stream, so
        /// without this the records would outlive the reset the user asked
        /// for.
        pub fn userReset(enabled: bool) ?ProgramStatus {
            return if (enabled) .reset else null;
        }

        /// The apprt action for this event. `desktop_notifications` is the
        /// surface's setting of that name. A report is borrowed from the
        /// owned copy, so the action must not outlive it.
        pub fn action(
            self: *const ProgramStatus,
            desktop_notifications: bool,
        ) apprt.action.ProgramStatus {
            return switch (self.*) {
                .report => |r| .{
                    .event = .report,
                    .report = &r.report,
                    .desktop_notifications = desktop_notifications,
                },
                .reset => .{ .event = .reset, .desktop_notifications = desktop_notifications },
                .prompt_start => .{ .event = .prompt_start, .desktop_notifications = desktop_notifications },
            };
        }
    };

    /// A fixed-size desktop notification payload sent to the app thread.
    pub const DesktopNotification = struct {
        /// Desktop notification title.
        title: [63:0]u8,

        /// Desktop notification body.
        body: [255:0]u8,

        pub fn init(title: []const u8, body: []const u8) DesktopNotification {
            var result: DesktopNotification = undefined;
            copyUtf8Z(result.title.len, &result.title, title);
            copyUtf8Z(result.body.len, &result.body, body);
            return result;
        }

        /// UTF-8 continuation bytes occupy the range 0x80 through 0xBF.
        fn isUtf8ContinuationByte(byte: u8) bool {
            return switch (byte) {
                0x80...0xBF => true,
                else => false,
            };
        }

        /// Copy as much of `src` as fits, backing up from a UTF-8 continuation
        /// byte so valid input is never truncated in the middle of a codepoint.
        fn copyUtf8Z(
            comptime capacity: usize,
            dst: *[capacity:0]u8,
            src: []const u8,
        ) void {
            var len = @min(src.len, capacity);
            while (len > 0 and
                len < src.len and
                isUtf8ContinuationByte(src[len])) : (len -= 1)
            {}

            @memcpy(dst[0..len], src[0..len]);
            dst[len] = 0;
        }
    };

    /// Set the title of the surface.
    /// TODO: we should change this to a "WriteReq" style structure in
    /// the termio message so that we can more efficiently send strings
    /// of any length
    set_title: [256]u8,

    /// Report the window title back to the terminal
    report_title: ReportTitleStyle,

    /// Resize the window to the given grid size, as requested by the
    /// running program (CSI 8 t).
    resize_window: terminal.StreamAction.ResizeWindow,

    /// Set the mouse shape.
    set_mouse_shape: terminal.MouseShape,

    /// Read the clipboard and write to the pty.
    clipboard_read: apprt.Clipboard,

    /// A Kitty clipboard protocol (OSC 5522) read request. The receiver
    /// takes ownership of the request state and must eventually destroy
    /// it.
    kitty_clipboard_read: *apprt.ClipboardRequest.KittyRead,

    /// A committed Kitty clipboard protocol (OSC 5522) write
    /// transaction. The receiver takes ownership of the request state
    /// and must eventually destroy it.
    kitty_clipboard_write: *apprt.ClipboardRequest.KittyWrite,

    /// Write the clipboard contents.
    clipboard_write: struct {
        clipboard_type: apprt.Clipboard,
        req: WriteReq,
    },

    /// Change the configuration to the given configuration. The pointer is
    /// not valid after receiving this message so any config must be used
    /// and derived immediately.
    change_config: *const Config,

    /// Close the surface. This will only close the current surface that
    /// receives this, not the full application.
    close: void,

    /// The child process running in the surface has exited. This may trigger
    /// a surface close, it may not. Additional details about the child
    /// command are given in the `ChildExited` struct.
    child_exited: ChildExited,

    /// A restart attempt's new IO thread failed before it entered. Pushed by
    /// `termio.Thread.threadMain` before the reason line is printed, so a
    /// reader that synchronizes on the line already sees the offer queued;
    /// the surface re-arms the exit notice and the next Enter can retry.
    /// Nothing is re-derivable: dropping it would leave a dead surface with
    /// no offer.
    restart_failed: void,

    /// Show a desktop notification.
    desktop_notification: DesktopNotification,

    /// Health status change for the renderer.
    renderer_health: renderer.Health,

    /// Tell the surface to present itself to the user. This may require raising
    /// a window and switching tabs.
    present_surface: void,

    /// Notifies the surface that password input has started within
    /// the terminal. This should always be followed by a false value
    /// unless the surface exits.
    password_input: bool,

    /// A terminal color was changed using OSC sequences.
    color_change: terminal.osc.color.ColoredTarget,

    /// Notifies the surface that a tick of the timer that is timing
    /// out selection scrolling has occurred. "selection scrolling"
    /// is when the user has clicked and dragged the mouse outside
    /// the viewport of the terminal and the terminal is scrolling
    /// the viewport to follow the mouse cursor.
    selection_scroll_tick: bool,

    /// The terminal has reported a change in the working directory.
    pwd_change: WriteReq,

    /// The terminal encountered a bell character.
    ring_bell,

    /// Report the progress of an action using a GUI element
    progress_report: terminal.osc.Command.ProgressReport,

    /// A program status protocol (OSC 7501) event, forwarded to the apprt
    /// as the `program_status` action. Only sent while the embedder opted
    /// in; see termio.program_status.
    program_status: ProgramStatus,

    /// A command has started in the shell, start a timer.
    start_command,

    /// A command has finished in the shell, stop the timer and send out
    /// notifications as appropriate. The optional u8 is the exit code
    /// of the command.
    stop_command: ?u8,

    /// The shell prompt is now interactive (OSC 133;B / input-start).
    /// Forwarded to the apprt as the `prompt_ready` action.
    prompt_input,

    /// The terminal produced renderable content for the first time since
    /// the surface was created. Forwarded to the apprt as the
    /// `first_render` action.
    first_render,

    /// The renderer could not apply the configured `custom-shader`.
    /// Forwarded to the apprt as the `custom_shader_failed` action.
    custom_shader_failed: renderer.CustomShaderFailure,

    /// The scrollbar state changed for the surface.
    scrollbar: terminal.Scrollbar,

    /// Search progress update
    search_total: ?usize,

    /// Selected search index change
    search_selected: ?usize,

    /// Renderer pushed a new frame, redraw this surface.
    redraw,

    /// A program asked for a fact only the app knows (OSC 702 version,
    /// OSC 776 cell size, OSC 7770 font size). The surface answers it
    /// through the pty, the way `report_title` is answered.
    app_report: terminal.osc.AppReport,

    /// A program asked mintty's font and window size query (OSC 7777).
    /// The surface answers it through the pty, the same way.
    font_window_size: terminal.osc.FontWindowSize,

    /// Release anything the message owns. A mailbox push calls this when
    /// it has to give the message up, so a variant that starts owning
    /// memory has to free it here or it leaks on that path.
    ///
    /// Every owning variant already carries its own destructor, so this
    /// needs no allocator and settles no ownership rule that was not
    /// already settled: `MessageData` holds the allocator it was built
    /// with, and the two Kitty requests own the arena they live in --
    /// including the struct itself -- with nothing registered anywhere
    /// else that a destroy could dangle.
    ///
    /// `change_config` frees nothing here on purpose: nothing pushes it
    /// onto a mailbox. `App.updateConfig` hands it straight to
    /// `Surface.handleMessage`, so this layer never owns one.
    ///
    /// Exhaustive on purpose, matching `App.Message.deinit`: a variant
    /// that starts owning memory is then a compile error here rather
    /// than a silent leak on every drop. The field-count test below
    /// backs this up rather than being replaced by it; it is kept, and
    /// it is the weaker of the two because it fires only if this file is
    /// in the running build graph, and only at test time.
    pub fn deinit(self: Message) void {
        switch (self) {
            .clipboard_write => |v| v.req.deinit(),
            .pwd_change => |v| v.deinit(),
            .kitty_clipboard_read => |v| v.destroy(),
            .kitty_clipboard_write => |v| v.destroy(),
            .program_status => |v| switch (v) {
                .report => |r| r.destroy(),
                .reset, .prompt_start => {},
            },
            // Plain data; nothing owned.
            .resize_window => {},

            .set_title,
            .report_title,
            .set_mouse_shape,
            .clipboard_read,
            .change_config,
            .close,
            .child_exited,
            .restart_failed,
            .desktop_notification,
            .renderer_health,
            .present_surface,
            .password_input,
            .color_change,
            .selection_scroll_tick,
            .ring_bell,
            .progress_report,
            .start_command,
            .stop_command,
            .prompt_input,
            .first_render,
            .custom_shader_failed,
            .scrollbar,
            .search_total,
            .search_selected,
            .redraw,
            .app_report,
            .font_window_size,
            => {},
        }
    }

    /// Whether a full mailbox may give this message up.
    ///
    /// This is the delivery policy `Mailbox.push` and
    /// `Mailbox.pushRequired` assert on, kept as data rather than as a
    /// convention two call sites have to remember. `false` means nothing
    /// re-derives the message, so dropping it is permanent and
    /// user-visible; those must go through `pushRequired`.
    ///
    /// `.child_exited` and `.restart_failed` are the two today.
    /// `Exec.processExitCommon` runs once per surface lifetime and
    /// `Surface.childExited` is what sets `self.child_exited`, so without
    /// it `close-on-exit` never fires, the exit overlay never appears, and
    /// the close confirmation keeps asking about a process that is already
    /// gone. `.restart_failed` is the only re-arm of the restart offer: a
    /// dropped one leaves a dead pane with no way back.
    ///
    /// Exhaustive on purpose, matching `deinit`. Two things follow, and
    /// both are the point of writing it this way:
    ///
    ///   * A rebase that collapses `Exec.processExitCommon`'s
    ///     `pushRequired` back into `push` -- which type-checks, because
    ///     both functions still exist with matching signatures -- now
    ///     panics on the first child exit in any Debug build instead of
    ///     silently losing the notice. Nothing else in the tree catches
    ///     that collapse: `termio/Exec.zig` is in no test graph, and both
    ///     spellings pass the exe build.
    ///   * A new `Message` variant is a compile error here until someone
    ///     picks its delivery policy, rather than inheriting `push`'s by
    ///     default. That default-inheritance is the trap this whole
    ///     change exists to close.
    pub fn dropAllowed(self: Message) bool {
        return switch (self) {
            .child_exited, .restart_failed => false,

            .set_title,
            .report_title,
            .set_mouse_shape,
            .clipboard_read,
            .kitty_clipboard_read,
            .kitty_clipboard_write,
            .clipboard_write,
            .change_config,
            .close,
            .desktop_notification,
            .renderer_health,
            .present_surface,
            .password_input,
            .color_change,
            .selection_scroll_tick,
            .pwd_change,
            .ring_bell,
            .progress_report,
            .program_status,
            .start_command,
            .stop_command,
            .prompt_input,
            .first_render,
            .custom_shader_failed,
            .scrollbar,
            .search_total,
            .search_selected,
            .redraw,
            .resize_window,
            .app_report,
            .font_window_size,
            => true,
        };
    }

    pub const ReportTitleStyle = enum {
        csi_21_t,

        // This enum is a placeholder for future title styles.
    };

    pub const ChildExited = extern struct {
        exit_code: u32,
        runtime_ms: u64,

        /// Make this a valid gobject if we're in a GTK environment.
        pub const getGObjectType = switch (build_config.app_runtime) {
            .gtk,
            => @import("gobject").ext.defineBoxed(
                ChildExited,
                .{ .name = "GhosttyApprtChildExited" },
            ),

            .none => void,
        };
    };
};

/// A surface mailbox.
pub const Mailbox = struct {
    surface: *Surface,
    app: App.Mailbox,

    /// Send a message to the surface.
    ///
    /// This is the droppable policy: it fails fast while the app mailbox
    /// is latched wedged. Use `pushRequired` for a message nothing
    /// re-derives, and see `Message.dropAllowed` for which those are.
    pub fn push(
        self: Mailbox,
        msg: Message,
        timeout: App.Mailbox.Queue.Timeout,
    ) App.Mailbox.Queue.Size {
        assert(msg.dropAllowed());

        // Surface message sending is actually implemented on the app
        // thread, so we have to rewrap the message with our surface
        // pointer and send it to the app thread.
        return self.app.push(.{
            .surface_message = .{
                .surface = self.surface,
                .message = msg,
            },
        }, timeout);
    }

    /// `push(msg, .forever)` with the producer's teardown flag as an
    /// abort token. See `App.Mailbox.pushAbortable`; the pty reader's
    /// streaming messages take this so a close that joins the reader is
    /// not held for the reader's delivery budget.
    pub fn pushAbortable(
        self: Mailbox,
        msg: Message,
        abort: ?*const std.atomic.Value(bool),
    ) App.Mailbox.Queue.Size {
        assert(msg.dropAllowed());

        return self.app.pushAbortable(.{
            .surface_message = .{
                .surface = self.surface,
                .message = msg,
            },
        }, abort);
    }

    /// Send a message the surface cannot re-derive if it is lost.
    ///
    /// See `App.Mailbox.pushRequired`. Only for a one-shot whose loss is
    /// permanent and user-visible; everything the stream handler sends
    /// is an event and belongs on `push`. `Message.dropAllowed` is the
    /// list, and this assert is the other half of `push`'s: neither
    /// function will carry a message the other one owns.
    ///
    /// `abort` is the producer's teardown flag, handed straight through
    /// to the app mailbox. The child-exit notice is pushed from a thread
    /// that teardown joins, so at close time it carries the flag its own
    /// teardown set, which is what stops it spending a delivery budget
    /// on a message the teardown itself guarantees is discarded.
    pub fn pushRequired(
        self: Mailbox,
        msg: Message,
        abort: ?*const std.atomic.Value(bool),
    ) App.Mailbox.Queue.Size {
        assert(!msg.dropAllowed());

        return self.app.pushRequired(.{
            .surface_message = .{
                .surface = self.surface,
                .message = msg,
            },
        }, abort);
    }
};

/// Context for new surface creation to determine inheritance behavior
pub const NewSurfaceContext = enum(c_int) {
    window = 0,
    tab = 1,
    split = 2,
};

pub fn shouldInheritWorkingDirectory(context: NewSurfaceContext, config: *const Config) bool {
    return switch (context) {
        .window => config.@"window-inherit-working-directory",
        .tab => config.@"tab-inherit-working-directory",
        .split => config.@"split-inherit-working-directory",
    };
}

/// Copy a working directory into surface options handed out over the C
/// API.
///
/// The copy belongs to the caller of ghostty_surface_inherited_config,
/// which releases it with ghostty_surface_free_inherited_config. Giving
/// the caller its own allocation is what makes the pointer independent
/// of anything the surface does afterwards: no other call can invalidate
/// it, so the worst an embedder that ignores the free can do is leak.
///
/// Allocation failure yields null, which the config reports as "no
/// inherited directory" rather than failing the call.
pub fn dupeInheritedPwd(alloc: Allocator, cwd: []const u8) ?[*:0]const u8 {
    return alloc.dupeSentinel(u8, cwd, 0) catch null;
}

/// Release a working directory produced by dupeInheritedPwd.
///
/// Clearing the field as we go keeps a second release a no-op, so an
/// embedder that frees the same config twice cannot double free.
pub fn freeInheritedPwd(alloc: Allocator, wd: *?[*:0]const u8) void {
    const ptr = wd.* orelse return;
    alloc.free(std.mem.sliceTo(ptr, 0));
    wd.* = null;
}

/// Returns a new config for a surface for the given app that should be
/// used for any new surfaces. The resulting config should be deinitialized
/// after the surface is initialized.
pub fn newConfig(
    app: *const App,
    config: *const Config,
    context: NewSurfaceContext,
) Allocator.Error!Config {
    // Create a shallow clone
    var copy = config.shallowClone(app.alloc);

    // Our allocator is our config's arena
    const alloc = copy._arena.?.allocator();

    // Get our previously focused surface for some inherited values.
    const prev = app.focusedSurface();
    if (prev) |p| {
        if (shouldInheritWorkingDirectory(context, config)) {
            if (try p.pwd(alloc)) |pwd| {
                copy.@"working-directory" = .{ .path = pwd };
            }
        }
    }

    return copy;
}

test "inherited pwd: the caller owns each copy" {
    const alloc = std.testing.allocator;

    // Two calls have to hand out two independent allocations, neither of
    // which the other invalidates. Both are freed here, so the testing
    // allocator's leak check is what asserts the release reaches all of
    // the memory we handed out.
    var first: ?[*:0]const u8 = dupeInheritedPwd(alloc, "/tmp/one");
    var second: ?[*:0]const u8 = dupeInheritedPwd(alloc, "/tmp/two");
    try std.testing.expect(first != null);
    try std.testing.expect(second != null);
    try std.testing.expect(first.? != second.?);
    try std.testing.expectEqualStrings("/tmp/one", std.mem.sliceTo(first.?, 0));
    try std.testing.expectEqualStrings("/tmp/two", std.mem.sliceTo(second.?, 0));

    freeInheritedPwd(alloc, &first);

    // The first release must leave the second copy readable.
    try std.testing.expectEqualStrings("/tmp/two", std.mem.sliceTo(second.?, 0));

    freeInheritedPwd(alloc, &second);
    try std.testing.expect(first == null);
    try std.testing.expect(second == null);
}

test "inherited pwd: releasing twice is a no-op" {
    const alloc = std.testing.allocator;

    var wd: ?[*:0]const u8 = dupeInheritedPwd(alloc, "/tmp/one");
    freeInheritedPwd(alloc, &wd);
    freeInheritedPwd(alloc, &wd);

    var none: ?[*:0]const u8 = null;
    freeInheritedPwd(alloc, &none);
}

test "DesktopNotification init" {
    const notification = Message.DesktopNotification.init("Title", "Body");

    try std.testing.expectEqualStrings("Title", std.mem.sliceTo(&notification.title, 0));
    try std.testing.expectEqualStrings("Body", std.mem.sliceTo(&notification.body, 0));
}

test "copyUtf8Z handles len at the final byte of every UTF-8 sequence length" {
    const DesktopNotification = Message.DesktopNotification;

    var dst_1_byte: [1:0]u8 = undefined;
    const src_ending_in_1_byte_codepoint = "ab";
    try std.testing.expect(!DesktopNotification.isUtf8ContinuationByte(
        src_ending_in_1_byte_codepoint[dst_1_byte.len],
    ));
    DesktopNotification.copyUtf8Z(
        dst_1_byte.len,
        &dst_1_byte,
        src_ending_in_1_byte_codepoint,
    );
    try std.testing.expectEqualStrings("a", std.mem.sliceTo(&dst_1_byte, 0));

    var dst_2_bytes: [2:0]u8 = undefined;
    const src_ending_in_2_byte_codepoint = "aЯ";
    try std.testing.expect(DesktopNotification.isUtf8ContinuationByte(
        src_ending_in_2_byte_codepoint[dst_2_bytes.len],
    ));
    DesktopNotification.copyUtf8Z(
        dst_2_bytes.len,
        &dst_2_bytes,
        src_ending_in_2_byte_codepoint,
    );
    try std.testing.expectEqualStrings("a", std.mem.sliceTo(&dst_2_bytes, 0));

    var dst_3_bytes: [3:0]u8 = undefined;
    const src_ending_in_3_byte_codepoint = "a€";
    try std.testing.expect(DesktopNotification.isUtf8ContinuationByte(
        src_ending_in_3_byte_codepoint[dst_3_bytes.len],
    ));
    DesktopNotification.copyUtf8Z(
        dst_3_bytes.len,
        &dst_3_bytes,
        src_ending_in_3_byte_codepoint,
    );
    try std.testing.expectEqualStrings("a", std.mem.sliceTo(&dst_3_bytes, 0));

    var dst_4_bytes: [4:0]u8 = undefined;
    const src_ending_in_4_byte_codepoint = "a😀";
    try std.testing.expect(DesktopNotification.isUtf8ContinuationByte(
        src_ending_in_4_byte_codepoint[dst_4_bytes.len],
    ));
    DesktopNotification.copyUtf8Z(
        dst_4_bytes.len,
        &dst_4_bytes,
        src_ending_in_4_byte_codepoint,
    );
    try std.testing.expectEqualStrings("a", std.mem.sliceTo(&dst_4_bytes, 0));
}

test "copyUtf8Z keeps a complete codepoint at the truncation boundary" {
    var dst: [5:0]u8 = undefined;

    Message.DesktopNotification.copyUtf8Z(dst.len, &dst, "abcЯz");

    try std.testing.expectEqualStrings("abcЯ", std.mem.sliceTo(&dst, 0));
}

test "copyUtf8Z preserves UTF-8 that fits" {
    var dst: [5:0]u8 = undefined;

    Message.DesktopNotification.copyUtf8Z(dst.len, &dst, "abcЯ");

    try std.testing.expectEqualStrings("abcЯ", std.mem.sliceTo(&dst, 0));
}

test "surface message deinit frees a push the mailbox gave up" {
    const alloc = std.testing.allocator;

    // A pwd longer than the inline capacity is heap allocated, so
    // std.testing.allocator fails this test if `deinit` misses it. This
    // is the whole reason the app mailbox can take an attempt budget
    // instead of waiting forever for a slot.
    const pwd = "/" ++ (@as([400]u8, @splat('d')));
    const req = try Message.WriteReq.init(alloc, @as([]const u8, pwd));
    try std.testing.expect(req == .alloc);

    const msg: Message = .{ .pwd_change = req };
    msg.deinit();
}

test "surface message variants are all accounted for by the push give-up path" {
    // Adding a variant to Message is a decision: does it own memory that
    // `deinit` has to release when a full mailbox gives the message up?
    // Make that decision, then bump this count. Without the guard a new
    // owning variant compiles and leaks silently on every drop.
    //
    // `.font_window_size` owns nothing: it carries a terminator and
    // reaches the surface, which answers it. It is in both no-op arms.
    const fields = comptime meta_compat.unionFields(Message);
    try std.testing.expectEqual(@as(usize, 33), fields.len);
}

test "the child-exit notice and a failed restart are messages push may not carry" {
    // This is the decision `Mailbox.push` and `Mailbox.pushRequired`
    // assert on, and it is the only part of the guard a test in this
    // config can reach: `Mailbox.push` itself is not semantically
    // analysed by `zig build test -Dapp-runtime=none` (only the Linux
    // exe build analyses it), and a Debug panic is not catchable by the
    // test runner in any case. Moving `.child_exited` into the droppable
    // arm neuters the guard silently, so grip it here.
    try std.testing.expect(!(Message{ .child_exited = .{
        .exit_code = 0,
        .runtime_ms = 0,
    } }).dropAllowed());

    // A failed restart re-arms the only retry affordance; nothing
    // re-derives it, so it is undroppable like the exit notice.
    try std.testing.expect(!(Message{ .restart_failed = {} }).dropAllowed());

    // And the assert in `push` must not fire on anything the stream
    // handler, the renderer or the search thread actually send, one per
    // producer so a wrong `false` cannot hide behind a passing sibling.
    try std.testing.expect((Message{ .ring_bell = {} }).dropAllowed());
    try std.testing.expect((Message{ .password_input = true }).dropAllowed());
    try std.testing.expect((Message{ .renderer_health = .healthy }).dropAllowed());
    try std.testing.expect((Message{ .search_total = null }).dropAllowed());
}

test "surface mailbox pushRequired forwards the teardown token" {
    // One level up from the App mailbox test of the same name: this pins
    // the FORWARD. The only production caller of this wrapper is the
    // child-exit notice, and a forward that hands the app mailbox null
    // instead of the token compiles clean and passes every other test,
    // quietly reopening the racing case of the close freeze: the
    // in-flight notice spends its whole delivery budget again. The null
    // mutation makes this test spend the real budget (240 windows of
    // 250 ms) before failing on the latch -- that duration is the defect
    // it pins, the same way the App-level test does.
    if (build_config.app_runtime != .none) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const io = global.io();

    const queue = try App.Mailbox.Queue.create(alloc);
    defer queue.destroy(alloc);

    // The runtime whose wakeup ignores its receiver, which is what lets
    // this test hand it and the surface undefined values: neither is
    // touched on the abort path.
    var rt_app: apprt.App = undefined;
    var surface: Surface = undefined;
    const mailbox: Mailbox = .{
        .surface = &surface,
        .app = .{ .rt_app = &rt_app, .mailbox = queue },
    };

    // The close-time shape: full, teardown already latched. An honoring
    // forward gives up at the first check without latching the wedge;
    // the null forward latches it.
    while (queue.push(io, .{ .quit = {} }, .{ .instant = {} }) > 0) {}
    var teardown = std.atomic.Value(bool).init(true);

    try std.testing.expectEqual(@as(App.Mailbox.Queue.Size, 0), mailbox.pushRequired(
        .{ .child_exited = .{ .exit_code = 0, .runtime_ms = 0 } },
        &teardown,
    ));
    try std.testing.expect(!queue.wedged.load(.acquire));
}

test "program status: the action carries the surface's desktop-notifications setting" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var p: terminal.osc.Parser = .init(alloc);
    defer p.deinit();
    p.nextSlice("7501;state=blocked:kind=permission");
    const report = p.end('\x1b').?.program_status.report;
    const owned = try apprt.action.ProgramStatus.Owned.create(alloc, report);
    defer owned.destroy();

    const msg: Message.ProgramStatus = .{ .report = owned };
    const off = msg.action(false);
    try testing.expectEqual(apprt.action.ProgramStatus.Event.report, off.event);
    try testing.expect(off.report == &owned.report);
    try testing.expect(!off.desktop_notifications);
    try testing.expect(off.cval().desktop_notifications == false);
    try testing.expect(msg.action(true).desktop_notifications);

    const reset: Message.ProgramStatus = .reset;
    try testing.expect(reset.action(false).report == null);
    try testing.expect(!reset.action(false).desktop_notifications);
}

test "program status: the reset keybinding is a full reset for the records" {
    const testing = std.testing;
    try testing.expect(Message.ProgramStatus.userReset(true).? == .reset);
    try testing.expect(Message.ProgramStatus.userReset(false) == null);
}

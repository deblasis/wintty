const std = @import("std");
const meta_compat = @import("../meta_compat.zig");
const Allocator = std.mem.Allocator;
const renderer = @import("../renderer.zig");
const terminal = @import("../terminal/main.zig");
const termio = @import("../termio.zig");
const MessageData = @import("../datastruct/main.zig").MessageData;

/// The messages that can be sent to an IO thread.
///
/// This is not a tiny structure (~40 bytes at the time of writing this comment),
/// but the number of messages we send to the IO thread is also very small.
/// At the current size we can queue 26,000 messages before consuming a MB of RAM.
pub const Message = union(enum) {
    /// Represents a write request. Magic number comes from the largest
    /// other union value. It can be upped if we add a larger union member
    /// in the future.
    pub const WriteReq = MessageData(u8, 38);

    /// Request a color scheme report is sent to the PTY.
    color_scheme_report: struct {
        /// Force write the current color scheme
        force: bool,
    },

    /// Request a visibility report is sent to the PTY.
    visibility_report: struct {
        /// The visibility state to report.
        visible: bool,

        /// Send the report even when mode 2033 is disabled.
        force: bool,
    },

    /// Purposely crash the renderer. This is used for testing and debugging.
    /// See the "crash" binding action.
    crash: void,

    /// The derived configuration to update the implementation with. This
    /// is allocated via the allocator and is expected to be freed when done.
    change_config: struct {
        alloc: Allocator,
        ptr: *termio.Termio.DerivedConfig,
    },

    /// Activate or deactivate the inspector.
    inspector: bool,

    /// Resize the window.
    resize: renderer.Size,

    /// Request a size report is sent to the PTY ([in-band
    /// size report, mode 2048](https://gist.github.com/rockorager/e695fb2924d36b2bcf1fff4a3704bd83) and
    /// [XTWINOPS](https://invisible-island.net/xterm/ctlseqs/ctlseqs.html#h4-Functions-using-CSI-_-ordered-by-the-final-character-lparen-s-rparen:CSI-Ps;Ps;Ps-t.1EB0)).
    size_report: SizeReport,

    /// Clear the screen.
    clear_screen: struct {
        /// Include clearing the history
        history: bool,
    },

    /// Scroll the viewport
    scroll_viewport: terminal.Terminal.ScrollViewport,

    /// Selection scrolling. If this is set to true then the termio
    /// thread starts a timer that will trigger a `selection_scroll_tick`
    /// message back to the surface. This ping/pong is because the
    /// surface thread doesn't have access to an event loop from libghostty.
    selection_scroll: bool,

    /// Jump forward/backward n prompts.
    jump_to_prompt: isize,

    /// Send this when a synchronized output mode is started. This will
    /// start the timer so that the output mode is disabled after a
    /// period of time so that a bad actor can't hang the terminal.
    start_synchronized_output: void,

    /// Enable or disable linefeed mode (mode 20).
    linefeed_mode: bool,

    /// The surface gained or lost focus.
    focused: bool,

    /// The surface went deep-idle (the embedder's tracker: no PTY data
    /// and no interaction for its threshold). One-directional by
    /// design: waking sends nothing, because nothing the trim removes
    /// is required to serve input and everything rebuilds lazily.
    deep_idle: void,

    /// Freeze this surface's terminal into a dormant snapshot (Tier C):
    /// the live structures are torn down and the state exists only as
    /// bytes until the next input wakes it. Fire-and-forget --
    /// eligibility is re-checked by the handler against the terminal it
    /// is about to snapshot, and the is-dormant readback is how a caller
    /// learns the outcome.
    go_dormant: void,

    /// Record a Kitty clipboard protocol session grant for a password
    /// so future requests carrying it skip the permission prompt, for
    /// reads and writes respectively.
    kitty_clipboard_grant_read: KittyClipboardGrant,
    kitty_clipboard_grant_write: KittyClipboardGrant,

    /// Write where the data fits in the union.
    write_small: WriteReq.Small,

    /// Write where the data pointer is stable.
    write_stable: WriteReq.Stable,

    /// Write where the data is allocated and must be freed.
    write_alloc: WriteReq.Alloc,

    /// The payload of the kitty_clipboard_grant_* messages. The
    /// password is allocated and must be freed.
    pub const KittyClipboardGrant = struct {
        alloc: Allocator,
        pw: []const u8,
    };

    /// Return a write request for the given data. This will use
    /// write_small if it fits or write_alloc otherwise. This should NOT
    /// be used for stable pointers which can be manually set to write_stable.
    pub fn writeReq(alloc: Allocator, data: anytype) !Message {
        return switch (try WriteReq.init(alloc, data)) {
            .stable => unreachable,
            .small => |v| Message{ .write_small = v },
            .alloc => |v| Message{ .write_alloc = v },
        };
    }

    /// Return one write request containing all slices in `vecs` concatenated
    /// in order. Use this when one logical write (a bracketed paste frame) must
    /// not be split into separate PTY writes that a console host can deliver
    /// across separate child reads.
    pub fn writeReqVecs(alloc: Allocator, vecs: []const []const u8) !Message {
        var total: usize = 0;
        for (vecs) |vec| total += vec.len;
        if (total <= WriteReq.Small.Max) {
            var small: WriteReq.Small = .{};
            var offset: usize = 0;
            for (vecs) |vec| {
                @memcpy(small.data[offset..][0..vec.len], vec);
                offset += vec.len;
            }
            small.len = @intCast(total);
            return .{ .write_small = small };
        }
        const buf = try alloc.alloc(u8, total);
        errdefer alloc.free(buf);
        var offset: usize = 0;
        for (vecs) |vec| {
            @memcpy(buf[offset..][0..vec.len], vec);
            offset += vec.len;
        }
        return .{ .write_alloc = .{ .alloc = alloc, .data = buf } };
    }

    /// Whether handling this message results in a write to the pty.
    pub fn writesToPty(self: Message) bool {
        return switch (self) {
            .color_scheme_report,
            .visibility_report,
            .size_report,
            .write_small,
            .write_stable,
            .write_alloc,
            => true,

            else => false,
        };
    }

    /// Free resources owned by a message that will not be processed.
    /// The message is invalid after this call.
    pub fn deinit(self: *const Message) void {
        switch (self.*) {
            .change_config => |v| {
                v.ptr.deinit();
                v.alloc.destroy(v.ptr);
            },
            .write_alloc => |v| v.alloc.free(v.data),
            .kitty_clipboard_grant_read,
            .kitty_clipboard_grant_write,
            => |v| v.alloc.free(v.pw),
            else => {},
        }
    }

    /// The types of size reports that we support.
    pub const SizeReport = terminal.size_report.Style;
};

test {
    std.testing.refAllDecls(@This());
}

test {
    // Ensure we don't grow our IO message size without explicitly wanting to.
    const testing = std.testing;
    try testing.expectEqual(@as(usize, 40), @sizeOf(Message));
}

test "io message variants are all accounted for by the push give-up path" {
    // `deinit` ends in `else => {}`, so a new variant that owns memory
    // compiles and then leaks on every drop path -- the mailbox's
    // failed-notify branch, its give-up branch, and the teardown drain.
    // Adding a variant is a decision: does it own memory? Make it, then
    // bump this count.
    //
    // `deep_idle` and `go_dormant` are the two most recent, and both
    // answer no: they are `void`, so `deinit`'s `else` and
    // `writesToPty`'s `else` are both right for them. Their delivery
    // policy is the other half of the decision and is settled in
    // `Mailbox.Budget.droppable`, which is what they inherit through
    // `Surface.queueIo`: losing either defers a memory reclaim to the
    // next idle transition or leaves the surface live, which is the
    // conservative direction and re-derivable from the state that asked
    // for it. Neither is a one-shot the way `.child_exited` is.
    const fields = comptime meta_compat.unionFields(Message);
    try std.testing.expectEqual(@as(usize, 21), fields.len);
}

test "writeReqVecs combines slices into one write message" {
    const testing = std.testing;
    const alloc = testing.allocator;

    // A bracketed paste frame fits in the inline message: one write, one
    // frame, no chance for a console host to deliver the suffix separately.
    const small_vecs = [_][]const u8{ "\x1b[200~", "nonce", "\x1b[201~" };
    const small = try Message.writeReqVecs(alloc, &small_vecs);
    try testing.expect(small == .write_small);
    try testing.expectEqualStrings(
        "\x1b[200~nonce\x1b[201~",
        small.write_small.data[0..small.write_small.len],
    );

    // A larger payload is copied into one allocated message rather than
    // split into per-slice messages.
    const ten = "0123456789";
    const large_vecs = [_][]const u8{ ten, ten, ten, ten, ten };
    var large = try Message.writeReqVecs(alloc, &large_vecs);
    defer large.deinit();
    try testing.expect(large == .write_alloc);
    try testing.expectEqual(@as(usize, 50), large.write_alloc.data.len);
    try testing.expectEqualStrings(
        "01234567890123456789012345678901234567890123456789",
        large.write_alloc.data,
    );
}

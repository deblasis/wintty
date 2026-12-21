//! The fork's code for the renderer thread's mailbox push, the blink and
//! drain idioms it depends on, and the tests that pin them.
//!
//! `Thread.zig` is upstream-owned, so the 927 lines the fork appended to it
//! live here instead. Nothing in `Thread.zig` calls into this file, so the
//! move changed that file in exactly two ways: the appended block is gone,
//! and ten `pub` keywords were added. The fork's other hunks in
//! `Thread.zig` are untouched and an upstream sync still replays them.
//!
//! Those ten `pub` keywords are on declarations that stayed in `Thread.zig`
//! because only the appended block moved, and exist only because the code
//! here calls them across the file boundary: `safetyNetRearm`,
//! `CursorBlink`, `TextBlink` and `cursorBlinkInterval` (the one
//! upstream-owned line among the ten), and the six `CursorBlink` and
//! `TextBlink` members the blink test hosts below drive. In the other
//! direction `Thread.zig`'s generic blink bodies call three members of the
//! test hosts below, so `wakeup.notify` on each host and `blinkingRows` are
//! `pub` for that reason and no other. `pushMailbox` was already `pub` in
//! the block; its three production callers reach it as
//! `renderer.ThreadMailbox.pushMailbox`.
//!
//!   - the bounded mailbox push and its wake (`pushMailbox`, `pushMailboxBounded`,
//!     `notifyWake`), which every producer of the renderer mailbox goes through
//!   - the blink hosts the cursor and text blink tests drive
//!     (`CursorBlinkTestHost`, `TextBlinkTestHost`)
//!   - the out-of-process probe that observes `Thread.deinit`'s refusal fire
//!   - the source censuses: no timer callback may return `.rearm`, the
//!     `deinit` refusal must stay armed, and the safety net must draw while
//!     visible

const std = @import("std");
const builtin = @import("builtin");
const global = @import("../global.zig");
const xev = global.xev;
const rendererpkg = @import("../renderer.zig");
const threadpkg = @import("Thread.zig");

const Mailbox = threadpkg.Mailbox;
const Thread = threadpkg.Thread;
const CursorBlink = threadpkg.CursorBlink;
const TextBlink = threadpkg.TextBlink;
const safetyNetRearm = threadpkg.safetyNetRearm;
const cursorBlinkInterval = threadpkg.cursorBlinkInterval;

/// Push a message to a renderer thread's mailbox, re-issuing the
/// thread's wake between attempts, and give up rather than parking.
///
/// This thread drains its mailbox in exactly two places: the `wakeup`
/// callback, and the safety-net timer that only runs while the surface
/// is hidden. On a visible surface the wake is therefore the only thing
/// that can free a slot, so a producer that blocks in the queue instead
/// of issuing it has removed the wake source it is waiting on. That is
/// what #1036 was: on the IOCP backend the Async wake can be lost in the
/// window between a completion firing and its re-arm, and a producer
/// that then parks in the not-full condition never wakes anyone --
/// observed as the UI thread hanging inside
/// `ghostty_surface_set_occlusion`.
///
/// A timed-out push re-issues the wake before trying again, so a single
/// lost notify costs one window rather than the process. Returns the
/// queue length after the push, or zero when the consumer never drained
/// at all -- the one genuinely fatal case (the renderer thread is gone),
/// which an unbounded push would have turned into a deadlock anyway.
///
/// This keeps the background budget, and `.persist` with it, even though
/// seven of its `Surface.zig` producers are on the UI thread, where a
/// minute-long wait is a window the user is told to kill. Both stay until
/// this give-up path frees what it gives up, because it frees nothing
/// today and a cheaper give-up would trade a freeze for a leak.
///
/// The list to cover before moving it, which is larger than round 3
/// claimed:
///
///   - `.change_config` (`Surface.updateConfig`), the largest: a
///     `renderer.Thread.DerivedConfig` and a renderer `DerivedConfig`
///     that itself owns allocations. `rendererpkg.Message.deinit`
///     ALREADY handles this variant, so one call would cover it -- but
///     read the ownership note below before adding that call.
///   - `.font_grid` (`Surface.setFontSize`), a refcount pair rather than
///     memory: a give-up leaks the new grid's ref and strands the old
///     key's. No `deinit` arm covers it.
///   - `.search_viewport_matches` and `.search_selected_match`
///     (`Surface.searchCallback_`), each carrying an arena moved into
///     the message. No `deinit` arm covers these either.
///
/// Ownership note, and why this is not a drive-by fix: adding
/// `msg.deinit()` below is a use-after-free until `Surface.updateConfig`
/// is restructured. Its three `errdefer`s -- `renderer_message.deinit`,
/// the `destroy` of `termio_config_ptr`, and that pointer's `deinit` --
/// are still live at the `try performAction` calls further down that
/// function, after its `pushRendererMailbox` has already handed the
/// message to this thread. Fix `updateConfig`'s ownership first.
///
/// All of this is pre-existing on merge base `218b8243db`, which had the
/// same constants and the same absent ownership handling hand-rolled in
/// `Surface.zig`. Moving the loop here did not introduce it.
pub fn pushMailbox(
    mailbox: *Mailbox,
    wakeup: *xev.Async,
    msg: rendererpkg.Message,
) Mailbox.Size {
    return pushMailboxBounded(
        mailbox,
        wakeup,
        msg,
        Mailbox.wake_retry_timeout_ns,
        Mailbox.wake_retry_attempts,
    );
}

fn pushMailboxBounded(
    mailbox: *Mailbox,
    wakeup: *xev.Async,
    msg: rendererpkg.Message,
    timeout_ns: u64,
    max_attempts: usize,
) Mailbox.Size {
    return mailbox.pushWake(
        global.io(),
        msg,
        wakeup,
        notifyWake,
        timeout_ns,
        max_attempts,
        // Deliberately NOT `.fail_fast`: this give-up path frees
        // nothing, so making give-ups cheaper here would make the
        // pre-existing leak above cheaper to reach. It stays `.persist`
        // until that path frees what it gives up.
        .persist,
        // No teardown abort: this producer is never joined by its
        // consumer, so there is no flag to hand it.
        null,
    );
}

/// The `pushWake` wake for an `xev.Async`. A notify that fails means the
/// loop is gone, which the retry budget already gives up on.
fn notifyWake(wakeup: *xev.Async) void {
    wakeup.notify() catch {};
}

test "renderer mailbox push wakes the thread when it cannot land" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = global.io();

    const mailbox = try Mailbox.create(alloc);
    defer mailbox.destroy(alloc);

    var wakeup: xev.Async = try .init();
    defer wakeup.deinit();

    var loop: xev.Loop = try .init(.{});
    defer loop.deinit();

    // Fill the mailbox and never drain it. That is what a renderer
    // asleep on a lost wake looks like from a producer's side.
    while (mailbox.push(io, .{ .reset_cursor_blink = {} }, .{ .instant = {} }) > 0) {}

    var woken: usize = 0;
    var c: xev.Completion = .{};
    wakeup.wait(&loop, &c, usize, &woken, (struct {
        fn callback(
            ud: ?*usize,
            _: *xev.Loop,
            _: *xev.Completion,
            r: xev.Async.WaitError!void,
        ) xev.CallbackAction {
            _ = r catch return .disarm;
            ud.?.* += 1;
            return .disarm;
        }
    }).callback);

    const Producer = struct {
        mailbox: *Mailbox,
        wakeup: *xev.Async,
        result: Mailbox.Size = 0,

        fn run(self: *@This()) void {
            // A tiny budget so the test finishes; production uses
            // the mailbox's wake_retry_* defaults.
            self.result = pushMailboxBounded(
                self.mailbox,
                self.wakeup,
                .{ .reset_cursor_blink = {} },
                1 * std.time.ns_per_ms,
                3,
            );
        }
    };

    var producer: Producer = .{ .mailbox = mailbox, .wakeup = &wakeup };
    const thread = try std.Thread.spawn(.{}, Producer.run, .{&producer});
    thread.join();

    // The message could not land, because nothing drained.
    try testing.expectEqual(@as(Mailbox.Size, 0), producer.result);

    // The invariant: a producer that cannot land its message must still
    // have woken the consumer, because that wake is the only thing that
    // makes the consumer drain and free the slot the producer wants. A
    // producer that parks in the queue instead withholds it, and the
    // hang is permanent while the surface is visible: the safety-net
    // drain only runs while it is hidden.
    //
    // The wake is posted before the producer joins, so delivery is
    // guaranteed by happens-before and lands in the first no-wait tick
    // that runs; a healthy pass needs microseconds. The bound below is a
    // hang guard, not a budget: it only trips if this loop goes
    // unscheduled for a full minute, which machine load cannot do to a
    // spinning thread; a whole-process suspension can, and that still
    // fails cleanly with the same verdict. Worst case is 60 s and then
    // a clean failure naming the lost wake.
    const start: std.Io.Timestamp = .now(io, .awake);
    while (woken == 0) {
        try loop.run(.no_wait);
        const now: std.Io.Timestamp = .now(io, .awake);
        if (start.durationTo(now).toMilliseconds() > 60 * std.time.ms_per_s) break;
        std.Thread.yield() catch {};
    }
    try testing.expect(woken > 0);

    // Nothing was dropped from the queue on the way.
    try testing.expect(mailbox.pop(io) != null);
}

// The hidden-drain timer must never starve the loop: a timer callback that
// returns `.rearm` on the IOCP backend is re-inserted at its elapsed
// deadline and fires on every tick before the loop waits on the port, so
// a posted async (our `stop`) is never delivered and `Surface.deinit`
// joins forever (2026-09-08 close hang). Timers re-run and `.disarm`;
// only asyncs `.rearm`.
//
// The fire cap below is not a "give up and pass anyway" valve: hitting it
// sets `starved`, which stops the loop immediately and fails the test on
// its own assertion. A starved run can never limp past the cap, get
// lucky on a later tick, and pass `stop_seen` for the wrong reason.
test "hidden drain idiom: a timer that re-runs itself lets a posted async through" {
    const testing = std.testing;

    var loop = try xev.Loop.init(.{});
    defer loop.deinit();

    var timer = try xev.Timer.init();
    defer timer.deinit();
    var timer_c: xev.Completion = .{};

    var stop = try xev.Async.init();
    defer stop.deinit();
    var stop_c: xev.Completion = .{};

    const State = struct {
        // A healthy loop sees `stop` on the timer's first or second
        // fire (see the `timer_fires < 5` assertion below); this cap is
        // only a hard backstop against a genuinely starved loop running
        // forever, and it fails the test rather than rescuing it.
        const starve_fire_cap: u32 = 8;

        timer_fires: u32 = 0,
        stop_seen: bool = false,
        starved: bool = false,
        loop: *xev.Loop,
        timer: *xev.Timer,
        timer_c: *xev.Completion,

        fn onTimer(
            self_: ?*@This(),
            _: *xev.Loop,
            _: *xev.Completion,
            r: xev.Timer.RunError!void,
        ) xev.CallbackAction {
            _ = r catch return .disarm;
            const self = self_.?;
            self.timer_fires += 1;
            if (self.stop_seen) return .disarm;
            if (self.timer_fires > starve_fire_cap) {
                // The timer keeps winning the ready queue and the loop
                // never reaches the port wait: this is the starvation
                // under test. Fail outright instead of disarming and
                // letting a later, now-uncontested tick observe the
                // already-posted `stop` and pass the assertions below
                // for the wrong reason.
                self.starved = true;
                return .disarm;
            }
            // The idiom under test: same as safetyNetCallback's tail.
            return safetyNetRearm(self.loop, self.timer, self.timer_c, @This(), self, onTimer);
        }

        fn onStop(
            self_: ?*@This(),
            _: *xev.Loop,
            _: *xev.Completion,
            r: xev.Async.WaitError!void,
        ) xev.CallbackAction {
            _ = r catch return .disarm;
            self_.?.stop_seen = true;
            return .disarm;
        }
    };

    var st: State = .{ .loop = &loop, .timer = &timer, .timer_c = &timer_c };
    timer.run(&loop, &timer_c, 0, State, &st, State.onTimer);
    stop.wait(&loop, &stop_c, State, &st, State.onStop);
    try stop.notify();

    // Stop ticking the instant either outcome is decided; a starved run
    // must not get extra ticks in which to recover.
    var ticks: u32 = 0;
    while (!st.stop_seen and !st.starved and ticks < 20) : (ticks += 1) {
        try loop.run(.once);
    }
    try testing.expect(!st.starved);
    try testing.expect(st.stop_seen);
    // Anything close to the starvation cap means the port wait was
    // mostly starved even though it eventually got lucky.
    try testing.expect(st.timer_fires < 5);
}

// The cursor blink's focus handling against the real backend, driving
// CursorBlink's own code. Losing focus cancels the blink timer; regaining
// it must leave a focused surface with the blink armed and the cursor
// shown, however the cancel and the refocus interleave with the loop.
//
// The first case is the one that crashed: the blink was re-run but not
// yet started (cursorTimerCallback's tail), focus is lost, and focus
// comes back from a timer callback of the tick that processes the cancel
// (the safety net drains the mailbox from one). libxev's IOCP backend
// used to report the canceled timer as dead while it still sat in its
// completions queue, the refocus re-ran it in place, and the tick
// panicked with "attempt to use null value" in iocp.zig.
const CursorBlinkTestHost = struct {
    loop: xev.Loop,
    /// Counts the redraw wakes the blink asks for.
    wakeup: struct {
        notifies: usize = 0,
        pub fn notify(self: *@This()) !void {
            self.notifies += 1;
        }
    } = .{},
    cursor_h: xev.Timer,
    cursor_c: xev.Completion = .{},
    cursor_c_cancel: xev.Completion = .{},
    kicker_h: xev.Timer,
    kicker_c: xev.Completion = .{},
    flags: packed struct {
        focused: bool = true,
        cursor_blink_visible: bool = false,
        text_blink_visible: bool = true,
    } = .{},

    const Blink = CursorBlink(@This());

    fn init(self: *@This()) !void {
        self.* = .{
            .loop = try xev.Loop.init(.{}),
            .cursor_h = try xev.Timer.init(),
            .kicker_h = try xev.Timer.init(),
        };
    }

    fn deinit(self: *@This()) void {
        self.loop.deinit();
    }

    /// A `.focus` message, as drainMailbox applies it.
    fn setFocus(self: *@This(), focused: bool) void {
        self.flags.focused = focused;
        Blink.focusChanged(self);
    }

    /// An output-driven `.reset_cursor_blink` mailbox message.
    fn resetCursor(self: *@This()) void {
        Blink.reset(self);
    }

    /// Start the blink the way threadMain does.
    fn startBlink(self: *@This()) void {
        self.cursor_h.run(&self.loop, &self.cursor_c, cursorBlinkInterval(), @This(), self, Blink.timerCallback);
    }

    /// A timer that is due from the start, so it fires in the first tick
    /// without depending on the clock moving; its callback refocuses.
    fn armRefocusKicker(self: *@This()) void {
        self.kicker_h.run(&self.loop, &self.kicker_c, 0, @This(), self, onKick);
        self.kicker_c.op.timer.next = 0;
    }

    fn onKick(
        self_: ?*@This(),
        _: *xev.Loop,
        _: *xev.Completion,
        r: xev.Timer.RunError!void,
    ) xev.CallbackAction {
        _ = r catch return .disarm;
        self_.?.setFocus(true);
        return .disarm;
    }

    /// Focused, blinking, showing the cursor, and the restart asked for a
    /// redraw so the shown cursor reaches the screen. The blink itself
    /// cannot have fired yet (its interval is far longer than a tick), so
    /// the one wake is the restart's. Then it fires the blink once and
    /// stops it, which leaves the host unfocused and its loop done.
    fn expectBlinking(self: *@This()) !void {
        try std.testing.expect(self.flags.focused);
        try std.testing.expectEqual(xev.CompletionState.active, self.cursor_c.state());
        try std.testing.expect(self.flags.cursor_blink_visible);
        try std.testing.expect(self.flags.text_blink_visible);
        try std.testing.expectEqual(@as(usize, 1), self.wakeup.notifies);

        // The restarted blink really blinks: make it due and tick. It was
        // re-run from a callback, so it is still waiting to start and its
        // deadline can be set before it reaches the timer heap.
        try std.testing.expect(self.cursor_c.flags.state == .adding);
        self.cursor_c.op.timer.next = 0;
        try self.loop.run(.once);
        try std.testing.expect(!self.flags.cursor_blink_visible);
        try std.testing.expect(self.flags.text_blink_visible);
        try std.testing.expectEqual(@as(usize, 2), self.wakeup.notifies);
        try std.testing.expectEqual(xev.CompletionState.active, self.cursor_c.state());

        // And the loop's books balance: stop the blink and the loop must
        // drain to done in a bounded number of ticks.
        self.setFocus(false);
        var ticks: usize = 0;
        while (!self.loop.done() and ticks < 8) : (ticks += 1) {
            try self.loop.run(.no_wait);
        }
        try std.testing.expect(self.loop.done());
        try std.testing.expectEqual(xev.CompletionState.dead, self.cursor_c.state());
    }
};

const TextBlinkTestHost = struct {
    loop: xev.Loop,
    /// Counts the redraw wakes the blink asks for.
    wakeup: struct {
        notifies: usize = 0,
        pub fn notify(self: *@This()) !void {
            self.notifies += 1;
        }
    } = .{},
    text_h: xev.Timer,
    text_c: xev.Completion = .{},
    /// Whether any visible row carries an SGR 5 blinking cell. Production
    /// reads this from the renderer; the test sets it directly.
    blink_rows: bool = false,
    flags: packed struct {
        focused: bool = true,
        text_blink_visible: bool = true,
    } = .{},

    pub fn blinkingRows(self: *const @This()) bool {
        return self.blink_rows;
    }

    const Blink = TextBlink(@This());

    fn init(self: *@This()) !void {
        self.* = .{
            .loop = try xev.Loop.init(.{}),
            .text_h = try xev.Timer.init(),
        };
    }

    fn deinit(self: *@This()) void {
        self.loop.deinit();
    }

    fn setFocus(self: *@This(), focused: bool) void {
        self.flags.focused = focused;
        Blink.focusChanged(self);
    }

    fn startBlink(self: *@This()) void {
        self.text_h.run(&self.loop, &self.text_c, cursorBlinkInterval(), @This(), self, Blink.timerCallback);
    }

    fn syncBlink(self: *@This()) void {
        Blink.sync(self);
    }
};

test "text blink: own timer cycles focused and stops while unfocused" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    var h: TextBlinkTestHost = undefined;
    try h.init();
    defer h.deinit();

    // Unfocused surface: the due tick leaves text visible, does not ask
    // for a redraw, and stops the timer instead of rearming it.
    h.setFocus(false);
    h.startBlink();
    h.text_c.op.timer.next = 0;
    try h.loop.run(.once);
    try std.testing.expect(h.flags.text_blink_visible);
    try std.testing.expectEqual(@as(usize, 0), h.wakeup.notifies);
    try std.testing.expectEqual(xev.CompletionState.dead, h.text_c.state());
    try std.testing.expect(h.loop.done());

    // Regaining focus shows text and starts a fresh timer; its tick flips
    // the phase and asks for a redraw.
    h.blink_rows = true;
    h.setFocus(true);
    try std.testing.expect(h.flags.text_blink_visible);
    try std.testing.expectEqual(xev.CompletionState.active, h.text_c.state());
    h.text_c.op.timer.next = 0;
    try h.loop.run(.once);
    try std.testing.expect(!h.flags.text_blink_visible);
    try std.testing.expectEqual(@as(usize, 1), h.wakeup.notifies);
    try std.testing.expectEqual(xev.CompletionState.active, h.text_c.state());
}

test "text blink: an idle focused surface without blinking rows stops the timer" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    var h: TextBlinkTestHost = undefined;
    try h.init();
    defer h.deinit();

    // Start the timer with no blinking row on the host: the first tick must
    // not flip the phase or ask for a redraw, and the timer must stop.
    h.blink_rows = false;
    h.startBlink();
    h.text_c.op.timer.next = 0;
    try h.loop.run(.once);
    try std.testing.expectEqual(@as(usize, 0), h.wakeup.notifies);
    try std.testing.expectEqual(xev.CompletionState.dead, h.text_c.state());
    try std.testing.expect(h.loop.done());

    // A blinking row reported lets focus arm the timer again; its tick flips
    // the phase, asks for one redraw, and re-arms.
    h.blink_rows = true;
    h.setFocus(true);
    try std.testing.expectEqual(xev.CompletionState.active, h.text_c.state());
    try std.testing.expect(h.flags.text_blink_visible);
    h.text_c.op.timer.next = 0;
    try h.loop.run(.once);
    try std.testing.expectEqual(@as(usize, 1), h.wakeup.notifies);
    try std.testing.expect(!h.flags.text_blink_visible);
    try std.testing.expectEqual(xev.CompletionState.active, h.text_c.state());
}

test "text blink: arming from the hidden phase flips visible on the next tick" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    var h: TextBlinkTestHost = undefined;
    try h.init();
    defer h.deinit();

    // A timer that disarmed while the phase was hidden leaves it off. New
    // blinking text arms the timer without forcing the phase; the next tick
    // flips it visible, wakes the renderer and re-arms.
    h.flags.text_blink_visible = false;
    h.blink_rows = true;
    h.syncBlink();
    try std.testing.expectEqual(xev.CompletionState.active, h.text_c.state());
    try std.testing.expect(!h.flags.text_blink_visible);

    h.text_c.op.timer.next = 0;
    try h.loop.run(.once);
    try std.testing.expectEqual(@as(usize, 1), h.wakeup.notifies);
    try std.testing.expect(h.flags.text_blink_visible);
    try std.testing.expectEqual(xev.CompletionState.active, h.text_c.state());
}

test "cursor blink: refocus in the tick that cancels a not-yet-started blink" {
    // The interleavings are the IOCP backend's.
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    var h: CursorBlinkTestHost = undefined;
    try h.init();
    defer h.deinit();

    h.startBlink(); // queued, not yet started
    h.setFocus(false); // cancels it before it starts
    h.flags.cursor_blink_visible = false; // mid-blink, cursor hidden
    h.armRefocusKicker();

    try h.loop.run(.once);
    try h.expectBlinking();
}

test "cursor blink: refocus in the tick that cancels a started blink" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    var h: CursorBlinkTestHost = undefined;
    try h.init();
    defer h.deinit();

    h.startBlink();
    try h.loop.run(.no_wait); // started: in the timer heap
    h.setFocus(false);
    h.flags.cursor_blink_visible = false;
    h.armRefocusKicker();

    try h.loop.run(.once);
    try h.expectBlinking();
}

test "cursor blink: focus lost and regained before the loop ticks" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    var h: CursorBlinkTestHost = undefined;
    try h.init();
    defer h.deinit();

    h.startBlink();
    try h.loop.run(.no_wait); // started: in the timer heap
    h.flags.cursor_blink_visible = false;

    // Both messages in one mailbox drain: the cancel is queued, and the
    // refocus sees the blink still active.
    h.setFocus(false);
    h.setFocus(true);

    // The tick that delivers the cancel must not leave the blink dead.
    try h.loop.run(.once);
    try h.expectBlinking();
}

test "cursor blink: losing focus stops the blink for good" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    var h: CursorBlinkTestHost = undefined;
    try h.init();
    defer h.deinit();

    h.startBlink();
    try h.loop.run(.no_wait); // started: in the timer heap
    h.setFocus(false);
    try std.testing.expectEqual(xev.CompletionState.active, h.cursor_c_cancel.state());

    // Tick until the cancel has completed, boundedly.
    var ticks: usize = 0;
    while (h.cursor_c_cancel.state() == .active and ticks < 8) : (ticks += 1) {
        try h.loop.run(.no_wait);
    }
    try std.testing.expectEqual(xev.CompletionState.dead, h.cursor_c_cancel.state());

    // An unfocused surface does not blink, now or after further ticks.
    for (0..4) |_| {
        try std.testing.expectEqual(xev.CompletionState.dead, h.cursor_c.state());
        try h.loop.run(.no_wait);
    }
    try std.testing.expectEqual(xev.CompletionState.dead, h.cursor_c.state());
    try std.testing.expect(h.loop.done());
}

test "cursor blink: cursor timer and output reset leave text blink phase alone" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    var h: CursorBlinkTestHost = undefined;
    try h.init();
    defer h.deinit();

    h.startBlink();
    try h.loop.run(.no_wait); // started: in the timer heap

    // Fire a cursor tick while the text phase is off. Only the cursor
    // phase may flip; SGR 5 text does not ride the cursor timer.
    h.flags.cursor_blink_visible = true;
    h.flags.text_blink_visible = false;
    h.cursor_c.op.timer.next = 0;
    try h.loop.run(.once);
    try std.testing.expect(!h.flags.cursor_blink_visible);
    try std.testing.expect(!h.flags.text_blink_visible);

    // An output-driven reset shows the cursor and restarts its interval
    // but leaves the text phase (and its own deadline) untouched.
    h.flags.cursor_blink_visible = false;
    h.resetCursor();
    try std.testing.expect(h.flags.cursor_blink_visible);
    try std.testing.expect(!h.flags.text_blink_visible);

    h.setFocus(false);
    var ticks: usize = 0;
    while (!h.loop.done() and ticks < 8) : (ticks += 1) {
        try h.loop.run(.no_wait);
    }
    try std.testing.expect(h.loop.done());
}

/// Offset in `body` of the first line that begins with `call` once each
/// line is cut at its first `//` and stripped of leading whitespace, or
/// null when there is none. A leading `if (` or `_ = ` is skipped past,
/// so a call written as an `if` condition or a discarded result still
/// matches; the needle is then what follows it. A leading `!` is NOT
/// skipped: a negated condition (`if (!visible and ...)`) does not match
/// a needle that starts at `visible`, on purpose.
///
/// The helper drops `//` line comments and requires each needle to begin
/// a line outside one, but it does not track brace or parenthesis depth,
/// so it is satisfied by a call inside a braced block that never
/// executes, and by a bare string literal that quotes the call. It does
/// not parse string literals at all: a `//` inside one cuts the rest of
/// that line, and `/* */` block comments are not cut. The tests that use
/// it therefore pin the textual order of statements in a source file and
/// say nothing about whether they execute.
fn statementOffset(body: []const u8, call: []const u8) ?usize {
    var line_start: usize = 0;
    while (line_start <= body.len) {
        const line_end = std.mem.indexOfScalarPos(u8, body, line_start, '\n') orelse body.len;
        const line = body[line_start..line_end];
        const code = line[0 .. std.mem.indexOf(u8, line, "//") orelse line.len];
        const rest = std.mem.trimStart(u8, code, " \t");
        var head = rest;
        // Leading `if (` and `_ = ` are skipped past so the call in an
        // `if` condition or a discarded result matches; depth is not
        // tracked, so a call in a dead arm after the condition's `)`
        // matches too. `!` is deliberately not skipped (see the doc).
        if (std.mem.startsWith(u8, head, "if (")) head = std.mem.trimStart(u8, head["if (".len..], " \t");
        if (std.mem.startsWith(u8, head, "_ = ")) head = std.mem.trimStart(u8, head["_ = ".len..], " \t");
        if (std.mem.startsWith(u8, head, call))
            return line_start + (code.len - head.len);
        if (line_end == body.len) return null;
        line_start = line_end + 1;
    }
    return null;
}

/// Whether any line of `src` contains `needle` before its first `//`.
/// `//` comments are cut; `/* */` block comments and string literals are
/// not parsed, so a quoted needle in one of those still counts, and a
/// `//` inside a string literal cuts the rest of that line. Used for the
/// one absence needle (a cancel call that must not exist).
fn codeContains(src: []const u8, needle: []const u8) bool {
    var line_start: usize = 0;
    while (line_start <= src.len) {
        const line_end = std.mem.indexOfScalarPos(u8, src, line_start, '\n') orelse src.len;
        const line = src[line_start..line_end];
        const code = line[0 .. std.mem.indexOf(u8, line, "//") orelse line.len];
        if (std.mem.indexOf(u8, code, needle) != null) return true;
        if (line_end == src.len) return false;
        line_start = line_end + 1;
    }
    return false;
}

/// Whether the code of `region` returns `.rearm` anywhere on a line, not
/// only where a statement begins: `return .rearm;` after an `if (...)` on
/// the same line, after `} else`, as a switch arm (`else => return
/// .rearm,`), or after `_ = r catch` all count. `return` and `.rearm` need
/// only whitespace between them, and each must stand as its own token, so
/// `returns .rearm` or `.rearm2` do not count. Each line is cut at its
/// first `//` first, so a `//` comment quoting the return does not count.
/// String literals and `/* */` comments are not parsed: a `//` inside a
/// string literal cuts the rest of that line.
fn regionReturnsRearm(region: []const u8) bool {
    var line_start: usize = 0;
    while (line_start <= region.len) {
        const line_end = std.mem.indexOfScalarPos(u8, region, line_start, '\n') orelse region.len;
        const line = region[line_start..line_end];
        const code = line[0 .. std.mem.indexOf(u8, line, "//") orelse line.len];
        var i: usize = 0;
        while (std.mem.indexOfPos(u8, code, i, "return")) |hit| {
            i = hit + "return".len;
            if (hit > 0 and isIdentChar(code[hit - 1])) continue;
            var j = i;
            while (j < code.len and (code[j] == ' ' or code[j] == '\t')) j += 1;
            if (!std.mem.startsWith(u8, code[j..], ".rearm")) continue;
            const after = j + ".rearm".len;
            if (after < code.len and isIdentChar(code[after])) continue;
            return true;
        }
        if (line_end == region.len) return false;
        line_start = line_end + 1;
    }
    return false;
}

fn isIdentChar(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or
        (c >= '0' and c <= '9') or c == '_';
}

/// Offset in `src` of the first closing line at column 0 after `hit` --
/// `}` for a function or test block, `};` for a struct -- or null when
/// the file has neither after `hit`. Whichever comes first ends the
/// region so a method inside a struct does not run to the next test.
fn declEnd(src: []const u8, hit: usize) ?usize {
    const after = src[hit..];
    const a = std.mem.indexOf(u8, after, "\n}\n") orelse after.len;
    const b = std.mem.indexOf(u8, after, "\n};\n") orelse after.len;
    const m = @min(a, b);
    if (m == after.len) return null;
    return hit + m;
}

// The idiom test above drives safetyNetRearm directly, so it cannot
// catch a revert of safetyNetCallback's callsite (back to a bare
// `return .rearm;`) while the helper itself stays correct. This census
// closes that gap: it scans every xev.Timer callback's own source text
// for the statement that reintroduces the starvation bug.
//
// Two files, because the callbacks now live in two: seven callbacks and
// the callback-typed parameter of `safetyNetRearm` stayed in Thread.zig,
// and the two test-host callbacks (onTimer, onKick) moved here with their
// hosts. Scanning one file would silently drop the other's from the
// count.
//
// What this proves: no `xev.Timer` callback in either file has a line
// of code that returns `.rearm`, wherever on the line it stands: on its
// own, after an `if (...)` or `} else`, as a switch arm, or after a
// `catch`. Each line is cut at its first `//` before it is searched, so
// a `//` comment quoting the return does not match. What it does not
// prove: brace depth is not tracked, so a return inside a block that
// never executes still fails this test (a false failure, never a false
// pass); `/* */` block comments and string literals are not parsed, and
// a `//` inside a string literal cuts the rest of that line. It pins
// source text, not execution.
test "no xev.Timer callback in Thread.zig or thread_mailbox.zig returns .rearm" {
    const thread_src = @embedFile("Thread.zig");
    const mailbox_src = @embedFile("thread_mailbox.zig");

    // The set is DERIVED, not listed. An earlier version of this test named
    // three callbacks while the file had five: renderCallback and
    // Compression.timerCallback went unwatched, so a `.rearm` reintroducing
    // this exact hang in either would have kept the census green, which is
    // the false negative the census exists to prevent. The commented-out
    // render-coalescing block in Thread.zig contemplates precisely that
    // return. Identify every timer callback by its return type instead,
    // so a new one is covered the day it is written.
    // Split so the needle never appears contiguously in this file: an
    // unsplit literal would match its own text here and scan this test's
    // body as if it were a callback.
    const sig = "xev.Timer." ++ "RunError!void";
    var found: usize = 0;
    for ([_][]const u8{ thread_src, mailbox_src }) |src| {
        var i: usize = 0;
        while (std.mem.indexOfPos(u8, src, i, sig)) |hit| {
            i = hit + sig.len;

            // Scan FORWARD from the signature to the end of the enclosing
            // declaration at column 0 (`}` for a fn or test, `};` for a
            // struct). The body always follows the signature, so there is
            // no need to walk back to the `fn` keyword, which is ambiguous
            // anyway: one of these signatures is a callback-typed
            // parameter, and the nearest preceding `fn ` there is that
            // parameter's own type. Overshooting into a later function
            // only widens the region, which can add a false failure but
            // never hide a real one.
            const end = declEnd(src, hit) orelse return error.BodyNotClosed;
            found += 1;
            if (regionReturnsRearm(src[hit..end])) return error.TimerCallbackRearms;
        }
    }

    // A scan that matched nothing would pass while proving nothing. The
    // count is of signature occurrences, not callbacks: eight in
    // Thread.zig (seven callbacks and the callback-typed parameter) and
    // two here. It may grow, and must not silently shrink.
    if (found < 10) return error.TimerCallbacksShrank;
}

// The refusal below is a Debug-only panic, so a test cannot observe it
// firing without crashing the runner. This census pins that the gate
// and the refusal exist in deinit: deleting or weakening either keeps
// the runner green only by failing here first. Split needles so the
// test's own text cannot match itself.
//
// What this proves: `Thread.zig` has a line of code that begins with the
// `if (` that arms the refusal, and the `@panic(` of that same gated
// statement carries the refusal text; and a line that begins with the
// `if (` whose call moves the lifecycle into `.running` in threadMain.
// Each line is cut at its first `//` before it is searched, so a comment
// quoting any of them does not satisfy it. What it does not prove: brace
// depth is not tracked, so an `if (` inside a block that never runs
// still matches; `/* */` comments and string literals are not parsed,
// and a `//` inside a string literal cuts the rest of that line. It
// pins source text, not execution; the test below is the one that
// observes the refusal fire.
test "deinit refuses to run while the thread is running" {
    const src = @embedFile("Thread.zig");
    // The helper skips a leading `if (`, so each needle starts inside it.
    const gate = "builtin.mode == .debug and self.lifecycle" ++ ".load(.seq_cst) == .running) @panic(";
    const refusal = "deinit while the thread is running: join the " ++ "OS ";
    const entry = "self.lifecycle.cmpxchgStrong(.never_" ++ "started, .running";
    // The gate and the panic are one statement in deinit: the refusal must
    // sit on the gated statement itself, not somewhere else in the file.
    const gated = statementOffset(src, gate) orelse
        return error.DeinitGateMissing;
    const gated_end = gated + (std.mem.indexOf(u8, src[gated..], ";\n") orelse
        return error.DeinitGateNotClosed);
    if (std.mem.indexOf(u8, src[gated..gated_end], refusal) == null)
        return error.DeinitRefusalMissing;
    // Without the entry transition the refusal can never fire: the
    // lifecycle stays never_started and deinit sails through. Pin the
    // arming side too, not just the gate.
    if (statementOffset(src, entry) == null)
        return error.ThreadEntryMissing;
}

// The census above pins the refusal's text; this observes it firing. A
// panic cannot be caught in-process, so the observation runs out of
// process: the test re-runs its own binary on only itself and checks the
// process dies with the refusal message. The runner's `--shard=I/N` with
// N the number of tests selects test I and nothing else. The child is
// marked by WINTTY_TRIPWIRE_PROBE and takes the probe branch below.
//
// Re-running the binary costs milliseconds where a nested `zig build`
// cost minutes, shares no compiler cache with the build that runs this
// test, and still works under `-Dtest-filter`, where a separate probe
// test would not be in the binary at all. The suite binary is pinned to
// Debug in build.zig, so the gate is armed here as in any build.
//
// Unset the variable after any manual probe use; a leaked copy turns
// every later suite run red at this test.
test "deinit refusal fires in a real run" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = global.io();

    if (probeEnvSet()) {
        // This IS the child. A Thread that claims to be running must
        // refuse to deinit; if it does not, this returns and the child
        // exits 0 with nothing on stderr.
        var t: Thread = undefined;
        t.lifecycle = .init(.running);
        t.deinit();
        return;
    }

    const self_name = "deinit refusal fires in a real run";
    const self_index = for (builtin.test_functions, 0..) |tf, i| {
        if (std.mem.endsWith(u8, tf.name, self_name)) break i;
    } else return error.TestUnexpectedResult;

    const exe = try std.process.executablePathAlloc(io, alloc);
    defer alloc.free(exe);
    // The Nix dev shell starts test binaries through the dynamic linker
    // (Config.addLoaderArgs), so on Linux "this executable" can be the
    // linker, and re-running it with a shard flag cannot start the test
    // binary. Re-running it as the loader would also need the loader's
    // own arguments; there is nothing to observe without them.
    if (comptime builtin.os.tag == .linux) {
        if (std.mem.indexOf(u8, std.fs.path.basename(exe), ".so") != null) return error.SkipZigTest;
    }
    const shard = try alloc.print("--shard={d}/{d}", .{ self_index, builtin.test_functions.len });
    defer alloc.free(shard);
    // The runner prints "<i>/<n> <name>..." before it runs a test when
    // stderr is not a terminal, and the child's is a pipe. Seeing this
    // line means the child reached the probe body.
    const header = try alloc.print("1/1 {s}...", .{builtin.test_functions[self_index].name});
    defer alloc.free(header);

    var env = try global.environMap();
    defer env.deinit();
    try env.put("WINTTY_TRIPWIRE_PROBE", "1");

    var child = try std.process.spawn(io, .{
        .argv = &.{ exe, shard },
        .environ_map = &env,
        .stderr = .pipe,
        .stdout = .ignore,
    });
    const stderr_file = child.stderr orelse return error.SkipZigTest;

    // Bound the whole observation. A wedged child must fail this test
    // with a verdict, not hang the suite: the same rule the park-wait
    // guards in this suite hold. A healthy child finishes in well under
    // a second, so this is a hang guard, not a build budget. The
    // watchdog polls a done flag instead of sleeping blind, so joining
    // it below is prompt and it never outlives this frame; and when it
    // does kill, the `killed` flag tells this frame to skip `wait`
    // (kill's cleanup reaps the child; waiting again would trip
    // Child.wait's live-id assert), while the kill's pipe cleanup is
    // what releases the reader below. The child is this binary, not a
    // launcher, so killing it leaves no descendants behind.
    const probe_deadline_s = 60;
    var child_done = std.atomic.Value(bool).init(false);
    var child_killed = std.atomic.Value(bool).init(false);
    const Watchdog = struct {
        child: *std.process.Child,
        done: *std.atomic.Value(bool),
        killed: *std.atomic.Value(bool),
        io: std.Io,

        fn run(self: *@This()) void {
            var waited_ms: u64 = 0;
            while (waited_ms < probe_deadline_s * std.time.ms_per_s) {
                if (self.done.load(.acquire)) return;
                std.Io.sleep(self.io, .fromMilliseconds(250), .awake) catch {};
                waited_ms += 250;
            }
            if (self.done.load(.acquire)) return;
            self.killed.store(true, .release);
            self.child.kill(self.io);
        }
    };
    var watchdog_state = Watchdog{
        .child = &child,
        .done = &child_done,
        .killed = &child_killed,
        .io = io,
    };
    const watchdog = try std.Thread.spawn(.{}, Watchdog.run, .{&watchdog_state});
    defer {
        child_done.store(true, .release);
        watchdog.join();
    }

    var read_buf: [64 * 1024]u8 = undefined;
    var rd = stderr_file.reader(io, &read_buf);
    var stderr_data: std.ArrayList(u8) = .empty;
    defer stderr_data.deinit(alloc);
    // A kill closes the pipe under this read; that is end of data, not
    // a failure of its own.
    rd.interface.appendRemaining(alloc, &stderr_data, .unlimited) catch |err| {
        if (err != error.ReadFailed or !child_killed.load(.acquire)) return err;
    };
    const killed = child_killed.load(.acquire);
    const term: std.process.Child.Term = if (killed)
        .{ .unknown = 0 }
    else
        try child.wait(io);

    const reached = std.mem.indexOf(u8, stderr_data.items, header) != null;
    const refused = std.mem.indexOf(u8, stderr_data.items, "Thread.deinit while the thread is running") != null;
    const exited_zero = switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
    const tail_max = 8 * 1024;
    const tail = stderr_data.items[stderr_data.items.len -| tail_max..];

    // The refusal is the observation this test exists to make, so it is
    // checked before anything about how the child ended. The panic prints
    // it first and then loads debug info for a trace, which can be slow
    // on a loaded machine; a kill during the trace does not undo it.
    // That path never sees the exit code, so the nonzero-exit assertion
    // is not made there.
    if (refused and killed) {
        std.log.warn(
            "probe child: refusal seen; child exceeded the {d} s budget while printing its trace, so its exit code was not observed",
            .{probe_deadline_s},
        );
        return;
    }
    if (refused and !exited_zero) return;

    // Say which way it went, and show what the child wrote. A kill or a
    // child that never reached the probe says nothing about
    // Thread.deinit; only a child that ran the probe and did not refuse
    // means the gate did not fire.
    const why = if (killed and !reached)
        std.fmt.comptimePrint("killed by the {d} s watchdog before it started the probe (a startup hang, not evidence about Thread.deinit)", .{probe_deadline_s})
    else if (killed)
        std.fmt.comptimePrint("killed by the {d} s watchdog before it reached a verdict (a timeout, not evidence about Thread.deinit)", .{probe_deadline_s})
    else if (!reached)
        "did not reach the probe (startup failure, not evidence about Thread.deinit)"
    else if (!refused)
        "exited without the refusal (the gate did not fire)"
    else
        "printed the refusal but exited 0 (the gate did not fire)";
    std.log.err(
        "probe child {s}: term={any}; child stderr is {d} bytes, tail:\n{s}",
        .{ why, term, stderr_data.items.len, tail },
    );
    return error.TestUnexpectedResult;
}

fn probeEnvSet() bool {
    var probe_env = global.environMap() catch return false;
    defer probe_env.deinit();
    return probe_env.get("WINTTY_TRIPWIRE_PROBE") != null;
}

// The safety net exists to bound a lost wakeup notify (#1036), and its
// drain alone only bounds it for HIDDEN surfaces. Output never touches
// the mailbox: the pty thread marks the terminal dirty and notifies
// `wakeup` straight from termio's queueRender, so on a visible surface
// a lost notify strands frame state in the terminal with no pending
// wake -- focus loss already canceled the cursor blink, and every
// other wake is a one-shot that already fired. The callback must
// therefore draw what the terminal still owes while visible, and the
// net must never be canceled on the way back to a visible state (the
// shape this file shipped before the strand was understood). The
// idiom test cannot catch a revert of either, so this census pins the
// callback's and the startup path's own source.
//
// What this proves: inside `safetyNetCallback`, in order, a line that
// begins with the mailbox drain, one that begins with the device poll,
// one that begins with the visible gate, and one that begins with the
// draw; and at the start of a line elsewhere in the file, the one call
// that arms the net and no call that cancels it. Each line is cut at
// its first `//` before it is searched, so a comment quoting any of
// these does not satisfy or trip it. A leading `!` is not skipped, so a
// negated visible gate does not satisfy the gate needle. What it does
// not prove: brace depth is not tracked, so a statement inside a block
// that never runs still matches; `/* */` comments and string literals
// are not parsed, and a `//` inside a string literal cuts the rest of
// that line. It pins text order in the source, not that the callback
// executes these when it runs.
test "safety net draws pending frames on visible surfaces" {
    const src = @embedFile("Thread.zig");

    // Identify the callback by its signature, so renames cannot slip
    // past it.
    const sig = "fn safetyNetCallback(";
    const start = std.mem.indexOf(u8, src, sig) orelse
        return error.SafetyNetCallbackMissing;
    const end = start + (std.mem.indexOf(u8, src[start..], "\n}\n") orelse
        return error.BodyNotClosed);
    const body = src[start..end];

    // The mailbox drain stays: hidden surfaces rely on it, and the device
    // poll below releases a removed device they still hold.
    const drain = statementOffset(body, "t.drainMailbox() catch") orelse
        return error.DrainMissing;
    const poll = statementOffset(body, "const recovery_pending = t.renderer.pollDeviceRecovery();") orelse
        return error.DevicePollMissing;
    // The visible-side draw, gated by the pending-frame peek or a device
    // recovery that needs a rebuild. The helper skips the leading `if (`,
    // so the gate needle starts inside the condition.
    const visible_gate = statementOffset(
        body,
        "t.flags.visible and (recovery_pending or t.renderer.hasPendingFrame(t.state)))",
    ) orelse return error.VisibleGateMissing;
    const draw = statementOffset(body, "renderCallback(t, undefined, undefined, {});") orelse
        return error.VisibleDrawMissing;
    if (drain >= poll) return error.DrawOrderWrong;
    if (poll >= visible_gate) return error.VisibleGateOrderWrong;
    if (visible_gate >= draw) return error.VisibleDrawOrderWrong;

    // Armed at thread start, and no cancel path anywhere: canceling on
    // the `.visible = true` transition is the exact revert that left
    // shown surfaces unbounded. The needles are split so this test's own
    // embedded source cannot satisfy or trip them.
    if (statementOffset(src, "self.armSafetyNet" ++ "();") == null)
        return error.ArmSafetyNetMissing;
    if (codeContains(src, "cancelSafetyNet" ++ "("))
        return error.CancelSafetyNetPresent;
}

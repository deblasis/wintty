//! Represents the renderer thread logic. The renderer thread is able to
//! be woken up to render.
pub const Thread = @This();

const std = @import("std");
const builtin = @import("builtin");
const global = @import("../global.zig");
const xev = global.xev;
const crash = @import("../crash/main.zig");
const internal_os = @import("../os/main.zig");
const rendererpkg = @import("../renderer.zig");
const apprt = @import("../apprt.zig");
const configpkg = @import("../config.zig");
const terminalpkg = @import("../terminal/main.zig");
const BlockingQueue = @import("../datastruct/main.zig").BlockingQueue;

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.renderer_thread);

const CURSOR_BLINK_INTERVAL = 600;

/// Whether calls to `drawFrame` must be done from the app thread.
///
/// The type used for sending messages to the IO thread. For now this is
/// hardcoded with a capacity. We can make this a comptime parameter in
/// the future if we want it configurable.
pub const Mailbox = BlockingQueue(rendererpkg.Message, 64);

/// Lifecycle of the OS thread running `threadMain`, so `deinit` can
/// refuse (in Debug) to free state a running thread still reads.
const Lifecycle = enum(u8) { never_started, running, exited };

/// Allocator used for some state
alloc: std.mem.Allocator,

/// Where the OS thread running `threadMain` is in its lifecycle. The
/// thread must be joined before `deinit`.
lifecycle: std.atomic.Value(Lifecycle) = .init(.never_started),

/// The main event loop for the application. The user data of this loop
/// is always the allocator used to create the loop. This is a convenience
/// so that users of the loop always have an allocator.
loop: xev.Loop,

/// This can be used to wake up the renderer and force a render safely from
/// any thread.
wakeup: xev.Async,
wakeup_c: xev.Completion = .{},

/// This can be used to stop the renderer on the next loop iteration.
stop: xev.Async,
stop_c: xev.Completion = .{},

/// The timer used for animations (custom shaders, Kitty graphics).
/// Normal rendering is driven by wakeup messages instead.
render_h: xev.Timer,
render_c: xev.Completion = .{},
render_c_cancel: xev.Completion = .{},

/// The kind of work the currently scheduled animation wake needs,
/// stored when the timer is armed.
animation_wake: rendererpkg.Renderer.AnimationWake.Kind = .draw,

/// This async is used to force a draw immediately. This does not
/// coalesce like the wakeup does.
draw_now: xev.Async,
draw_now_c: xev.Completion = .{},

/// Dedicated wake for a resize. `wakeup` coalesces, and the frame it
/// forces may decide nothing needs drawing; a resize must ride neither
/// of those. "Dedicated" is the operative property, not "non-
/// coalescing": this is an xev.Async like `wakeup`, so a burst of
/// notifies still collapses into one callback -- but the wake is not
/// shared with any mailbox reason, and that one callback unconditionally
/// forces the applying frame (a pending resize is itself a redraw
/// reason in drawFrameLocked). ghostty_surface_set_size notifies this
/// alongside the wakeup, and every callback arms the one-shot backstop
/// below.
resize_now: xev.Async,
resize_now_c: xev.Completion = .{},

/// The timer used for cursor blinking
cursor_h: xev.Timer,
cursor_c: xev.Completion = .{},
cursor_c_cancel: xev.Completion = .{},

/// The timer used for SGR 5 text blinking. Separate from the cursor
/// timer because output resets cursor blink to visible and restarts its
/// timer (`.reset_cursor_blink`); text blink must keep cycling while a
/// program writes.
text_h: xev.Timer,
text_c: xev.Completion = .{},

/// Safety net for a lost wakeup notify. Producers push to this
/// thread's mailbox (or mark the terminal dirty) and then notify
/// `wakeup`; on the IOCP backend that notify can be lost in the
/// window between a completion firing and its re-arm (#1036). While
/// hidden nothing else ticks this loop (focus loss already canceled
/// the cursor timer, and termio's output-driven wakes are gated), and
/// while visible an unfocused surface has no periodic wake either --
/// focus loss cancels the cursor blink -- so a lost notify would
/// otherwise strand a frame until the surface's next output. This
/// timer ticks every few seconds regardless of wakes: hidden it
/// drains the mailbox alone, visible it also draws any frame the
/// terminal still owes (see `hasPendingFrame`). Armed for the whole
/// life of the thread; a tick with nothing stranded is one empty
/// mailbox drain and a cheap dirty peek.
safety_net_h: xev.Timer,
safety_net_c: xev.Completion = .{},

/// One-shot backstop for a resize wake that drew yet still left the
/// swap chain un-resized (a failed ResizeBuffers, a device rebuild in
/// flight). Armed -- moved, on a burst of resizes -- by every resize
/// wake; the callback draws once more if a resize is still pending and
/// disarms. No re-arm loop: a permanently-failing resize must not spin
/// at 8 ms, and later resize wakes re-arm this. What it does NOT cover:
/// a resize_now notify lost in the IOCP re-arm window (#1036 family)
/// never reaches this timer either, because arming happens inside the
/// callback that lost it -- that case is covered by the parallel
/// coalescing wakeup and by the pending-resize redraw term on any later
/// wake, not by this timer. The 2 s safety net above helps only when
/// the terminal is also dirty (its draw gates on hasPendingFrame), so a
/// stranded resize on a clean terminal waits for the next wake.
resize_backstop_h: xev.Timer,
resize_backstop_c: xev.Completion = .{},
resize_backstop_cancel: xev.Completion = .{},

/// Incremental scrollback compression scheduling.
compression: Compression = undefined,

/// The surface we're rendering to.
surface: *apprt.Surface,

/// The underlying renderer implementation.
renderer: *rendererpkg.Renderer,

/// Pointer to the shared state that is used to generate the final render.
state: *rendererpkg.State,

/// The mailbox that can be used to send this thread messages. Note
/// this is a blocking queue so if it is full you will get errors (or block).
mailbox: *Mailbox,

/// Configuration we need derived from the main config.
config: DerivedConfig,

flags: packed struct {
    /// This is true when a blinking cursor should be visible and false
    /// when it should not be visible. This is toggled on a timer by the
    /// thread automatically.
    cursor_blink_visible: bool = false,

    /// The SGR 5 text blink phase, toggled by its own timer: true draws
    /// blinking cells' foreground, false hides it (the cell background
    /// stays). Starting from true means freshly styled text is visible
    /// until the first blink tick.
    text_blink_visible: bool = true,

    /// This is true when the inspector is active.
    has_inspector: bool = false,

    /// This is true when the view is visible. This is used to determine
    /// if we should be rendering or not.
    visible: bool = true,

    /// This is true when the view is focused. This defaults to true
    /// and it is up to the apprt to set the correct value.
    focused: bool = true,
} = .{},

/// Visibility as other threads may read it. `flags.visible` is owned by
/// this thread; the atomic is the same fact published lock-free so the
/// termio side can skip waking us for output nobody can see. The
/// `.visible=true` transition rebuilds from terminal state, so dropped
/// wakes cost nothing but the invisible frames.
visible_flag: std.atomic.Value(bool) = .init(true),

pub const DerivedConfig = struct {
    scrollback_compression: bool,

    pub fn init(config: *const configpkg.Config) DerivedConfig {
        return .{
            .scrollback_compression = config.@"scrollback-compression",
        };
    }
};

/// Initialize the thread. This does not START the thread. This only sets
/// up all the internal state necessary prior to starting the thread. It
/// is up to the caller to start the thread with the threadMain entrypoint.
pub fn init(
    alloc: Allocator,
    config: *const configpkg.Config,
    surface: *apprt.Surface,
    renderer_impl: *rendererpkg.Renderer,
    state: *rendererpkg.State,
) !Thread {
    // Create our event loop.
    var loop = try xev.Loop.init(.{});
    errdefer loop.deinit();

    // This async handle is used to "wake up" the renderer and force a render.
    var wakeup_h = try xev.Async.init();
    errdefer wakeup_h.deinit();

    // This async handle is used to stop the loop and force the thread to end.
    var stop_h = try xev.Async.init();
    errdefer stop_h.deinit();

    // The primary timer for rendering.
    var render_h = try xev.Timer.init();
    errdefer render_h.deinit();

    // Draw now async, see comments.
    var draw_now = try xev.Async.init();
    errdefer draw_now.deinit();

    // The dedicated resize wake and its one-shot backstop, see comments.
    var resize_now = try xev.Async.init();
    errdefer resize_now.deinit();
    var resize_backstop_timer = try xev.Timer.init();
    errdefer resize_backstop_timer.deinit();

    // Setup a timer for blinking the cursor
    var cursor_timer = try xev.Timer.init();
    errdefer cursor_timer.deinit();

    // Setup a timer for SGR 5 text blinking
    var text_timer = try xev.Timer.init();
    errdefer text_timer.deinit();

    // The safety net for lost wakeup notifies (see safety_net_h).
    var safety_net_timer = try xev.Timer.init();
    errdefer safety_net_timer.deinit();

    // The mailbox for messaging this thread
    var mailbox = try Mailbox.create(alloc);
    errdefer mailbox.destroy(alloc);

    var result: Thread = .{
        .alloc = alloc,
        .config = .init(config),
        .loop = loop,
        .wakeup = wakeup_h,
        .stop = stop_h,
        .render_h = render_h,
        .draw_now = draw_now,
        .resize_now = resize_now,
        .cursor_h = cursor_timer,
        .text_h = text_timer,
        .safety_net_h = safety_net_timer,
        .resize_backstop_h = resize_backstop_timer,
        .surface = surface,
        .renderer = renderer_impl,
        .state = state,
        .mailbox = mailbox,
    };

    // Only enable compression if we have it enabled... save some
    // minor resources.
    if (comptime terminalpkg.compression_enabled) {
        result.compression = try .init();
    }

    return result;
}

/// Clean up the thread. This is only safe to call once the thread
/// completes executing; the caller must join prior to this.
pub fn deinit(self: *Thread) void {
    if (builtin.mode == .debug and self.lifecycle.load(.seq_cst) == .running) @panic("Thread.deinit while the thread is running: join the OS " ++
        "thread first (teardown order is notify, join, deinit)");
    self.stop.deinit();
    self.wakeup.deinit();
    self.render_h.deinit();
    self.draw_now.deinit();
    self.resize_now.deinit();
    self.cursor_h.deinit();
    self.text_h.deinit();
    self.safety_net_h.deinit();
    self.resize_backstop_h.deinit();
    if (comptime terminalpkg.compression_enabled)
        self.compression.deinit();
    self.loop.deinit();

    // Nothing can possibly access the mailbox anymore, destroy it.
    self.mailbox.destroy(self.alloc);
}

/// The main entrypoint for the thread.
pub fn threadMain(self: *Thread) void {
    if (self.lifecycle.cmpxchgStrong(.never_started, .running, .seq_cst, .seq_cst) != null) @panic("renderer thread started twice");
    defer _ = self.lifecycle.cmpxchgStrong(.running, .exited, .seq_cst, .seq_cst);

    // Call child function so we can use errors...
    self.threadMain_() catch |err| {
        // In the future, we should expose this on the thread struct.
        log.warn("error in renderer err={}", .{err});
    };
}

fn threadMain_(self: *Thread) !void {
    defer log.debug("renderer thread exited", .{});

    // Right now, on Darwin, `std.Thread.setName` can only name the current
    // thread, and we have no way to get the current thread from within it,
    // so instead we use this code to name the thread instead.
    if (builtin.target.os.tag.isDarwin()) {
        internal_os.macos.pthread_setname_np(&"renderer".*);
    }

    // Setup our crash metadata
    crash.sentry.thread_state = .{
        .type = .renderer,
        .surface = self.renderer.surface_mailbox.surface,
    };
    defer crash.sentry.thread_state = null;

    // Setup our thread QoS
    self.setQosClass();

    // Run our loop start/end callbacks if the renderer cares.
    const has_loop = @hasDecl(rendererpkg.Renderer, "loopEnter");
    if (has_loop) try self.renderer.loopEnter(self);
    defer if (has_loop) self.renderer.loopExit();

    // Run our thread start/end callbacks. This is important because some
    // renderers have to do per-thread setup. For example, OpenGL has to set
    // some thread-local state since that is how it works.
    try self.renderer.threadEnter(self.surface);
    defer self.renderer.threadExit();

    // Start the async handlers
    self.wakeup.wait(&self.loop, &self.wakeup_c, Thread, self, wakeupCallback);
    self.stop.wait(&self.loop, &self.stop_c, Thread, self, stopCallback);
    self.draw_now.wait(&self.loop, &self.draw_now_c, Thread, self, drawNowCallback);
    self.resize_now.wait(&self.loop, &self.resize_now_c, Thread, self, resizeNowCallback);

    // Send an initial wakeup message so that we render right away.
    try self.wakeup.notify();

    // Start blinking the cursor.
    self.cursor_h.run(
        &self.loop,
        &self.cursor_c,
        cursorBlinkInterval(),
        Thread,
        self,
        cursorTimerCallback,
    );

    // SGR 5 text blink is armed by the render pass once a frame has a
    // blinking row (TextBlink.sync), so an idle surface has no text wake.

    // Arm the animation timer in case the renderer already needs
    // animation wakes (e.g. custom shaders loaded at startup).
    self.armAnimationTimer();

    // Arm the safety net for the thread's whole life. It used to cover
    // only hidden surfaces, armed on hide and canceled on show, but a
    // visible surface that lost its notify has no other tick either:
    // focus loss canceled the cursor blink, and output-driven wakes
    // are one-shot notifies that can be lost (#1036). See
    // safetyNetCallback for what each tick does in each state.
    self.armSafetyNet();

    // Run
    log.debug("starting renderer thread", .{});
    defer log.debug("starting renderer thread shutdown", .{});
    _ = try self.loop.run(.until_done);
}

fn setQosClass(self: *const Thread) void {
    // Thread QoS classes are only relevant on macOS.
    if (comptime !builtin.target.os.tag.isDarwin()) return;

    const class: internal_os.macos.QosClass = class: {
        // If we aren't visible (our view is fully occluded) then we
        // always drop our rendering priority down because it's just
        // mostly wasted work.
        //
        // The renderer itself should be doing this as well (for example
        // Metal will stop our DisplayLink) but this also helps with
        // general forced updates and CPU usage i.e. a rebuild cells call.
        if (!self.flags.visible) break :class .utility;

        // If we're not focused, but we're visible, then we set a higher
        // than default priority because framerates still matter but it isn't
        // as important as when we're focused.
        if (!self.flags.focused) break :class .user_initiated;

        // We are focused and visible, we are the definition of user interactive.
        break :class .user_interactive;
    };

    if (internal_os.macos.setQosClass(class)) {
        log.debug("thread QoS class set class={}", .{class});
    } else |err| {
        log.warn("error setting QoS class err={}", .{err});
    }
}

/// Drain the mailbox.
fn drainMailbox(self: *Thread) !void {
    // There's probably a more elegant way to do this...
    //
    // This is effectively an @autoreleasepool{} block, which we need in
    // order to ensure that autoreleased objects are properly released.
    const pool = if (builtin.target.os.tag.isDarwin())
        @import("objc").AutoreleasePool.init()
    else
        void;
    defer if (builtin.target.os.tag.isDarwin()) pool.deinit();

    while (self.mailbox.pop(global.io())) |message| {
        log.debug("mailbox message={}", .{message});
        switch (message) {
            .crash => @panic("crash request, crashing intentionally"),

            .visible => |v| visible: {
                // If our state didn't change we do nothing.
                if (self.flags.visible == v) break :visible;

                // Set our visible state
                self.flags.visible = v;

                // Publish for other threads: termio drops its
                // output-driven redraw wakes while hidden (a wake with
                // nothing to draw costs more than the frames it would
                // have carried), so they need a lock-free read of this.
                self.visible_flag.store(v, .release);

                // Visibility affects our QoS class
                self.setQosClass();

                // Notify the renderer so it can update any state. Before the
                // forced draw below, not after: becoming visible arms a
                // health re-report that the next draw carries, and arming it
                // afterwards would leave that to whatever draw happened to
                // come next.
                self.renderer.setVisible(v);

                // If we became visible then we immediately rebuild cells
                // (renderCallback skips updateFrame while invisible) and
                // draw. Going through renderCallback also reschedules
                // any Kitty graphics animation wakeup that lapsed
                // while we were invisible.
                if (v) _ = renderCallback(self, undefined, undefined, {});

                // Hiding is the strongest "activity stopped" signal a
                // surface gets, and it is also the moment this thread's
                // other wake sources go quiet: output-driven wakes are
                // dropped while hidden (see visible_flag above), so
                // without this kick the compression scheduler would
                // starve on exactly the idle surfaces it exists for.
                // The wake is debounced by its own idle interval and
                // no-ops when nothing changed.
                self.compression.wake(self);

                // The safety net needs nothing from this transition: it
                // is armed for the thread's whole life (see threadMain)
                // and its tick adapts to `flags.visible` on its own.
                // Canceling it on the way back to visible used to leave
                // a show-time surface with no net at all.

                // Note that we're explicitly today not stopping any
                // cursor timers, draw timers, etc. These things have very
                // little resource cost and properly maintaining their active
                // state across different transitions is going to be bug-prone,
                // so its easier to just let them keep firing and have them
                // check the visible state themselves to control their behavior.
            },

            .deep_idle => {
                // Tier B, renderer half: the image copies and the shaped-run
                // cache exist only to make the next frame cheap. Image
                // copies are trimmed only on a hidden surface; a visible
                // surface draws on the wake the idle transition queues, so
                // trimming them would just re-copy them in that wake. The
                // shaped-run cache is trimmed on any deep-idle surface.
                // The terminal's image storage stays the source of truth;
                // trimIdleMemory latches images_lost so the show path
                // rebuilds the copies -- without the latch, live placements
                // would draw with nothing behind them, because no frame
                // revisits placements whose terminal state did not change.
                self.renderer.trimIdleMemory();

                // Idle is the strongest "activity stopped" signal there is,
                // and it arrives on surfaces that may still be visible (an
                // untouched foreground tab), where the hide transition never
                // fires: kick the compression scheduler the same way a hide
                // does so cold pages shed without waiting on a render.
                self.compression.wake(self);
            },

            .focus => |v| focus: {
                // If our state didn't change we do nothing.
                if (self.flags.focused == v) break :focus;

                // Set our state
                self.flags.focused = v;

                // Focus affects our QoS class
                self.setQosClass();

                // Set it on the renderer
                try self.renderer.setFocus(v);

                // Focus gates custom shader animation, so re-arm
                // the animation timer for the new state.
                self.armAnimationTimer();

                if (!v) {
                    // Losing focus stops the cursor blink below, which is
                    // this thread's last periodic wake while otherwise
                    // visible and idle -- the same starvation the hide
                    // transition kicks against (see .visible).
                    self.compression.wake(self);
                }

                CursorBlink(Thread).focusChanged(self);
                TextBlink(Thread).focusChanged(self);
            },

            .reset_cursor_blink => CursorBlink(Thread).reset(self),

            .font_grid => |grid| {
                self.renderer.setFontGrid(grid.grid);
                grid.set.deref(grid.old_key);
            },

            .presentation_health => |v| self.renderer.setPresentationHealth(v),

            .resize => |v| self.renderer.setScreenSize(v),

            .change_config => |config| {
                defer config.alloc.destroy(config.thread);
                defer config.alloc.destroy(config.impl);
                try self.changeConfig(config.thread);
                try self.renderer.changeConfig(config.impl);

                // The config affects what animation wakes the
                // renderer needs (custom shaders, animation mode).
                self.armAnimationTimer();
            },

            .search_viewport_matches => |v| {
                // Note we don't free the new value because we expect our
                // allocators to match.
                if (self.renderer.search_matches) |*m| m.arena.deinit();
                self.renderer.search_matches = v;
                self.renderer.search_matches_dirty = true;
            },

            .search_selected_match => |v| {
                // Note we don't free the new value because we expect our
                // allocators to match.
                if (self.renderer.search_selected_match) |*m| m.arena.deinit();
                self.renderer.search_selected_match = v;
                self.renderer.search_matches_dirty = true;
            },

            .inspector => |v| {
                self.flags.has_inspector = v;
            },

            .macos_display_id => |v| {
                if (@hasDecl(rendererpkg.Renderer, "setMacOSDisplayID")) {
                    try self.renderer.setMacOSDisplayID(v, &self.draw_now);
                }
            },
        }
    }
}

fn changeConfig(self: *Thread, config: *const DerivedConfig) !void {
    // A newly enabled scheduler must reconsider existing history even when no
    // terminal activity occurred while compression was disabled.
    if (comptime terminalpkg.compression_enabled) {
        if (!self.config.scrollback_compression and
            config.scrollback_compression)
        {
            self.compression.activity = null;
        }
    }

    self.config = config.*;
}

/// Whether the last frame has at least one visible row with an SGR 5
/// blinking cell. The text blink timer is armed only while true.
fn blinkingRows(self: *const Thread) bool {
    return self.renderer.hasBlinkingText();
}

/// Trigger a draw. This will not update frame data or anything, it will
/// just trigger a draw/paint.
fn drawFrame(self: *Thread, now: bool) void {
    // If we're invisible, we do not draw.
    if (!self.flags.visible) return;

    // If the renderer is managing a vsync on its own, we only draw
    // when we're forced to via `now`.
    if (!now and self.renderer.hasVsync()) return;

    self.renderer.drawFrame(false) catch |err|
        log.warn("error drawing err={}", .{err});
}

fn wakeupCallback(
    self_: ?*Thread,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Async.WaitError!void,
) xev.CallbackAction {
    _ = r catch |err| {
        log.err("error in wakeup err={}", .{err});
        return .rearm;
    };

    const t = self_.?;

    // When we wake up, we check the mailbox. Mailbox producers should
    // wake up our thread after publishing.
    t.drainMailbox() catch |err|
        log.err("error draining mailbox err={}", .{err});

    // Render immediately
    _ = renderCallback(t, undefined, undefined, {});

    // PageList mutations maintain their own compression dirty state. Checking
    // it here covers output, resize, and viewport scrolling uniformly.
    t.compression.wake(t);

    // The below is not used anymore but if we ever want to introduce
    // a configuration to introduce a delay to coalesce renders, we can
    // use this.
    //
    // // If the timer is already active then we don't have to do anything.
    // if (t.render_c.state() == .active) return .rearm;
    //
    // // Timer is not active, let's start it
    // t.render_h.run(
    //     &t.loop,
    //     &t.render_c,
    //     10,
    //     Thread,
    //     t,
    //     renderCallback,
    // );

    return .rearm;
}

fn drawNowCallback(
    self_: ?*Thread,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Async.WaitError!void,
) xev.CallbackAction {
    _ = r catch |err| {
        log.err("error in draw now err={}", .{err});
        return .rearm;
    };

    // Draw immediately
    const t = self_.?;
    t.drawFrame(true);

    // A draw can leave the renderer wanting another wake (a device
    // rebuild that failed and is due to retry), and this path was the
    // only draw that did not ask.
    t.armAnimationTimer();

    return .rearm;
}

/// How long a resize wake's backstop waits before re-checking. Roughly
/// one frame at 120 Hz: long enough that a normal applying frame (which
/// composes on the next vblank) has had its chance, short enough that a
/// stalled resize stays bounded far under the 2 s safety net.
const resize_backstop_ms: u64 = 8;

fn resizeNowCallback(
    self_: ?*Thread,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Async.WaitError!void,
) xev.CallbackAction {
    _ = r catch |err| {
        log.err("error in resize now err={}", .{err});
        return .rearm;
    };

    const t = self_.?;

    // Drain first, so a `.resize` mailbox message racing this wake sets
    // the renderer's screen size before the draw. Then force the full
    // render pass: the pending-resize term in drawFrameLocked makes this
    // the frame that resizes the swap chain, whichever order the race
    // resolved in.
    t.drainMailbox() catch |err|
        log.err("error draining mailbox (resize) err={}", .{err});
    if (t.flags.visible) {
        _ = renderCallback(t, undefined, undefined, {});
    }

    // Arm (or move) the one-shot backstop.
    t.armResizeBackstop();

    return .rearm;
}

/// Arm the resize backstop, or move its deadline if a previous resize
/// already armed it (the Timer.reset idiom: a burst of resize events
/// keeps one backstop, due 8 ms after the last one).
fn armResizeBackstop(self: *Thread) void {
    self.resize_backstop_h.reset(
        &self.loop,
        &self.resize_backstop_c,
        &self.resize_backstop_cancel,
        resize_backstop_ms,
        Thread,
        self,
        resizeBackstopCallback,
    );
}

fn resizeBackstopCallback(
    self_: ?*Thread,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Timer.RunError!void,
) xev.CallbackAction {
    _ = r catch |err| switch (err) {
        // A reset supersedes this run; the replacement timer carries on.
        error.Canceled => return .disarm,
        else => unreachable,
    };
    const t = self_ orelse return .disarm;

    // One re-check, then disarm either way (no 8 ms spin on a resize
    // that keeps failing: later resize wakes re-arm this, and the
    // safety net applies a still-pending resize on its next tick).
    if (t.flags.visible and t.renderer.hasPendingResize()) {
        _ = renderCallback(t, undefined, undefined, {});
    }
    return .disarm;
}

fn renderCallback(
    self_: ?*Thread,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Timer.RunError!void,
) xev.CallbackAction {
    _ = r catch |err| switch (err) {
        // Sent when a scheduled animation wakeup is superseded by a
        // newer one (Timer.reset cancels the pending run). Nothing to
        // do; the replacement timer carries on.
        error.Canceled => return .disarm,
        else => unreachable,
    };
    const t: *Thread = self_ orelse {
        // This shouldn't happen so we log it.
        log.warn("render callback fired without data set", .{});
        return .disarm;
    };

    // If the display is now unrealized, release GPU resources now
    // we're on the render thread, and do not try to update and draw
    // this frame.
    if (!t.renderer.display_realized) {
        t.renderer.draw_mutex.lockUncancelable(global.io());
        defer t.renderer.draw_mutex.unlock(global.io());

        t.renderer.releaseGpuResources();
        return .disarm;
    }

    // If we're not visible there's no point spending CPU rebuilding cells —
    // we'll catch up when the .visible mailbox message flips us back on.
    // Kitty graphics animations pause with us and resume on visibility.
    if (!t.flags.visible) return .disarm;

    // Update our frame data
    t.renderer.updateFrame(
        t.state,
        t.flags.cursor_blink_visible,
        t.flags.text_blink_visible,
    ) catch |err|
        log.warn("error rendering err={}", .{err});

    // Arm the SGR 5 text blink timer only while the frame has a blinking
    // row; a timer that is already armed stops itself on its next tick
    // when none does.
    TextBlink(Thread).sync(t);

    // Draw
    t.drawFrame(false);

    // Schedule the next animation wake, if the renderer needs one.
    t.armAnimationTimer();

    return .disarm;
}

/// Schedule the animation timer for the renderer's next animation
/// wake, if it needs one.
///
/// This is called after every frame update or animation draw and
/// whenever the wake inputs change (focus, config, visibility
/// regain). Resetting a pending timer is always safe: every call
/// recomputes the wake, so the deadline only ever moves toward the
/// actual next wake.
/// How often the safety net ticks. Slow on purpose: it exists to
/// bound a lost-notify stall (#1036), not to do work -- anything real
/// still arrives through the wakeup async, and the cost of a false
/// alarm is one mailbox drain of an empty queue, a device-removal poll,
/// and, while visible, a cheap dirty peek.
const safety_net_interval_ms: u64 = 2_000;

/// Arm the safety net (idempotent): a repeating timer whose callback
/// drains the mailbox and, while the surface is visible, draws any
/// frame the terminal still owes. Armed once at thread start and
/// never canceled; the tick reads `flags.visible` to decide what the
/// surface needs on this pass.
fn armSafetyNet(self: *Thread) void {
    if (self.safety_net_c.state() == .active) return;
    self.safety_net_h.run(
        &self.loop,
        &self.safety_net_c,
        safety_net_interval_ms,
        Thread,
        self,
        safetyNetCallback,
    );
}

/// The tail of the safety net: keep the timer going for the life of
/// the thread. Extracted so the idiom is unit-tested against the real
/// xev backend.
pub fn safetyNetRearm(
    loop: *xev.Loop,
    timer: *xev.Timer,
    c: *xev.Completion,
    comptime Userdata: type,
    userdata: ?*Userdata,
    comptime cb: fn (?*Userdata, *xev.Loop, *xev.Completion, xev.Timer.RunError!void) xev.CallbackAction,
) xev.CallbackAction {
    // Re-run with a fresh deadline and disarm this completion, the way
    // cursorTimerCallback and animationTimerCallback do. `.rearm` on a
    // timer re-inserts the elapsed deadline on the IOCP backend and
    // starves the port wait; that starved the stop async and hung
    // Surface.deinit's join on the UI thread.
    timer.run(loop, c, safety_net_interval_ms, Userdata, userdata, cb);
    return .disarm;
}

fn safetyNetCallback(
    self_: ?*Thread,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Timer.RunError!void,
) xev.CallbackAction {
    _ = r catch |err| switch (err) {
        // A reset supersedes this run; the replacing timer carries on.
        error.Canceled => return .disarm,
        else => unreachable,
    };
    const t = self_ orelse return .disarm;

    // The drain itself. Whatever pushed messages our way gets them
    // processed on this tick even if their notify was the one that got
    // lost; the not-full condition signal inside the drain wakes any
    // blocked producer immediately.
    t.drainMailbox() catch |err|
        log.err("error draining mailbox (safety net) err={}", .{err});

    // A hidden surface still owns device references. Release a removed
    // device without drawing it, so it cannot block its visible siblings.
    const recovery_pending = t.renderer.pollDeviceRecovery();

    // While hidden the drain above is the whole tick: output-driven wakes
    // are gated off, and the mailbox is the only channel.
    //
    // While visible the mailbox is not where output strands: the pty
    // thread marks the terminal dirty and notifies `wakeup` directly
    // (termio's queueRender), so a lost notify leaves the frame state
    // sitting in the terminal -- dirty rows, a moved cursor -- with
    // nothing left to tick this loop, because focus loss canceled the
    // blink timer and every other wake is a one-shot that already
    // fired. Ask the terminal whether a frame is owed and draw it;
    // on a clean terminal the ask is a cheap peek, not a frame.
    if (t.flags.visible and (recovery_pending or t.renderer.hasPendingFrame(t.state))) {
        _ = renderCallback(t, undefined, undefined, {});
    }

    // Stay armed for the life of the thread.
    return safetyNetRearm(&t.loop, &t.safety_net_h, &t.safety_net_c, Thread, t, safetyNetCallback);
}

fn armAnimationTimer(self: *Thread) void {
    const wake = self.renderer.animationWake() orelse return;
    self.animation_wake = wake.kind;
    self.render_h.reset(
        &self.loop,
        &self.render_c,
        &self.render_c_cancel,
        wake.delay_ms,
        Thread,
        self,
        animationTimerCallback,
    );
}

fn animationTimerCallback(
    self_: ?*Thread,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Timer.RunError!void,
) xev.CallbackAction {
    _ = r catch |err| switch (err) {
        // Sent when a scheduled animation wake is superseded by a
        // newer one (Timer.reset cancels the pending run). Nothing to
        // do; the replacement timer carries on.
        error.Canceled => return .disarm,
        else => unreachable,
    };
    const t: *Thread = self_ orelse {
        // This shouldn't happen so we log it.
        log.warn("animation callback fired without data set", .{});
        return .disarm;
    };

    // Animations pause entirely while we're invisible; the .visible
    // mailbox message re-arms us when we can be seen again.
    if (!t.flags.visible) return .disarm;

    switch (t.animation_wake) {
        // Frame data must be updated (a Kitty animation frame is
        // due). renderCallback updates, draws, and re-arms us.
        .update => return renderCallback(
            t,
            undefined,
            undefined,
            {},
        ),

        // A redraw alone suffices (custom shader time uniform).
        // Draw calls don't update from the terminal state so they
        // are much cheaper than a frame update.
        .draw => {
            t.drawFrame(false);
            t.armAnimationTimer();
            return .disarm;
        },
    }
}

const cursorTimerCallback = CursorBlink(Thread).timerCallback;

/// The cursor blink timer: its focus handling and its callback. Generic
/// over the host so the tests drive this exact code against the real
/// backend. The host has `loop`, `wakeup`, `cursor_h`, `cursor_c`,
/// `cursor_c_cancel`, and `flags.focused` / `flags.cursor_blink_visible`.
pub fn CursorBlink(comptime Host: type) type {
    return struct {
        /// Output-driven reset: show the cursor again and restart its
        /// blink interval. Text blink is intentionally untouched so
        /// continuous output cannot hold SGR 5 text permanently visible.
        pub fn reset(host: *Host) void {
            host.flags.cursor_blink_visible = true;
            if (host.cursor_c.state() == .active) {
                host.cursor_h.reset(
                    &host.loop,
                    &host.cursor_c,
                    &host.cursor_c_cancel,
                    cursorBlinkInterval(),
                    Host,
                    host,
                    timerCallback,
                );
            }
        }

        /// The cursor half of a `.focus` message; `flags.focused` is
        /// already the new value.
        pub fn focusChanged(host: *Host) void {
            if (!host.flags.focused) {
                // If we're not focused, then we stop the cursor blink
                if (host.cursor_c.state() == .active and
                    host.cursor_c_cancel.state() == .dead)
                {
                    host.cursor_h.cancel(
                        &host.loop,
                        &host.cursor_c,
                        &host.cursor_c_cancel,
                        void,
                        null,
                        cursorCancelCallback,
                    );
                }
            } else {
                // If we're focused, we immediately show the cursor again
                // and then restart the timer.
                if (host.cursor_c.state() != .active) {
                    host.flags.cursor_blink_visible = true;
                    host.cursor_h.run(
                        &host.loop,
                        &host.cursor_c,
                        cursorBlinkInterval(),
                        Host,
                        host,
                        timerCallback,
                    );
                }
            }
        }

        pub fn timerCallback(
            self_: ?*Host,
            _: *xev.Loop,
            _: *xev.Completion,
            r: xev.Timer.RunError!void,
        ) xev.CallbackAction {
            _ = r catch |err| switch (err) {
                // Our timer was canceled. Normally by losing focus, but a
                // refocus can land while that cancel is still pending: it
                // sees the blink as active and leaves it, and then this
                // cancel arrives. Start the blink again if we are focused
                // by now, or the surface keeps focus with no blink and
                // possibly a hidden cursor. The completion is already off
                // every loop queue here, so re-running it is safe.
                error.Canceled => {
                    const t = self_ orelse return .disarm;
                    // The state check is defensive for non-IOCP backends: on IOCP the
                    // timer is always dead here, so no Windows test can exercise it.
                    if (t.flags.focused and t.cursor_c.state() == .dead) {
                        t.flags.cursor_blink_visible = true;
                        t.wakeup.notify() catch {};
                        t.cursor_h.run(
                            &t.loop,
                            &t.cursor_c,
                            cursorBlinkInterval(),
                            Host,
                            t,
                            timerCallback,
                        );
                    }
                    return .disarm;
                },

                else => {
                    log.warn("error in cursor timer callback err={}", .{err});
                    unreachable;
                },
            };

            const t: *Host = self_ orelse {
                // This shouldn't happen so we log it.
                log.warn("render callback fired without data set", .{});
                return .disarm;
            };

            t.flags.cursor_blink_visible = !t.flags.cursor_blink_visible;
            t.wakeup.notify() catch {};

            t.cursor_h.run(
                &t.loop,
                &t.cursor_c,
                cursorBlinkInterval(),
                Host,
                t,
                timerCallback,
            );
            return .disarm;
        }
    };
}

/// The SGR 5 text blink timer. It runs on its own interval, separate
/// from the cursor blink timer: output resets cursor blink to visible and
/// restarts its timer, while blinking text must keep cycling under
/// continuous output. Unfocused text stays visible; the timer stops at its
/// next tick and the next focus gain re-arms it. It is armed only while a
/// visible row holds a blinking cell, so an idle surface stops waking.
/// The host has `loop`, `wakeup`, `text_h`, `text_c`, `flags.focused` /
/// `flags.text_blink_visible`, and `blinkingRows()`.
pub fn TextBlink(comptime Host: type) type {
    return struct {
        pub fn focusChanged(host: *Host) void {
            // Both focus states show text from the visible phase: unfocused
            // text must not stay hidden, and a refocus starts visible.
            host.flags.text_blink_visible = true;
            sync(host);
        }

        /// Arm the timer when focused and the frame has a blinking row.
        /// An already-armed timer is left alone; its callback disarms itself
        /// on the first tick where nothing blinks, without a wake. Arming
        /// leaves the phase alone: the tick flips it, so the renderer sees
        /// the change and rebuilds the rows.
        pub fn sync(host: *Host) void {
            if (!host.flags.focused or !host.blinkingRows()) return;
            if (host.text_c.state() == .active) return;
            host.text_h.run(
                &host.loop,
                &host.text_c,
                cursorBlinkInterval(),
                Host,
                host,
                timerCallback,
            );
        }

        pub fn timerCallback(
            self_: ?*Host,
            _: *xev.Loop,
            _: *xev.Completion,
            r: xev.Timer.RunError!void,
        ) xev.CallbackAction {
            _ = r catch |err| switch (err) {
                error.Canceled => return .disarm,
                else => unreachable,
            };
            const t: *Host = self_ orelse {
                log.warn("text blink callback fired without data set", .{});
                return .disarm;
            };

            // Focus loss forced the visible phase. Stop here and let the
            // next focus gain start the timer again, so an unfocused
            // surface keeps no periodic wake from text blink.
            if (!t.flags.focused) return .disarm;

            // Nothing on screen blinks: stop instead of waking the renderer
            // every interval for a phase that hides nothing.
            if (!t.blinkingRows()) return .disarm;

            t.flags.text_blink_visible = !t.flags.text_blink_visible;
            t.wakeup.notify() catch {};

            t.text_h.run(
                &t.loop,
                &t.text_c,
                cursorBlinkInterval(),
                Host,
                t,
                timerCallback,
            );
            return .disarm;
        }
    };
}

fn cursorCancelCallback(
    _: ?*void,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Timer.CancelError!void,
) xev.CallbackAction {
    // This makes it easier to work across platforms where different platforms
    // support different sets of errors, so we just unify it.
    const CancelError = xev.Timer.CancelError || error{
        Canceled,
        NotFound,
        Unexpected,
    };

    _ = r catch |err| switch (@as(CancelError, @errorCast(err))) {
        error.Canceled => {}, // success
        error.NotFound => {}, // completed before it could cancel
        else => {
            log.warn("error in cursor cancel callback err={}", .{err});
            unreachable;
        },
    };

    return .disarm;
}

// fn prepFrameCallback(h: *libuv.Prepare) void {
//     _ = h;
//
//     tracy.frameMark();
// }

fn stopCallback(
    self_: ?*Thread,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Async.WaitError!void,
) xev.CallbackAction {
    _ = r catch unreachable;
    self_.?.loop.stop();
    return .disarm;
}

/// Returns the interval for the blinking cursor in milliseconds.
pub fn cursorBlinkInterval() u64 {
    if (std.valgrind.runningOnValgrind() > 0) {
        // If we're running under Valgrind, the cursor blink adds enough
        // churn that it makes some stalls annoying unless you're on a
        // super powerful computer, so we delay it.
        //
        // This is a hack, we should change some of our cursor timer
        // logic to be more efficient:
        // https://github.com/ghostty-org/ghostty/issues/8003
        return CURSOR_BLINK_INTERVAL * 5;
    }

    return CURSOR_BLINK_INTERVAL;
}

/// Schedules incremental terminal compression after renderer activity stops.
///
/// This owns all renderer-specific compression state. The terminal decides
/// when compression-relevant activity changes and performs the actual work;
/// the renderer only provides idle scheduling and avoids waiting for the
/// terminal lock.
const Compression = struct {
    const idle_interval = 250;
    const step_interval = 1;

    timer: xev.Timer,
    completion: xev.Completion = .{},
    reset_completion: xev.Completion = .{},
    activity: ?u64 = null,

    fn init() !Compression {
        return .{ .timer = try xev.Timer.init() };
    }

    fn deinit(self: *Compression) void {
        self.timer.deinit();
    }

    /// Start or postpone compression after a renderer wake.
    fn wake(self: *Compression, thread: *Thread) void {
        // If we have no compression then don't do anything.
        if (comptime !terminalpkg.compression_enabled) return;
        if (!thread.config.scrollback_compression) return;

        // PageList activity, rather than a generic renderer wake, restarts the
        // idle interval. In particular, the inspector wakes the renderer every
        // frame without changing terminal contents and must not starve this
        // timer indefinitely.
        if (thread.state.mutex.tryLock()) {
            defer thread.state.mutex.unlock(global.io());
            // A dormant terminal is torn down; the activity read below
            // would walk freed pages, so treat it as nothing-to-do (the
            // step path reaches the same conclusion through its own
            // guard).
            if (thread.state.dormant.load(.acquire)) return;
            const activity = thread.state.terminal.compressionActivity();
            if (self.activity == activity) return;
            self.activity = activity;
        } else if (self.completion.state() == .active) {
            // Contention doesn't prove that compression-relevant activity
            // changed. Keep an existing deadline so frequent inspector frames
            // cannot postpone compression forever. The timer rechecks both the
            // activity token and lock availability before doing any work.
            return;
        }

        // Contention may mean parsing is active. Scheduling is a harmless
        // false positive when no compression work is actually pending, but is
        // necessary when no timer is already active.
        self.schedule(thread, idle_interval);
    }

    /// Start the one-shot timer, or move its deadline if it is already active.
    fn schedule(self: *Compression, thread: *Thread, delay_ms: u64) void {
        self.timer.reset(
            &thread.loop,
            &self.completion,
            &self.reset_completion,
            delay_ms,
            Thread,
            thread,
            timerCallback,
        );
    }

    fn timerCallback(
        thread_: ?*Thread,
        _: *xev.Loop,
        _: *xev.Completion,
        result: xev.Timer.RunError!void,
    ) xev.CallbackAction {
        _ = result catch |err| switch (err) {
            error.Canceled => return .disarm,
            else => {
                log.warn("error in compression timer err={}", .{err});
                return .disarm;
            },
        };

        const thread = thread_ orelse return .disarm;
        const self = &thread.compression;

        if (self.step(thread)) |delay| self.schedule(thread, delay);
        return .disarm;
    }

    /// Try one bounded step without waiting for the terminal lock. The return
    /// value is the delay before another attempt, or null when work is done.
    fn step(self: *Compression, thread: *Thread) ?u64 {
        if (!thread.config.scrollback_compression) return null;

        const state = thread.state;
        if (!state.mutex.tryLock()) return idle_interval;
        defer state.mutex.unlock(global.io());

        // A dormant terminal is torn down; its pages exist only as the
        // IO thread's snapshot bytes. Nothing to compress, and the
        // terminal must not be read.
        if (state.dormant.load(.acquire)) return null;

        const activity = state.terminal.compressionActivity();
        if (self.activity != activity) {
            self.activity = activity;
            return idle_interval;
        }

        return switch (state.terminal.compress(.incremental)) {
            .pending => step_interval,
            .unsupported,
            .complete,
            => null,
        };
    }
};

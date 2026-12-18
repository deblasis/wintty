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
fn safetyNetRearm(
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
fn CursorBlink(comptime Host: type) type {
    return struct {
        /// Output-driven reset: show the cursor again and restart its
        /// blink interval. Text blink is intentionally untouched so
        /// continuous output cannot hold SGR 5 text permanently visible.
        fn reset(host: *Host) void {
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
        fn focusChanged(host: *Host) void {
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

        fn timerCallback(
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
fn TextBlink(comptime Host: type) type {
    return struct {
        fn focusChanged(host: *Host) void {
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
        fn sync(host: *Host) void {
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

        fn timerCallback(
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
fn cursorBlinkInterval() u64 {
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
        fn notify(self: *@This()) !void {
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
        fn notify(self: *@This()) !void {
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

    fn blinkingRows(self: *const @This()) bool {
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

// The idiom test above drives safetyNetRearm directly, so it cannot
// catch a revert of safetyNetCallback's callsite (back to a bare
// `return .rearm;`) while the helper itself stays correct. This census
// closes that gap: it scans every xev.Timer callback's own source text
// for the literal string that reintroduces the starvation bug.
test "no xev.Timer callback in this file returns .rearm" {
    const src = @embedFile("Thread.zig");

    // The set is DERIVED, not listed. An earlier version of this test named
    // three callbacks while the file had five: renderCallback and
    // Compression.timerCallback went unwatched, so a `.rearm` reintroducing
    // this exact hang in either would have kept the census green, which is
    // the false negative the census exists to prevent. The commented-out
    // render-coalescing block earlier in this file contemplates precisely
    // that return. Identify every timer callback by its return type instead,
    // so a new one is covered the day it is written.
    // Split so the needle never appears contiguously in this file: an
    // unsplit literal would match its own text here and scan this test's
    // body as if it were a callback.
    const sig = "xev.Timer." ++ "RunError!void";
    var found: usize = 0;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, src, i, sig)) |hit| {
        i = hit + sig.len;

        // Scan FORWARD from the signature to the next closing brace at
        // column 0. The body always follows the signature, so there is no
        // need to walk back to the `fn` keyword, which is ambiguous anyway:
        // one of these signatures is a callback-typed parameter, and the
        // nearest preceding `fn ` there is that parameter's own type.
        // Overshooting into a later function only widens the region, which
        // can add a false failure but never hide a real one.
        const end = hit + (std.mem.indexOf(u8, src[hit..], "\n}\n") orelse
            return error.BodyNotClosed);
        found += 1;
        try std.testing.expect(std.mem.indexOf(u8, src[hit..end], "return .rearm") == null);
    }

    // A scan that matched nothing would pass while proving nothing. Five is
    // what the file carries today; it may grow, and must not silently shrink.
    try std.testing.expect(found >= 5);
}

// The refusal below is a Debug-only panic, so a test cannot observe it
// firing without crashing the runner. This census pins that the gate
// and the refusal exist in deinit: deleting or weakening either keeps
// the runner green only by failing here first. Split needles so the
// test's own text cannot match itself.
test "deinit refuses to run while the thread is running" {
    const src = @embedFile("Thread.zig");
    const gate = "builtin.mode == .debug and self.lifecycle" ++ ".load(.seq_cst) == .running";
    const refusal = "deinit while the thread is running: join the " ++ "OS ";
    const entry = "cmpxchgStrong(.never_" ++ "started, .running";
    try std.testing.expect(std.mem.indexOf(u8, src, gate) != null);
    try std.testing.expect(std.mem.indexOf(u8, src, refusal) != null);
    // Without the entry transition the refusal can never fire: the
    // lifecycle stays never_started and deinit sails through. Pin the
    // arming side too, not just the gate.
    try std.testing.expect(std.mem.indexOf(u8, src, entry) != null);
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
test "safety net draws pending frames on visible surfaces" {
    const src = @embedFile("Thread.zig");

    // Identify the callback by its signature, the way the .rearm
    // census identifies callbacks, so renames cannot slip past it.
    const sig = "fn safetyNetCallback(";
    const start = std.mem.indexOf(u8, src, sig) orelse
        return error.SafetyNetCallbackMissing;
    const end = start + (std.mem.indexOf(u8, src[start..], "\n}\n") orelse
        return error.BodyNotClosed);
    const body = src[start..end];

    // The visible-side draw, gated by the pending-frame peek or a device
    // recovery that needs a rebuild.
    try std.testing.expect(std.mem.indexOf(u8, body, "t.flags.visible and (recovery_pending or t.renderer.hasPendingFrame(t.state))") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "renderCallback(t, undefined, undefined, {})") != null);
    // The mailbox drain stays: hidden surfaces rely on it, and the device
    // poll below releases a removed device they still hold.
    try std.testing.expect(std.mem.indexOf(u8, body, "drainMailbox") != null);
    const poll = std.mem.indexOf(u8, body, "pollDeviceRecovery") orelse
        return error.DevicePollMissing;
    const visible_gate = std.mem.indexOf(
        u8,
        body,
        "t.flags.visible and (recovery_pending or t.renderer.hasPendingFrame(t.state))",
    ) orelse return error.VisibleGateMissing;
    try std.testing.expect(poll < visible_gate);

    // Armed at thread start, and no cancel path anywhere: canceling on
    // the `.visible = true` transition is the exact revert that left
    // shown surfaces unbounded. The needles are split so this test's
    // own embedded source cannot satisfy or trip them (a whole-file
    // @embedFile census matches itself otherwise).
    try std.testing.expect(std.mem.indexOf(u8, src, "self.armSafetyNet" ++ "();") != null);
    try std.testing.expect(std.mem.indexOf(u8, src, "cancelSafetyNet" ++ "(") == null);
}

//! App is the primary GUI application for ghostty. This builds the window,
//! sets up the renderer, etc. The primary run loop is started by calling
//! the "run" function.
const App = @This();

const std = @import("std");
const builtin = @import("builtin");
const assert = @import("quirks.zig").inlineAssert;
const Allocator = std.mem.Allocator;
const apprt = @import("apprt.zig");
const Surface = @import("Surface.zig");
const input = @import("input.zig");
const configpkg = @import("config.zig");
const Config = configpkg.Config;
const BlockingQueue = @import("datastruct/main.zig").BlockingQueue;
const renderer = @import("renderer.zig");
const font = @import("font/main.zig");
const global = @import("global.zig");

const log = std.log.scoped(.app);

const SurfaceList = std.ArrayList(*apprt.Surface);

/// General purpose allocator
alloc: Allocator,

/// The list of surfaces that are currently active.
surfaces: SurfaceList,

/// This is true if the app that Ghostty is in is focused. This may
/// mean that no surfaces (terminals) are focused but the app is still
/// focused, i.e. may an about window. On macOS, this concept is known
/// as the "active" app while focused windows are known as the
/// "main" window.
///
/// This is used to determine if keyboard shortcuts that are non-global
/// should be processed. If the app is not focused, then we don't want
/// to process keyboard shortcuts that are not global.
///
/// This defaults to true since we assume that the app is focused when
/// Ghostty is initialized but a well behaved apprt should call
/// focusEvent to set this to the correct value right away.
focused: bool = true,

/// The last focused surface. This surface may not be valid;
/// you must always call hasSurface to validate it.
focused_surface: ?*Surface = null,

/// The mailbox that can be used to send this thread messages. Note
/// this is a blocking queue so if it is full you will get errors (or block).
mailbox: Mailbox.Queue,

/// The set of font GroupCache instances shared by surfaces with the
/// same font configuration.
font_grid_set: font.SharedGridSet,

/// The app-scoped render device, shared by the renderers of all surfaces.
device: ?*renderer.Device,

// Used to rate limit desktop notifications. Some platforms (notably macOS) will
// run out of resources if desktop notifications are sent too fast and the OS
// will kill Ghostty.
last_notification_time: ?std.Io.Timestamp = null,
last_notification_digest: u64 = 0,

/// The conditional state of the configuration. See the equivalent field
/// in the Surface struct for more information. In this case, this applies
/// to the app-level config and as a default for new surfaces.
config_conditional_state: configpkg.ConditionalState,

/// Set to false once we've created at least one surface. This
/// never goes true again. This can be used by surfaces to determine
/// if they are the first surface.
first: bool = true,

pub const CreateError = Allocator.Error || font.SharedGridSet.InitError;

/// Create a new app instance. This returns a stable pointer to the app
/// instance which is required for callbacks.
pub fn create(alloc: Allocator) CreateError!*App {
    var app = try alloc.create(App);
    errdefer alloc.destroy(app);
    try app.init(alloc);

    // If font discovery supports warmup, then we call it. Some font
    // mechanisms (e.g. CoreText) have a multi-millisecond one-time cost
    // on startup.
    if (comptime @hasDecl(font.Discover, "warmup")) {
        if (std.Thread.spawn(
            .{},
            font.Discover.warmup,
            .{},
        )) |thr| thr.detach() else |err| {
            log.warn("font warmup thread spawn failed err={}", .{err});
        }
    }

    // Same for the renderer's graphics API (e.g. Metal), which pays
    // one-time framework initialization costs on first use.
    if (comptime @hasDecl(renderer.Device, "warmup")) {
        if (std.Thread.spawn(
            .{},
            renderer.Device.warmup,
            .{},
        )) |thr| thr.detach() else |err| {
            log.warn("renderer warmup thread spawn failed err={}", .{err});
        }
    }

    return app;
}

/// Initialize the main app instance. This creates the main window, sets
/// up the renderer state, compiles the shaders, etc. This is the primary
/// "startup" logic.
///
/// After calling this function, well behaved apprts should then call
/// `focusEvent` to set the initial focus state of the app.
pub fn init(
    self: *App,
    alloc: Allocator,
) CreateError!void {
    var font_grid_set = try font.SharedGridSet.init(alloc);
    errdefer font_grid_set.deinit();

    self.* = .{
        .alloc = alloc,
        .surfaces = .empty,
        .mailbox = .{},
        .font_grid_set = font_grid_set,
        .device = null,
        .config_conditional_state = .{},
    };

    // `init` runs on the embedder's app thread, the only thread that
    // calls `tick` and so the only one that drains the mailbox. Record it
    // HERE, before any producer can reach the queue: a surface restored
    // at startup writes into a queue no tick has drained yet, and a push
    // from this thread must already know it is the drainer's own.
    self.mailbox.setConsumerThread(std.Thread.getCurrentId());
}

pub fn deinit(self: *App) void {
    // Clean up all our surfaces
    for (self.surfaces.items) |surface| surface.deinit();
    self.surfaces.deinit(self.alloc);

    // Clean up our font group cache
    // We should have zero items in the grid set at this point because
    // destroy only gets called when the app is shutting down and this
    // should gracefully close all surfaces.
    assert(self.font_grid_set.count() == 0);
    self.font_grid_set.deinit();

    // Clean up our render device. This must happen after all surfaces
    // are gone since their renderers borrow it.
    if (self.device) |dev| dev.deinit(self.alloc);
}

pub fn destroy(self: *App) void {
    // Deinitialize the app
    self.deinit();

    // Free the app memory
    self.alloc.destroy(self);
}

/// Tick ticks the app loop. This will drain our mailbox and process those
/// events. This should be called by the application runtime on every loop
/// tick.
pub fn tick(self: *App, rt_app: *apprt.App) !void {
    // Drain our mailbox
    try self.drainMailbox(rt_app);
}

/// Update the configuration associated with the app. This can only be
/// called from the main thread. The caller owns the config memory. The
/// memory can be freed immediately when this returns.
pub fn updateConfig(self: *App, rt_app: *apprt.App, config: *const Config) !void {
    // Go through and update all of the surface configurations.
    for (self.surfaces.items) |surface| {
        try surface.core().handleMessage(.{ .change_config = config });
    }

    // Apply our conditional state. If we fail to apply the conditional state
    // then we log and attempt to move forward with the old config.
    // We only apply this to the app-level config because the surface
    // config applies its own conditional state.
    var applied_: ?configpkg.Config = config.changeConditionalState(
        self.config_conditional_state,
    ) catch |err| err: {
        log.warn("failed to apply conditional state to config err={}", .{err});
        break :err null;
    };
    defer if (applied_) |*c| c.deinit();
    const applied: *const configpkg.Config = if (applied_) |*c| c else config;

    // Notify the apprt that the app has changed configuration.
    _ = try rt_app.performAction(
        .app,
        .config_change,
        .{ .config = applied },
    );
}

/// Add an initialized surface. This is really only for the runtime
/// implementations to call and should NOT be called by general app users.
/// The surface must be from the pool.
pub fn addSurface(
    self: *App,
    rt_surface: *apprt.Surface,
) Allocator.Error!void {
    try self.surfaces.append(self.alloc, rt_surface);

    // Since we have non-zero surfaces, we can cancel the quit timer.
    // It is up to the apprt if there is a quit timer at all and if it
    // should be canceled.
    _ = rt_surface.rtApp().performAction(
        .app,
        .quit_timer,
        .stop,
    ) catch |err| {
        log.warn("error stopping quit timer err={}", .{err});
    };
}

/// Delete the surface from the known surface list. This will NOT call the
/// destructor or free the memory.
pub fn deleteSurface(self: *App, rt_surface: *apprt.Surface) void {
    // If this surface is the focused surface then we need to clear it.
    // There was a bug where we relied on hasSurface to return false and
    // just let focused surface be but the allocator was reusing addresses
    // after free and giving false positives, so we must clear it.
    if (self.focused_surface) |focused| {
        if (focused == rt_surface.core()) {
            self.focused_surface = null;
        }
    }

    var i: usize = 0;
    while (i < self.surfaces.items.len) {
        if (self.surfaces.items[i] == rt_surface) {
            _ = self.surfaces.swapRemove(i);
            continue;
        }

        i += 1;
    }

    // If we have no surfaces, we can start the quit timer. It is up to the
    // apprt to determine if this is necessary.
    if (self.surfaces.items.len == 0) _ = rt_surface.rtApp().performAction(
        .app,
        .quit_timer,
        .start,
    ) catch |err| {
        log.warn("error starting quit timer err={}", .{err});
    };
}

/// The last focused surface. This is only valid while on the main thread
/// before tick is called.
pub fn focusedSurface(self: *const App) ?*Surface {
    const surface = self.focused_surface orelse return null;
    if (!self.hasSurface(surface)) return null;
    return surface;
}

/// Returns true if confirmation is needed to quit the app. It is up to
/// the apprt to call this.
pub fn needsConfirmQuit(self: *const App) bool {
    for (self.surfaces.items) |v| {
        if (v.core().needsConfirmQuit()) return true;
    }

    return false;
}

/// Drain the mailbox.
fn drainMailbox(self: *App, rt_app: *apprt.App) !void {
    while (self.mailbox.pop(global.io())) |message| {
        if (comptime std.log.logEnabled(.debug, .app)) {
            switch (message) {
                // these tend to be way too verbose for normal debugging
                else => log.debug("mailbox message={t}", .{message}),
            }
        }
        switch (message) {
            .open_config => |v| try self.performAction(
                rt_app,
                .{
                    .open_config = switch (v) {
                        .os_open => .os_open,
                        .new_window => .new_window,
                    },
                },
            ),
            .new_window => |msg| try self.newWindow(rt_app, msg),
            .close => |surface| self.closeSurface(surface),
            .surface_message => |msg| try self.surfaceMessage(msg.surface, msg.message),

            // If we're quitting, then we set the quit flag and stop
            // draining the mailbox immediately. This lets us defer
            // mailbox processing to the next tick so that the apprt
            // can try to quit as quickly as possible.
            .quit => {
                log.info("quit message received, short circuiting mailbox drain", .{});
                try self.performAction(rt_app, .quit);
                return;
            },
        }
    }
}

pub fn closeSurface(self: *App, surface: *Surface) void {
    if (!self.hasSurface(surface)) return;
    surface.close();
}

pub fn focusSurface(self: *App, surface: *Surface) void {
    if (!self.hasSurface(surface)) return;
    self.focused_surface = surface;
}

/// Create a new window
pub fn newWindow(self: *App, rt_app: *apprt.App, msg: Message.NewWindow) !void {
    const target: apprt.Target = target: {
        const parent = msg.parent orelse break :target .app;
        if (self.hasSurface(parent)) break :target .{ .surface = parent };
        break :target .app;
    };

    _ = try rt_app.performAction(
        target,
        .new_window,
        {},
    );
}

/// Handle an app-level focus event. This should be called whenever
/// the focus state of the entire app containing Ghostty changes.
/// This is separate from surface focus events. See the `focused`
/// field for more information.
pub fn focusEvent(self: *App, focused: bool) void {
    // Prevent redundant focus events
    if (self.focused == focused) return;

    log.debug("focus event focused={}", .{focused});
    self.focused = focused;
}

/// Handle a key event at the app-scope. If this key event is used,
/// this will return true and the caller shouldn't continue processing
/// the event. If the event is not used, this will return false.
///
/// If the app currently has focus then all key events are processed.
/// If the app does not have focus then only global key events are
/// processed.
pub fn keyEvent(
    self: *App,
    rt_app: *apprt.App,
    event: input.KeyEvent,
) bool {
    switch (event.action) {
        // We don't care about key release events.
        .release => return false,

        // Continue processing key press events.
        .press, .repeat => {},
    }

    // Get the keybind entry for this event. We don't support key sequences
    // so we can look directly in the top-level set.
    const entry = rt_app.config.keybind.set.getEvent(event) orelse return false;
    const leaf: input.Binding.Set.GenericLeaf = switch (entry.value_ptr.*) {
        // Sequences aren't supported. Our configuration parser verifies
        // this for global keybinds but we may still get an entry for
        // a non-global keybind.
        .leader => return false,

        // Leaf entries are good
        inline .leaf, .leaf_chained => |leaf| leaf.generic(),
    };
    const actions: []const input.Binding.Action = leaf.actionsSlice();
    assert(actions.len > 0);

    // If we aren't focused, then we only process global keybinds.
    if (!self.focused and !leaf.flags.global) return false;

    // Global keybinds are done using performAll so that they
    // can target all surfaces too.
    if (leaf.flags.global) {
        self.performAllChainedAction(rt_app, actions);
        return true;
    }

    // Must be focused to process non-global keybinds
    assert(self.focused);
    assert(!leaf.flags.global);

    // If we are focused, then we process keybinds only if they are
    // app-scoped. Otherwise, we do nothing. Surface-scoped should
    // be processed by Surface.keyEvent. For chained actions, all
    // actions must be app-scoped.
    for (actions) |action| if (action.scoped(.app) == null) return false;

    // Unlike performAllChainedAction this loop has no endsChain break.
    // It does not need one: appendChain refuses to append after an action
    // that ends the chain, so an action that frees this slice is always
    // the last one and the loop stops without reading the slice again.
    for (actions) |action| {
        self.performAction(
            rt_app,
            action.scoped(.app).?,
        ) catch |err| {
            log.warn("error performing app keybind action action={s} err={}", .{
                @tagName(action),
                err,
            });
        };
    }

    return true;
}

/// Call to notify Ghostty that the color scheme for the app has changed.
/// "Color scheme" in this case refers to system themes such as "light/dark".
pub fn colorSchemeEvent(
    self: *App,
    rt_app: *apprt.App,
    scheme: apprt.ColorScheme,
) !void {
    const new_scheme: configpkg.ConditionalState.Theme = switch (scheme) {
        .light => .light,
        .dark => .dark,
    };

    // If our scheme didn't change, then we don't do anything.
    if (self.config_conditional_state.theme == new_scheme) return;

    // Setup our conditional state which has the current color theme.
    self.config_conditional_state.theme = new_scheme;

    // Request our configuration be reloaded because the new scheme may
    // impact the colors of the app.
    _ = try rt_app.performAction(
        .app,
        .reload_config,
        .{ .soft = true },
    );
}

/// Perform a binding action. This only accepts actions that are scoped
/// to the app. Callers can use performAllAction to perform any action
/// and any non-app-scoped actions will be performed on all surfaces.
pub fn performAction(
    self: *App,
    rt_app: *apprt.App,
    action: input.Binding.Action.Scoped(.app),
) !void {
    switch (action) {
        .unbind => unreachable,
        .ignore => {},
        .quit => _ = try rt_app.performAction(.app, .quit, {}),
        .new_window => _ = try self.newWindow(rt_app, .{ .parent = null }),
        .open_config => |v| _ = try rt_app.performAction(
            .app,
            .open_config,
            switch (v) {
                .os_open => .os_open,
                .new_window => .new_window,
            },
        ),
        .reload_config => _ = try rt_app.performAction(.app, .reload_config, .{}),
        .set_window_theme => |v| _ = try rt_app.performAction(
            .app,
            .set_window_theme,
            switch (v) {
                .config => .config,
                .system => .system,
                .light => .light,
                .dark => .dark,
            },
        ),
        .close_all_windows => _ = try rt_app.performAction(.app, .close_all_windows, {}),
        .toggle_quick_terminal => _ = try rt_app.performAction(.app, .toggle_quick_terminal, {}),
        .toggle_visibility => _ = try rt_app.performAction(.app, .toggle_visibility, {}),
        .check_for_updates => _ = try rt_app.performAction(.app, .check_for_updates, {}),
        .show_gtk_inspector => _ = try rt_app.performAction(.app, .show_gtk_inspector, {}),
        .undo => _ = try rt_app.performAction(.app, .undo, {}),

        .redo => _ = try rt_app.performAction(.app, .redo, {}),
    }
}

/// Performs a chained action. We will continue executing each action
/// even if there is a failure in a prior action.
pub fn performAllChainedAction(
    self: *App,
    rt_app: *apprt.App,
    actions: []const input.Binding.Action,
) void {
    for (actions) |action| {
        self.performAllAction(rt_app, action) catch |err| {
            log.warn("error performing chained action action={s} err={}", .{
                @tagName(action),
                err,
            });
        };

        // This slice is owned by the keybind set of the surface the
        // binding came from, and a close or a config reload may have
        // freed that set by now, so there is nothing left to read.
        if (action.endsChain()) break;
    }
}

/// Perform an app-wide binding action. If the action is surface-specific
/// then it will be performed on all surfaces. To perform only app-scoped
/// actions, use performAction.
pub fn performAllAction(
    self: *App,
    rt_app: *apprt.App,
    action: input.Binding.Action,
) !void {
    switch (action.scope()) {
        // App-scoped actions are handled by the app so that they aren't
        // repeated for each surface (since each surface forwards
        // app-scoped actions back up).
        .app => try self.performAction(
            rt_app,
            action.scoped(.app).?, // asserted through the scope match
        ),

        // Surface-scoped actions are performed on all surfaces. Errors
        // are logged but processing continues.
        .surface => for (self.surfaces.items) |surface| {
            _ = surface.core().performBindingAction(action) catch |err| {
                log.warn("error performing binding action on surface id={x} err={}", .{
                    surface.core().id,
                    err,
                });
            };
        },
    }
}

/// Handle a window message
fn surfaceMessage(self: *App, surface: *Surface, msg: apprt.surface.Message) !void {
    // We want to ensure our window is still active. Window messages
    // are quite rare and we normally don't have many windows so we do
    // a simple linear search here.
    try deliverSurfaceMessage(self.hasSurface(surface), surface, msg);
}

/// Hand `msg` to `surface` if it is still alive. If it is not, it probably
/// quit before we handled the message, which is not a problem, but a
/// message can own memory (a program status report's copy, a long pwd).
fn deliverSurfaceMessage(alive: bool, surface: anytype, msg: apprt.surface.Message) !void {
    if (!alive) {
        msg.deinit();
        return;
    }
    try surface.handleMessage(msg);
}

fn hasSurface(self: *const App, surface: *const Surface) bool {
    for (self.surfaces.items) |v| {
        if (v.core() == surface) return true;
    }

    return false;
}

/// Search for a surface by a 64 bit unique ID.
pub fn findSurfaceByID(self: *const App, id: u64) ?*Surface {
    for (self.surfaces.items) |v| {
        const surface: *Surface = v.core();
        if (surface.id == id) return surface;
    }

    return null;
}

/// The message types that can be sent to the app thread.
pub const Message = union(enum) {
    // Open the configuration file
    open_config: OpenConfig,

    /// Create a new terminal window.
    new_window: NewWindow,

    /// Close a surface. This notifies the runtime that a surface
    /// should close.
    close: *Surface,

    /// Quit
    quit: void,

    /// A message for a specific surface.
    surface_message: struct {
        surface: *Surface,
        message: apprt.surface.Message,
    },

    /// Release anything the message owns. `Mailbox.push` calls this when
    /// a full queue makes it give the message up.
    ///
    /// Exhaustive on purpose: a variant that starts owning memory has to
    /// be decided here rather than compiling into a silent leak on every
    /// drop.
    pub fn deinit(self: Message) void {
        switch (self) {
            .surface_message => |v| v.message.deinit(),

            .open_config,
            .new_window,
            .close,
            .quit,
            => {},
        }
    }

    const NewWindow = struct {
        /// The parent surface
        parent: ?*Surface = null,
    };

    pub const OpenConfig = enum {
        /// Open the config in the OS default editor.
        os_open,
        /// Open the config in a new window using $EDITOR or $VISUAL
        new_window,
    };
};

/// Mailbox is the way that other threads send the app thread messages.
pub const Mailbox = struct {
    /// The type used for sending messages to the app thread.
    pub const Queue = BlockingQueue(Message, 64);

    /// How long one push may wait for a slot, and how many windows of that
    /// wait it may spend, before it gives the message up and latches
    /// `wedged`. The two pairs are `BlockingQueue`'s; see there for why
    /// they differ.
    pub const Budget = struct {
        timeout_ns: u64,
        attempts: usize,

        /// For a producer that is NOT the thread that drains the queue.
        /// The cost of the wait is a stalled background job.
        pub const background: Budget = .{
            .timeout_ns = Queue.wake_retry_timeout_ns,
            .attempts = Queue.wake_retry_attempts,
        };

        /// For a producer that IS the thread that drains the queue. The
        /// cost of the wait is a frozen window, and the queue cannot drain
        /// until this call returns.
        pub const ui: Budget = .{
            .timeout_ns = Queue.wake_retry_timeout_ns_ui,
            .attempts = Queue.wake_retry_attempts_ui,
        };
    };

    /// The budget a push gets: `ui` when the caller is the thread that
    /// drains this queue, `background` for every other caller. Pure, so
    /// the choice is read directly by its test rather than inferred from
    /// how long a push happened to take. It is chosen for the caller,
    /// by the caller's THREAD, never by the message: no caller has to
    /// know whether it is the app thread, and none can get it wrong.
    pub fn budgetFor(
        caller: std.Thread.Id,
        consumer: ?std.Thread.Id,
    ) Budget {
        if (consumer) |c| if (c == caller) return .ui;
        return .background;
    }

    rt_app: *apprt.App,
    mailbox: *Queue,

    /// Send a message to the surface. `.forever` takes ownership of
    /// `msg`: it is either queued or released.
    ///
    /// `.forever` does not park here. This queue is drained by `App.tick`
    /// alone and the apprt calls that from its wakeup handler -- on the
    /// embedded runtime that handler is the only caller there is -- so a
    /// producer waiting inside the queue is waiting for a drain its own
    /// wake has to start. It waits in windows instead and re-issues the
    /// wake after each one.
    ///
    /// The budget is `budgetFor`'s: the background pair, roughly a minute,
    /// for the search thread, the termio writer and the pty reader, where
    /// the cost of the wait is a stalled search or a stalled child; the UI
    /// pair when the CALLER is the thread that drains this queue. It can
    /// be: `Surface.writeVt` runs the VT parser on the embedder's calling
    /// thread, and the app thread is the one that calls it to restore a
    /// pane. That used to spend the whole background pair here, waiting
    /// on a queue only it could drain, and a window frozen for a minute
    /// per over-full feed was the result. The comment that every producer
    /// is a background thread was true of every caller but one.
    ///
    /// It is a budget and not an unbounded wait because a wedged consumer
    /// is not the same thing as a dead one. The app thread can be alive
    /// and itself blocked pushing to another full mailbox, and then a
    /// producer that never gives up is one half of a deadlock that only a
    /// kill recovers from. Giving up costs one message; `Message.deinit`
    /// is what makes that cost bounded rather than a leak.
    ///
    /// The re-issued wake has no test of its own. Under
    /// `-Dapp-runtime=none` -- the only runtime that compiles here --
    /// `apprt.none.App.wakeup` is an empty body, so a fixed and an
    /// unfixed push are observationally identical and reverting this
    /// produces no failure. The loop is tested in
    /// `BlockingQueue.pushWake`; the give-up path is tested below.
    ///
    /// `push` is the streaming policy: it fails fast while the queue is
    /// latched wedged. Use `pushRequired` for the rare message whose
    /// loss nothing re-derives.
    pub fn push(self: Mailbox, msg: Message, timeout: Queue.Timeout) Queue.Size {
        return switch (timeout) {
            .forever => self.pushAbortable(msg, null),
            .instant, .ns => instant: {
                const result = self.mailbox.push(global.io(), msg, timeout);
                // Wake up our app loop
                self.rt_app.wakeup();
                break :instant result;
            },
        };
    }

    /// The budget `pushAbortable` and `pushRequired` give a push made
    /// from the calling thread, right now: the pair `budgetFor` picks for
    /// that thread and this queue's drainer. A method reading this
    /// mailbox's own queue, so the choice the push makes is what the test
    /// reads, not a copy of it.
    pub fn budget(self: Mailbox) Budget {
        return budgetFor(
            std.Thread.getCurrentId(),
            self.mailbox.consumerThread(),
        );
    }

    /// `push(msg, .forever)` for a streaming producer that a teardown
    /// joins back.
    ///
    /// `abort` is that producer's teardown flag, with the same contract
    /// as `pushRequired`'s: checked before every attempt window, so a
    /// raised flag ends the wait within one window instead of the whole
    /// budget. The pty reader is the producer this exists for (#1189,
    /// #1266): on a close the UI thread's `Surface.deinit` joins the io
    /// thread, whose exit runs `Exec.threadExit`, which joins the reader;
    /// the UI thread is the only thing that drains this queue, so a
    /// reader parked here at close parks the window with it for the whole
    /// budget. A fresh shell's startup burst (titles, pwd, prompt marks)
    /// is enough to fill the queue while the UI thread is busy opening the
    /// next tab.
    pub fn pushAbortable(
        self: Mailbox,
        msg: Message,
        abort: ?*const std.atomic.Value(bool),
    ) Queue.Size {
        const pair = self.budget();

        return self.pushAbortableBounded(
            msg,
            pair.timeout_ns,
            pair.attempts,
            abort,
        );
    }

    /// `pushAbortable` with the budget as a parameter, so a test can make
    /// the wait short enough to observe. The selection above is the whole
    /// point of the function and is what a mutation should revert; this
    /// is the same push with that one decision taken out.
    fn pushAbortableBounded(
        self: Mailbox,
        msg: Message,
        timeout_ns: u64,
        max_attempts: usize,
        abort: ?*const std.atomic.Value(bool),
    ) Queue.Size {
        const result = self.pushBounded(
            msg,
            timeout_ns,
            max_attempts,
            // The search thread emits match batches per tick and the
            // pty reader emits per OSC, so this queue's producers do
            // arrive in streams. Spending the budget once per stall
            // rather than once per message is what keeps a wedged app
            // thread from stalling them for as long as it is wedged.
            .fail_fast,
            abort,
        );

        // Wake up our app loop
        self.rt_app.wakeup();

        return result;
    }

    /// Push a one-shot message that nothing re-derives if it is lost.
    ///
    /// The latch that `push` respects turns a *delayed* delivery into a
    /// *permanent* loss for this class of message: an app thread wedged
    /// past one budget and then recovering would still have delivered it
    /// on the next attempt, and `.fail_fast` throws that attempt away.
    /// `.persist` spends the full budget instead, which is what the queue
    /// did for every message before the latch existed.
    ///
    /// This is deliberately NOT the policy for `password_input`, the
    /// other one-shot on this queue: that one is re-derived by the
    /// termios poll every 200ms until the surface agrees, so a give-up
    /// there costs one poll rather than the state. `.child_exited` has no
    /// such poll -- `processExitCommon` runs once per surface lifetime --
    /// so the budget is the only thing standing between a wedge and a tab
    /// that never learns its child is gone.
    ///
    /// Where this stands against the merge base: better, not equal. On
    /// `218b8243db` this function's ancestor waited on the not-full
    /// condition with no timeout at all, and only a `pop` can signal
    /// that condition, so a producer facing an app thread that had
    /// stopped draining parked here forever. `.persist` **bounds** that
    /// hang at one background budget; it does not restore one.
    ///
    /// The cost, stated plainly, and it is worse on Windows than on
    /// POSIX. On POSIX the caller is `Exec.processExit`, an `xev.Process`
    /// wait callback on the termio writer thread, so a wedged app thread
    /// parks that thread for one background budget per child exit.
    ///
    /// On Windows -- which is what this fork ships -- the caller is
    /// `Exec.winProcessWaitThread`, a dedicated `WaitForSingleObject`
    /// thread, and at teardown the wait reaches the UI thread through two
    /// joins: `Surface.deinit` joins the io thread, and `Exec.threadExit`
    /// joins the wait thread. In that path the stall is **guaranteed, not
    /// conditional**: the app thread is inside `Surface.deinit`, so it is
    /// by construction not draining this mailbox, and no separate "wedged
    /// app thread" precondition is needed -- a full mailbox at close time
    /// is enough. Worse, that is the push `Exec.threadExit` itself calls
    /// harmless: `App.surfaceMessage` gates on `hasSurface` and the
    /// surface is being destroyed, so the budget is spent delivering a
    /// message guaranteed to be discarded.
    ///
    /// That path is closed by the `abort` parameter: `Exec.threadExit`
    /// latches its teardown flag with `.release` before it stops the
    /// subprocess, and hands the same flag here. A push that has not
    /// started skips outright; a push already inside its budget aborts
    /// at the next attempt window through the queue's own check, so the
    /// join chain above it is bounded by one window (250 ms) rather
    /// than this budget. The flag is written on the io thread and read
    /// on the wait thread, which is why it is an atomic with a stated
    /// ordering rather than an assignment, and why the abort lives in
    /// the queue's retry loop instead of only at this function's top: a
    /// check only at the top could narrow the window, never close it.
    ///
    /// It is bounded either way: past the budget the message is still
    /// given up and freed.
    ///
    /// The budget is `budgetFor`'s, for the same reason it is in
    /// `pushAbortable`: `.persist` says the message is never given up
    /// EARLY, not that a minute is the right length for the wait. Every
    /// caller today is a pty-side thread, so each gets the background
    /// pair as before; a caller on the consumer's own thread -- which an
    /// embedder reaching for "this must arrive" from its app thread
    /// would be -- gets the UI pair, because no wait of any length can
    /// deliver into a queue only that thread drains.
    pub fn pushRequired(
        self: Mailbox,
        msg: Message,
        abort: ?*const std.atomic.Value(bool),
    ) Queue.Size {
        const pair = self.budget();

        return self.pushRequiredBounded(
            msg,
            pair.timeout_ns,
            pair.attempts,
            abort,
        );
    }

    /// `pushRequired` with the budget as a parameter, so a test can make
    /// the wait short enough to observe. The wedge token is the whole
    /// point of the function and is what a mutation should revert.
    fn pushRequiredBounded(
        self: Mailbox,
        msg: Message,
        timeout_ns: u64,
        max_attempts: usize,
        abort: ?*const std.atomic.Value(bool),
    ) Queue.Size {
        const result = self.pushBounded(msg, timeout_ns, max_attempts, .persist, abort);

        // Wake up our app loop
        self.rt_app.wakeup();

        return result;
    }

    fn pushBounded(
        self: Mailbox,
        msg: Message,
        timeout_ns: u64,
        max_attempts: usize,
        wedge: Queue.Wedge,
        abort: ?*const std.atomic.Value(bool),
    ) Queue.Size {
        const size = self.mailbox.pushWake(
            global.io(),
            msg,
            self.rt_app,
            wakeApp,
            timeout_ns,
            max_attempts,
            wedge,
            abort,
        );
        if (size == 0) {
            // An aborted give-up is a teardown decision, not a consumer
            // fault, and does not even imply the queue was full. The
            // flag can rise between the last failed attempt and this
            // read either way, so the label is best-effort; the drop
            // itself was correct regardless.
            if (abort != null and abort.?.load(.acquire)) {
                log.debug("app mailbox push aborted at teardown, message dropped", .{});
            } else {
                log.warn("app mailbox full, message dropped", .{});
            }
            msg.deinit();
        }

        return size;
    }

    fn wakeApp(rt_app: *apprt.App) void {
        rt_app.wakeup();
    }
};

test "app mailbox push frees the message it has to give up" {
    const testing = std.testing;
    const build_config = @import("build_config.zig");

    // The only runtime whose `wakeup` ignores its receiver, which is what
    // lets this test hand it an undefined one.
    if (build_config.app_runtime != .none) return error.SkipZigTest;

    const alloc = testing.allocator;
    const io = global.io();

    const queue = try Mailbox.Queue.create(alloc);
    defer queue.destroy(alloc);

    var rt_app: apprt.App = undefined;
    const mailbox: Mailbox = .{ .rt_app = &rt_app, .mailbox = queue };

    // Fill the queue and never drain it. An app thread that is alive but
    // blocked on another full mailbox looks exactly like this from a
    // producer's side, and that is the state an unbounded wait here turns
    // into a deadlock.
    while (queue.push(io, .{ .quit = {} }, .{ .instant = {} }) > 0) {}

    // A pwd longer than the inline capacity is heap allocated, so
    // std.testing.allocator fails this test if the give-up path leaks it.
    const pwd = "/" ++ (@as([400]u8, @splat('d')));
    const req = try apprt.surface.Message.WriteReq.init(alloc, @as([]const u8, pwd));
    try testing.expect(req == .alloc);

    // A tiny budget so the test finishes; production uses the queue's
    // wake_retry_* defaults.
    const size = mailbox.pushBounded(.{ .surface_message = .{
        .surface = undefined,
        .message = .{ .pwd_change = req },
    } }, 1 * std.time.ns_per_ms, 3, .fail_fast, null);

    try testing.expectEqual(@as(Mailbox.Queue.Size, 0), size);
}

test "app mailbox pushRequired ignores a latch that push respects" {
    const testing = std.testing;
    const build_config = @import("build_config.zig");

    // The only runtime whose `wakeup` ignores its receiver, which is what
    // lets this test hand it an undefined one.
    if (build_config.app_runtime != .none) return error.SkipZigTest;

    const alloc = testing.allocator;
    const io = global.io();

    const queue = try Mailbox.Queue.create(alloc);
    defer queue.destroy(alloc);

    var rt_app: apprt.App = undefined;
    const mailbox: Mailbox = .{ .rt_app = &rt_app, .mailbox = queue };

    // A wedged app thread: full, and nothing drains it.
    while (queue.push(io, .{ .quit = {} }, .{ .instant = {} }) > 0) {}

    // Latch the queue the way a stream of search results would.
    const window_ns = 20 * std.time.ns_per_ms;
    try testing.expectEqual(@as(Mailbox.Queue.Size, 0), mailbox.pushBounded(
        .{ .quit = {} },
        window_ns,
        3,
        .fail_fast,
        null,
    ));
    try testing.expect(queue.wedged.load(.acquire));

    // `.child_exited` is the message this exists for: one shot, nothing
    // re-derives it. It must still spend its budget against the latch,
    // because an app thread that recovers inside that budget delivers it.
    // Measured rather than asserted on the token, so swapping `.persist`
    // for `.fail_fast` in `pushRequiredBounded` fails here: three 20ms
    // windows cannot complete in under 30ms, and a fail-fast give-up is
    // a single non-blocking attempt.
    const start = std.Io.Timestamp.now(io, .awake);
    try testing.expectEqual(@as(Mailbox.Queue.Size, 0), mailbox.pushRequiredBounded(
        .{ .surface_message = .{
            .surface = undefined,
            .message = .{ .child_exited = .{ .exit_code = 0, .runtime_ms = 0 } },
        } },
        window_ns,
        3,
        null,
    ));

    // One-directional: load on the build machine can only lengthen this,
    // never shorten it, so a busy host cannot make this flaky.
    try testing.expect(start.untilNow(io, .awake).toMilliseconds() >= 30);
}

test "app mailbox pushRequired gives up the moment teardown latches" {
    const testing = std.testing;
    const build_config = @import("build_config.zig");

    // The only runtime whose `wakeup` ignores its receiver, which is what
    // lets this test hand it an undefined one.
    if (build_config.app_runtime != .none) return error.SkipZigTest;

    const alloc = testing.allocator;
    const io = global.io();

    const queue = try Mailbox.Queue.create(alloc);
    defer queue.destroy(alloc);

    var rt_app: apprt.App = undefined;
    const mailbox: Mailbox = .{ .rt_app = &rt_app, .mailbox = queue };

    // The close-time shape: full, and the only thread that drains it is
    // the one parked inside teardown. The latch test above proved the
    // required push spends its whole budget here; this one proves the
    // teardown token ends that spend at the first check.
    while (queue.push(io, .{ .quit = {} }, .{ .instant = {} }) > 0) {}
    var teardown = std.atomic.Value(bool).init(true);

    try testing.expectEqual(@as(Mailbox.Queue.Size, 0), mailbox.pushRequired(
        .{ .surface_message = .{
            .surface = undefined,
            .message = .{ .child_exited = .{ .exit_code = 0, .runtime_ms = 0 } },
        } },
        &teardown,
    ));

    // An abort is a producer decision, not a consumer fault: the latch
    // that fail-fast streaming pushes respect must stay clear, so a
    // later healthy producer is not failed fast against a consumer that
    // was never wedged.
    try testing.expect(!queue.wedged.load(.acquire));

    // The give-up path still owns the message. A pwd longer than the
    // inline capacity is heap allocated, so testing.allocator fails this
    // test if the aborted drop skips the free. It goes through
    // `pushBounded` directly because `pwd_change` is a droppable message
    // and the required path asserts on those -- the assert lives in
    // `apprt.surface.Mailbox.pushRequired` (surface.zig), the wrapper
    // this test bypasses by driving `App.Mailbox` itself, not here.
    const pwd = "/" ++ (@as([400]u8, @splat('d')));
    const req = try apprt.surface.Message.WriteReq.init(alloc, @as([]const u8, pwd));
    try testing.expect(req == .alloc);
    try testing.expectEqual(@as(Mailbox.Queue.Size, 0), mailbox.pushBounded(
        .{ .surface_message = .{
            .surface = undefined,
            .message = .{ .pwd_change = req },
        } },
        1 * std.time.ns_per_ms,
        3,
        .fail_fast,
        &teardown,
    ));
}

test "app mailbox: the consumer's own thread gets the UI budget, anyone else the background one" {
    const testing = std.testing;
    const build_config = @import("build_config.zig");
    if (build_config.app_runtime != .none) return error.SkipZigTest;

    // The startup-hang shape: `Surface.writeVt` runs
    // the VT parser on the EMBEDDER's calling thread, and every escape
    // sequence it meets posts here. The only thread that drains this queue
    // is the embedder's app thread, which is that same thread. So a full
    // queue is waited on by the one thread that could empty it, and it
    // empties only once that call returns.
    //
    // The budget used to be chosen by a comment -- "every producer that
    // reaches this path is a background thread" -- and nothing checked
    // it. The drainer's own thread therefore spent the background pair, a
    // minute per over-full feed, which is the hang. The choice is a
    // function of ONE fact, so it is a pure function and this reads it.

    // WHICH PAIR, as a table. The caller is the consumer: the UI pair. Any
    // other thread, or a consumer not yet known: the background pair, so a
    // producer that is never the drainer is never cut short.
    const me = std.Thread.getCurrentId();
    const someone_else: std.Thread.Id = me +% 1;
    try testing.expectEqual(Mailbox.Budget.ui, Mailbox.budgetFor(me, me));
    try testing.expectEqual(Mailbox.Budget.background, Mailbox.budgetFor(someone_else, me));
    try testing.expectEqual(Mailbox.Budget.background, Mailbox.budgetFor(me, null));

    // The pairs ARE the queue's, not copies that can drift from them: the
    // UI pair is the one `pushWake` was written and tested with for a
    // producer that can be the UI thread.
    try testing.expectEqual(
        @as(u64, Mailbox.Queue.wake_retry_timeout_ns_ui),
        Mailbox.Budget.ui.timeout_ns,
    );
    try testing.expectEqual(
        @as(usize, Mailbox.Queue.wake_retry_attempts_ui),
        Mailbox.Budget.ui.attempts,
    );
    try testing.expectEqual(
        @as(u64, Mailbox.Queue.wake_retry_timeout_ns),
        Mailbox.Budget.background.timeout_ns,
    );
    try testing.expectEqual(
        @as(usize, Mailbox.Queue.wake_retry_attempts),
        Mailbox.Budget.background.attempts,
    );

    // AND IT IS USED. The streaming push, called by the drainer's own
    // thread against a queue nobody drains, spends the UI pair and not
    // the background one. The two totals are far apart: the UI pair is
    // 40 x 50 ms = 2 s, the background pair 240 x 250 ms = a minute. The
    // bound sits between them, derived from the constants so it follows
    // a retune of either pair, with room on both sides: a wait longer
    // than the background pair's first quarter cannot be the UI pair,
    // and the whole UI pair fits under it four times over.
    //
    // Measured against the real pairs, with no test-only scale factor,
    // so the constants are what is under test. One-directional: load
    // lengthens a wait and never shortens one, so a busy host can only
    // make this red.
    const alloc = testing.allocator;
    const io = global.io();

    const queue = try Mailbox.Queue.create(alloc);
    defer queue.destroy(alloc);

    var rt_app: apprt.App = undefined;
    const mailbox: Mailbox = .{ .rt_app = &rt_app, .mailbox = queue };
    queue.setConsumerThread(me);

    // Full, and this thread is the one that would have to drain it.
    while (queue.push(io, .{ .quit = {} }, .{ .instant = {} }) > 0) {}

    const start = std.Io.Timestamp.now(io, .awake);
    try testing.expectEqual(@as(Mailbox.Queue.Size, 0), mailbox.pushAbortable(
        .{ .surface_message = .{
            .surface = undefined,
            .message = .{ .child_exited = .{ .exit_code = 0, .runtime_ms = 0 } },
        } },
        null,
    ));
    const spent_ns = start.untilNow(io, .awake).toNanoseconds();
    const ui_total_ns = Mailbox.Queue.wake_retry_timeout_ns_ui *
        Mailbox.Queue.wake_retry_attempts_ui;
    const background_total_ns = Mailbox.Queue.wake_retry_timeout_ns *
        Mailbox.Queue.wake_retry_attempts;
    const bound_ns = background_total_ns / 4;
    // The bound is where this test says it is, or the arithmetic above
    // is measuring nothing.
    try testing.expect(ui_total_ns * 4 <= bound_ns);
    try testing.expect(spent_ns < bound_ns);

    // It gave up, which latches the wedge: that is the bound on the STALL,
    // not just on this push, because every later streaming push from this
    // thread now fails fast until a drain lands.
    try testing.expect(queue.wedged.load(.acquire));
}

test "app mailbox: pushRequired from the consumer's own thread spends the UI budget, not the background one" {
    const testing = std.testing;
    const build_config = @import("build_config.zig");
    if (build_config.app_runtime != .none) return error.SkipZigTest;

    // `pushRequired` is the "this message must not be lost" producer, and
    // the one an embedder reaches for from its own app thread for exactly
    // that reason. Its callers today are all pty-side threads, so picking
    // the budget the way `pushAbortable` used to -- the background pair,
    // because every caller was a background thread -- is correct for each
    // of them and wrong as soon as one is not. A full queue is only ever
    // drained by the consumer's thread, so when THAT thread is the caller
    // no wait of any length can deliver the message: a minute of frozen
    // window, and the message is lost at the end of it either way.
    //
    // The budget must come from the same choice `pushAbortable` makes. On
    // a `pushRequired` that hard-codes the background pair this is red on
    // the time assertion, after the whole minute.

    const alloc = testing.allocator;
    const io = global.io();

    const queue = try Mailbox.Queue.create(alloc);
    defer queue.destroy(alloc);

    var rt_app: apprt.App = undefined;
    const mailbox: Mailbox = .{ .rt_app = &rt_app, .mailbox = queue };

    // This thread is the drainer, and the queue is full and stays full.
    queue.setConsumerThread(std.Thread.getCurrentId());
    while (queue.push(io, .{ .quit = {} }, .{ .instant = {} }) > 0) {}

    const start = std.Io.Timestamp.now(io, .awake);
    const size = mailbox.pushRequired(.{ .surface_message = .{
        .surface = undefined,
        .message = .{ .child_exited = .{ .exit_code = 0, .runtime_ms = 0 } },
    } }, null);
    const spent_ns = start.untilNow(io, .awake).toNanoseconds();

    // `.persist` is untouched: it spent its whole budget against the
    // latch and gave the message up only at the end, never early.
    try testing.expectEqual(@as(Mailbox.Queue.Size, 0), size);
    try testing.expect(queue.wedged.load(.acquire));

    // ...and that budget was the UI pair's. Between the two totals, with
    // room on both sides: above the UI pair so a load spike is not a
    // failure, far below the background pair so the minute is.
    const ui_total_ns = Mailbox.Queue.wake_retry_timeout_ns_ui * Mailbox.Queue.wake_retry_attempts_ui;
    const bg_total_ns = Mailbox.Queue.wake_retry_timeout_ns * Mailbox.Queue.wake_retry_attempts;
    try testing.expect(spent_ns < bg_total_ns / 4);
    try testing.expect(spent_ns >= ui_total_ns / 2);
}

test "app mailbox: a producer that is not the consumer keeps the whole background budget" {
    const testing = std.testing;
    const build_config = @import("build_config.zig");
    if (build_config.app_runtime != .none) return error.SkipZigTest;

    // The other direction, and the one a fix for the hang can break: the
    // pty reader and the search thread are NOT the drainer. Cut their
    // wait short and they drop output they would have landed. The
    // background pair is a minute on purpose, so it cannot be observed by
    // waiting; what IS observed is the pair the push is handed, read off
    // the mailbox the push reads it from.
    const alloc = testing.allocator;

    const queue = try Mailbox.Queue.create(alloc);
    defer queue.destroy(alloc);

    var rt_app: apprt.App = undefined;
    const mailbox: Mailbox = .{ .rt_app = &rt_app, .mailbox = queue };

    // The consumer is some OTHER thread: this one never drains.
    queue.setConsumerThread(std.Thread.getCurrentId() +% 1);
    try testing.expectEqual(Mailbox.Budget.background, mailbox.budget());

    // And until the owner says who drains, every producer is a background
    // one. Nothing is cut short on a guess.
    const fresh = try Mailbox.Queue.create(alloc);
    defer fresh.destroy(alloc);
    const fresh_mailbox: Mailbox = .{ .rt_app = &rt_app, .mailbox = fresh };
    try testing.expectEqual(Mailbox.Budget.background, fresh_mailbox.budget());

    // The consumer's own thread, read the same way, for contrast: the
    // one case that picks the UI pair, and the one the first test times.
    queue.setConsumerThread(std.Thread.getCurrentId());
    try testing.expectEqual(Mailbox.Budget.ui, mailbox.budget());

    // What a non-drainer is owed: the pair is SPENT, every attempt, not
    // merely selected. The queue's `pushWake` is tested for that; this
    // pins that the mailbox hands it the whole pair and trims nothing.
    try testing.expectEqual(
        @as(usize, Mailbox.Queue.wake_retry_attempts),
        Mailbox.Budget.background.attempts,
    );
    try testing.expectEqual(
        @as(u64, Mailbox.Queue.wake_retry_timeout_ns),
        Mailbox.Budget.background.timeout_ns,
    );

    // ...and it is spent by the PRODUCER, not merely chosen by `budget()`.
    // Everything above reads the selector; a `pushRequired` that hard-codes
    // the UI pair for every caller leaves all of it green while cutting
    // the pty reader's and the search thread's wait from a minute to two
    // seconds. So watch what a push from THIS thread (the non-drainer)
    // spends: into a full queue nobody drains, with an abort that rises
    // well past the UI pair's total. A producer handed the UI pair has
    // given up by then; one handed the background pair is still trying,
    // and leaves only when told to.
    const io = global.io();
    const consumer = try Mailbox.Queue.create(alloc);
    defer consumer.destroy(alloc);
    const consumer_mailbox: Mailbox = .{ .rt_app = &rt_app, .mailbox = consumer };
    while (consumer.push(io, .{ .quit = {} }, .{ .instant = {} }) > 0) {}
    // The owner has said who drains, and it is not this thread.
    consumer.setConsumerThread(std.Thread.getCurrentId() +% 1);

    // The abort lands at three quarters of the background pair. An
    // earlier 6 s armer could not tell a pair cut to 6 s, 7.5 s or 12 s
    // from the full minute: the push left on the abort in every case,
    // with the same flag and the same clear latch (a 6 s cut exhausted
    // right at the armer, so even that one raced). With the armer here,
    // a pair cut short of it exhausts its budget first, stores the wedge
    // latch, and is red at `!wedged` below; a UI-pair push (2 s total)
    // has returned at ~2 s with the flag clear.
    const abort_after_ns: u64 = (Mailbox.Queue.wake_retry_timeout_ns *
        @as(u64, Mailbox.Queue.wake_retry_attempts)) * 3 / 4;
    var abort = std.atomic.Value(bool).init(false);
    const Armer = struct {
        flag: *std.atomic.Value(bool),
        after_ns: u64,

        fn run(self: *@This(), thread_io: std.Io) void {
            std.Io.sleep(thread_io, .fromNanoseconds(self.after_ns), .awake) catch {};
            self.flag.store(true, .release);
        }
    };
    var armer: Armer = .{ .flag = &abort, .after_ns = abort_after_ns };
    const abort_thread = try std.Thread.spawn(.{}, Armer.run, .{ &armer, io });
    defer abort_thread.join();

    const non_drainer_start = std.Io.Timestamp.now(io, .awake);
    const non_drainer_size = consumer_mailbox.pushRequired(.{ .surface_message = .{
        .surface = undefined,
        .message = .{ .child_exited = .{ .exit_code = 0, .runtime_ms = 0 } },
    } }, &abort);
    const non_drainer_spent_ns = non_drainer_start.untilNow(io, .awake).toNanoseconds();

    try testing.expectEqual(@as(Mailbox.Queue.Size, 0), non_drainer_size);

    // The push left because it was TOLD to, not because its budget ran
    // out: the abort flag is set at 6 s, so it is still clear when a
    // push gives up on its own. This is the ceiling a duration cannot
    // give: the floor below is met by any background pair of 4 s or more
    // (a minute cut to 12 s, 6 s or 5 s all passed on the floor alone),
    // while the flag is raised by the armer and by nothing else. A cut
    // pair of 5 s returns at 5 s with the flag clear, and this is red.
    try testing.expect(abort.load(.acquire));
    // ...and the latch proves the same thing without a clock: it is
    // stored ONLY on the budget-exhausted path, never on the abort path.
    // So a pair cut to anything below the armer (three quarters of the
    // pair) runs out first, stores the latch, and is red here; a push
    // that ignores the abort and spends its whole pair is red too. What
    // is NOT caught: a cut in the last quarter of the pair (a 50 s pair
    // aborts at 45 s like the 60 s one). The one flake direction is the
    // armer's own clock: a stall of it past the pair lets the push run
    // out first, and `abort.load` above turns red for it.
    try testing.expect(!consumer.wedged.load(.acquire));

    // Still waiting when the abort came. A producer handed the UI pair
    // returned at about 2 s with the flag clear (caught above); the floor
    // keeps the armer honest. Load can only make the push wait LONGER,
    // so the bound holds in the direction that matters.
    const ui_total_ns = Mailbox.Queue.wake_retry_timeout_ns_ui * Mailbox.Queue.wake_retry_attempts_ui;
    try testing.expect(non_drainer_spent_ns >= abort_after_ns - ui_total_ns);
}

test "app mailbox: pushAbortable from a producer that is not the consumer keeps the whole background budget" {
    const testing = std.testing;
    const build_config = @import("build_config.zig");
    if (build_config.app_runtime != .none) return error.SkipZigTest;

    // The abortable push, from the pty reader's side of the queue. The
    // `pushRequired` test above covers the search thread's and the OSC
    // replies'; this one covers the reader's, because the two pushes
    // select their pair separately and a fix that hard-wires ONE of them
    // to the UI pair leaves the other test green while cutting the
    // reader's wait from a minute to two seconds (plant b7 did exactly
    // that and passed 91/91). Same shape: a full queue nobody drains, a
    // non-drainer pushing, an abort that rises at 6 s, well past the UI
    // pair's two seconds and inside the background pair's minute.
    const alloc = testing.allocator;
    const io = global.io();

    const queue = try Mailbox.Queue.create(alloc);
    defer queue.destroy(alloc);

    var rt_app: apprt.App = undefined;
    const mailbox: Mailbox = .{ .rt_app = &rt_app, .mailbox = queue };
    while (queue.push(io, .{ .quit = {} }, .{ .instant = {} }) > 0) {}
    // The owner has said who drains, and it is not this thread.
    queue.setConsumerThread(std.Thread.getCurrentId() +% 1);
    try testing.expectEqual(Mailbox.Budget.background, mailbox.budget());

    // Three quarters of the background pair, as the pushRequired test
    // above: a 6 s armer could not tell a cut pair (6 s, 7.5 s, 12 s)
    // from the full minute.
    const abort_after_ns: u64 = (Mailbox.Queue.wake_retry_timeout_ns *
        @as(u64, Mailbox.Queue.wake_retry_attempts)) * 3 / 4;
    var abort = std.atomic.Value(bool).init(false);
    const Armer = struct {
        flag: *std.atomic.Value(bool),
        after_ns: u64,

        fn run(self: *@This(), thread_io: std.Io) void {
            std.Io.sleep(thread_io, .fromNanoseconds(self.after_ns), .awake) catch {};
            self.flag.store(true, .release);
        }
    };
    var armer: Armer = .{ .flag = &abort, .after_ns = abort_after_ns };
    const abort_thread = try std.Thread.spawn(.{}, Armer.run, .{ &armer, io });
    defer abort_thread.join();

    const size = mailbox.pushAbortable(.{ .surface_message = .{
        .surface = undefined,
        .message = .{ .child_exited = .{ .exit_code = 0, .runtime_ms = 0 } },
    } }, &abort);

    try testing.expectEqual(@as(Mailbox.Queue.Size, 0), size);
    // Left because it was told to, not because a cut budget ran out: a
    // push handed the UI pair gives up at about 2 s with the flag clear.
    try testing.expect(abort.load(.acquire));
    // And the budget-exhausted latch is clear: a cut pair below the
    // armer runs out first, stores it, and is red here; a push that
    // ignores the abort is red here too. A cut in the last quarter of the
    // pair is not caught (it aborts at the armer like the full pair).
    try testing.expect(!queue.wedged.load(.acquire));
}

test "app mailbox: init tells the mailbox which thread drains it" {
    const build_config = @import("build_config.zig");
    if (build_config.app_runtime != .none) return error.SkipZigTest;

    // Behavioural, on the real `App`: `init` takes one allocator and needs
    // no config and no runtime, so this drives it exactly as an embedder
    // does and reads back what it recorded. A source pin sat here before
    // and was blind to a commented-out line; this goes red when the
    // wire-up is deleted, because the queue then stays at "not set".
    var app: App = undefined;
    try app.init(std.testing.allocator);

    const consumer = app.mailbox.consumerThread() orelse {
        @panic("App.init left the mailbox with no consumer thread");
    };
    try std.testing.expectEqual(std.Thread.getCurrentId(), consumer);
    // ...and the selector, reading the queue the wire-up wrote, hands
    // this thread the UI pair. `budget()` is the wrapper's, so wrap the
    // app's OWN queue; the rt_app is never touched by a budget read.
    var rt_app: apprt.App = undefined;
    const mailbox: Mailbox = .{ .rt_app = &rt_app, .mailbox = &app.mailbox };
    try std.testing.expectEqual(Mailbox.Budget.ui, mailbox.budget());

    // `App.deinit` needs the apprt, so release what `init` allocated the
    // way its own errdefer does.
    app.font_grid_set.deinit();
}

// Wasm API.
pub const Wasm = if (!builtin.target.isWasm()) struct {} else struct {
    const wasm = @import("os/wasm.zig");
    const alloc = wasm.alloc;

    // export fn app_new(config: *Config) ?*App {
    //     return app_new_(config) catch |err| { log.err("error initializing app err={}", .{err});
    //         return null;
    //     };
    // }
    //
    // fn app_new_(config: *Config) !*App {
    //     const app = try App.create(alloc, config);
    //     errdefer app.destroy();
    //
    //     const result = try alloc.create(App);
    //     result.* = app;
    //     return result;
    // }
    //
    // export fn app_free(ptr: ?*App) void {
    //     if (ptr) |v| {
    //         v.destroy();
    //         alloc.destroy(v);
    //     }
    // }
};

test "a surface message for a surface that is gone is released" {
    // A pane can close while a message it was sent sits in the mailbox.
    // Some messages own memory, and the testing allocator fails this test
    // if dropping one for a gone surface leaks it.
    const testing = std.testing;
    const terminal = @import("terminal/main.zig");
    const alloc = testing.allocator;

    var p: terminal.osc.Parser = .init(alloc);
    defer p.deinit();
    p.nextSlice("7501;state=working");
    const report = p.end('\x1b').?.program_status.report;
    const owned = try apprt.action.ProgramStatus.Owned.create(alloc, report);

    const Never = struct {
        fn handleMessage(_: @This(), _: apprt.surface.Message) !void {
            return error.Delivered;
        }
    };
    try deliverSurfaceMessage(false, Never{}, .{ .program_status = .{ .report = owned } });
}

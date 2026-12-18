//! Exec implements the logic for starting and stopping a subprocess with a
//! pty as well as spinning up the necessary read thread to read from the
//! pty and forward it to the Termio instance.
const Exec = @This();

const std = @import("std");
const builtin = @import("builtin");
const assert = @import("../quirks.zig").inlineAssert;
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const posix = std.posix;
const global = @import("../global.zig");
const xev = global.xev;
const apprt = @import("../apprt.zig");
const build_config = @import("../build_config.zig");
const configpkg = @import("../config.zig");
const crash = @import("../crash/main.zig");
const fastmem = @import("../fastmem.zig");
const internal_os = @import("../os/main.zig");
const renderer = @import("../renderer.zig");
const shell_integration = @import("shell_integration.zig");
const wsl_shell_integration = @import("wsl_shell_integration.zig");
const conpty_handshake = @import("conpty_handshake.zig");
const windows_command = @import("windows_command.zig");
const terminfo_env = @import("terminfo_env.zig");
const terminal = @import("../terminal/main.zig");
const termio = @import("../termio.zig");
const Command = @import("../Command.zig");
const ptypkg = @import("../pty.zig");
const Pty = ptypkg.Pty;
const EnvMap = std.process.Environ.Map;
const PasswdEntry = internal_os.passwd.Entry;
const windows = internal_os.windows;
const ProcessInfo = @import("../pty.zig").ProcessInfo;
const compat_fd = @import("../lib/compat/fd.zig");

const log = std.log.scoped(.io_exec);
const log_validate = std.log.scoped(.validate_transport);

/// The termios poll rate in milliseconds.
const TERMIOS_POLL_MS = 200;

/// If we build with flatpak support then we have to keep track of
/// a potential execution on the host.
const FlatpakHostCommand = if (!build_config.flatpak) struct {
    pub const Completion = struct {};
} else internal_os.FlatpakHostCommand;

/// The subprocess state for our exec backend.
subprocess: Subprocess,

/// The shutdown handshake with the Windows reader thread. The reader is
/// handed a pointer to this before the thread data exists, so it lives
/// here rather than on the thread data. Unused on POSIX, where the quit
/// pipe is part of the reader's poll set.
read_quit: if (builtin.target.os.tag == .windows) ReadThread.Quit else void =
    if (builtin.target.os.tag == .windows) .{} else {},

/// Initialize the exec state. This will NOT start it, this only sets
/// up the internal state necessary to start it later.
pub fn init(
    alloc: Allocator,
    cfg: Config,
) !Exec {
    var subprocess = try Subprocess.init(alloc, cfg);
    errdefer subprocess.deinit();

    return .{ .subprocess = subprocess };
}

pub fn deinit(self: *Exec) void {
    self.subprocess.deinit();
}

/// Call to initialize the terminal state as necessary for this backend.
/// This is called before any termio begins. This should not be called
/// after termio begins because it may put the internal terminal state
/// into a bad state.
pub fn initTerminal(self: *Exec, term: *terminal.Terminal) void {
    // If we have an initial pwd requested by the subprocess, then we
    // set that on the terminal now. This allows rapidly initializing
    // new surfaces to use the proper pwd.
    if (self.subprocess.cwd) |cwd| term.setPwd(cwd) catch |err| {
        log.warn("error setting initial pwd err={}", .{err});
    };

    // Setup our initial grid/screen size from the terminal. This
    // can't fail because the pty should not exist at this point.
    self.resize(.{
        .columns = term.cols,
        .rows = term.rows,
    }, .{
        .width = term.width_px,
        .height = term.height_px,
    }) catch unreachable;
}

pub fn threadEnter(
    self: *Exec,
    alloc: Allocator,
    io: *termio.Termio,
    td: *termio.Termio.ThreadData,
) !void {
    // Start our subprocess
    const pty_fds = self.subprocess.start(alloc) catch |err| {
        // If we specifically got this error then we are in the forked
        // process and our child failed to execute. If we DIDN'T
        // get this specific error then we're in the parent and
        // we need to bubble it up.
        if (err != error.ExecFailedInChild) return err;

        // We're in the child. Nothing more we can do but abnormal exit.
        // The Command will output some additional information.
        std.process.exit(1);
    };
    errdefer self.subprocess.stop();

    // Watcher to detect subprocess exit.
    //
    // On Windows we never use xev.Process because under ConPTY the child
    // process is already assigned to ConPTY's internal job object before we
    // get here. xev.Process.init calls CreateJobObject + AssignProcessToJobObject
    // which silently no-ops (the process cannot be moved to a new job), so the
    // IOCP completion never fires and processExitCommon is never called. We
    // replace the whole mechanism with a dedicated WaitForSingleObject thread
    // (see winProcessWaitThread below) that works regardless of job assignment.
    var process: ?xev.Process = if (comptime builtin.target.os.tag == .windows)
        null
    else if (self.subprocess.process) |v| switch (v) {
        .fork_exec => |cmd| try xev.Process.init(
            cmd.pid orelse return error.ProcessNoPid,
        ),

        // If we're executing via Flatpak then we can't do
        // traditional process watching (its implemented
        // as a special case in os/flatpak.zig) since the
        // command is on the host.
        .flatpak => null,
    } else return error.ProcessNotStarted;
    errdefer if (process) |*p| p.deinit();

    // On Windows, get a duplicated process handle for the wait thread.
    // We duplicate so that the wait thread owns its copy and can close it
    // independently of the Command's handle.
    const win_proc_handle: if (builtin.target.os.tag == .windows) windows.HANDLE else void =
        if (comptime builtin.target.os.tag == .windows) blk: {
            const cmd = switch (self.subprocess.process orelse return error.ProcessNotStarted) {
                .fork_exec => |c| c,
                .flatpak => unreachable, // Flatpak is Linux-only
            };
            const src = cmd.pid orelse return error.ProcessNoPid;
            var dup: windows.HANDLE = undefined;
            const self_proc = windows.GetCurrentProcess();
            if (windows.exp.kernel32.DuplicateHandle(
                self_proc,
                src,
                self_proc,
                &dup,
                0,
                windows.FALSE,
                windows.DUPLICATE_SAME_ACCESS,
            ) == .FALSE) {
                return windows.unexpectedError(windows.GetLastError());
            }
            break :blk dup;
        } else {};

    // The duplicate is ours until the wait-thread context takes it; every
    // failure before that ownership transfer must close it.
    var win_proc_handle_owned = comptime builtin.target.os.tag == .windows;
    errdefer if (win_proc_handle_owned) {
        if (comptime builtin.target.os.tag == .windows) {
            windows.CloseHandle(win_proc_handle);
        }
    };

    // Track our process start time for abnormal exits
    const process_start: std.Io.Timestamp = .now(global.io(), .awake);

    // Create our pipe that we'll use to kill our read thread.
    // pipe[0] is the read end, pipe[1] is the write end.
    const pipe = try internal_os.pipe();

    // The read end goes to the read thread, which closes it itself, so we
    // only clean it up while we are still the ones holding it.
    var own_read_end = true;
    errdefer if (own_read_end) internal_os.closePipeEnd(pipe[0]);
    errdefer internal_os.closePipeEnd(pipe[1]);

    // Setup our stream so that we can write.
    var stream = xev.Stream.initFd(pty_fds.write);
    errdefer stream.deinit();

    // Start our timer to read termios state changes. This is used
    // to detect things such as when password input is being done
    // so we can render the terminal in a different way.
    var termios_timer = try xev.Timer.init();
    errdefer termios_timer.deinit();

    // The write accounting outlives a backend run: it lives on the
    // Termio, not on this thread data, and a run that ends with writes
    // still queued never sees their completions. Start every run from
    // zero so leftovers can't hold us at the cap forever. This has to
    // happen before the read thread exists, because the reader is what
    // observes the cap and would otherwise refuse replies against a
    // previous run's backlog.
    io.write_limit.reset();

    // Start our read thread
    if (comptime builtin.target.os.tag == .windows) self.read_quit = .{};
    const read_thread = if (comptime builtin.target.os.tag == .windows)
        try std.Thread.spawn(
            .{},
            ReadThread.threadMainWindows,
            .{ pty_fds.read, pty_fds.write, io, pipe[0], &self.read_quit },
        )
    else
        try std.Thread.spawn(
            .{},
            ReadThread.threadMainPosix,
            .{ pty_fds.read, io, pipe[0] },
        );
    read_thread.setName(global.io(), "io-reader") catch {};
    own_read_end = false;

    // From here on the reader holds &self.read_quit and the Termio, so a
    // later failure has to bring it down before either goes away. This
    // wakes the reader the same way threadExit does, so it cannot block
    // on a read that nothing will interrupt.
    errdefer {
        self.stopReadThread(
            pipe[1],
            pty_fds.read,
            &io.terminal_stream.handler.teardown,
        );
        read_thread.join();
    }

    // Setup our threadata backend state to be our own
    td.backend = .{ .exec = .{
        .start = process_start,
        .write_stream = stream,
        .write_limit = &io.write_limit,
        .process = process,
        .read_thread = read_thread,
        .read_thread_pipe = pipe[1],
        .read_thread_fd = pty_fds.read,
        .read_teardown = &io.terminal_stream.handler.teardown,
        .termios_timer = termios_timer,
    } };

    // The backend is installed in the thread data from here on. A later
    // failure must leave `.none`: the errdefers above already own the
    // stream, timer, process and read thread, so `Termio.threadEnter`'s
    // `errdefer data.deinit` must not deinit this half-built copy (it would
    // double free those). LIFO order makes this run before them.
    errdefer td.backend = .{ .none = {} };

    // On Windows, spawn a dedicated thread that blocks on WaitForSingleObject
    // for the child process. This replaces the xev.Process watcher which does
    // not work under ConPTY because the child is already in ConPTY's job object
    // before we can assign it to our own.
    if (comptime builtin.target.os.tag == .windows) {
        const ctx = try io.alloc.create(WinProcessWaitCtx);
        ctx.* = .{ .handle = win_proc_handle, .td = td };
        // On error: close the dup handle and free ctx. The thread takes
        // ownership of both once it starts.
        errdefer {
            windows.CloseHandle(ctx.handle);
            io.alloc.destroy(ctx);
        }
        win_proc_handle_owned = false;
        const wt = try std.Thread.spawn(.{}, winProcessWaitThread, .{ io.alloc, ctx });
        wt.setName(global.io(), "proc-wait") catch {};
        td.backend.exec.process_wait_thread = wt;
    }

    // Start our process watcher. If we have an xev.Process use it.
    if (process) |*p| p.wait(
        td.loop,
        &td.backend.exec.process_wait_c,
        termio.Termio.ThreadData,
        td,
        processExit,
    ) else if (comptime build_config.flatpak) flatpak: {
        switch (self.subprocess.process orelse break :flatpak) {
            // If we're in flatpak and we have a flatpak command
            // then we can run the special flatpak logic for watching.
            .flatpak => |*c| c.waitXev(
                td.loop,
                &td.backend.exec.flatpak_wait_c,
                termio.Termio.ThreadData,
                td,
                flatpakExit,
            ),

            .fork_exec => {},
        }
    }

    // Start our termios timer. We don't support this on Windows.
    // Fundamentally, we could support this on Windows so we're just
    // waiting for someone to implement it.
    if (comptime builtin.target.os.tag != .windows) {
        termios_timer.run(
            td.loop,
            &td.backend.exec.termios_timer_c,
            TERMIOS_POLL_MS,
            termio.Termio.ThreadData,
            td,
            termiosTimer,
        );
    }
}

/// Ask the read thread to stop and wake it up so it can notice.
///
/// Both threadExit and the error path in threadEnter have to do this
/// before they join, so it lives in one place: a reader left running
/// holds a pointer into this Exec and into the Termio that owns it.
///
/// This never waits for the reader to exit, only for it to be wakeable.
/// The caller joins.
///
/// `read_teardown` is the reader's own abort token (#1266), latched here
/// first so that every path that joins the reader latches it: a reader
/// parked on a full app mailbox then gives up within one attempt window
/// instead of its whole budget, which the joining thread -- the UI
/// thread, on a real close -- would otherwise wait out with it.
fn stopReadThread(
    self: *Exec,
    quit_pipe: posix.fd_t,
    read_fd: posix.fd_t,
    read_teardown: *std.atomic.Value(bool),
) void {
    read_teardown.store(true, .release);

    // Windows cannot poll the pty handle and this pipe together, so the
    // reader there watches the quit flag below instead and never reads
    // the pipe. A write would wake nobody.
    if (comptime builtin.target.os.tag != .windows) {
        switch (internal_os.writePipeEnd(quit_pipe, "x")) {
            .ok => {},

            // A broken pipe means our read thread is closed already,
            // which is completely fine since that is what we were
            // trying to achieve.
            .broken_pipe => {},

            .failed => log.warn(
                "error writing to read thread quit pipe",
                .{},
            ),
        }
    }

    if (comptime builtin.target.os.tag == .windows) {
        // Ask the reader to stop, then interrupt its blocking read.
        //
        // CancelIoEx only cancels a read that is already pending. If the
        // reader is inside processOutput when we call it there is nothing
        // to cancel, and the read it issues next blocks until a writer
        // goes away, which cannot happen before the caller's join: the
        // pseudoconsole that owns the write end is closed after it. So
        // keep interrupting until the reader acknowledges.
        self.read_quit.request();

        var cancel: ReadThread.WindowsCancel = .{
            .fd = read_fd,
            .quit = &self.read_quit,
        };
        if (!ReadThread.cancelUntilAcked(
            &cancel,
            ReadThread.cancel_max_attempts,
        )) log.warn("read thread did not acknowledge the quit request", .{});
    }
}

pub fn threadExit(self: *Exec, td: *termio.Termio.ThreadData) void {
    assert(td.backend == .exec);
    const exec = &td.backend.exec;

    // Latch teardown before anything that can wake the wait thread into
    // its child-exit push. subprocess.stop() below kills the child, which
    // is exactly what wakes winProcessWaitThread, so the store has to be
    // first: it is what lets that push skip itself (processExitCommon
    // checks this flag) instead of spending its delivery budget against
    // an app mailbox that the UI thread -- which is parked in this very
    // join -- is by construction not draining. See processExitCommon.
    exec.teardown.store(true, .release);

    if (exec.exited) self.subprocess.externalExit();
    self.subprocess.stop();

    // Quit our read thread after exiting the subprocess so that
    // we don't get stuck waiting for data to stop flowing if it is
    // a particularly noisy process.
    self.stopReadThread(
        exec.read_thread_pipe,
        exec.read_thread_fd,
        exec.read_teardown,
    );

    exec.read_thread.join();

    // Join the Windows process-exit watcher thread. If the child already
    // exited naturally, winProcessWaitThread has already called
    // processExitCommon and returned; the teardown flag above was raised
    // too late to stop that push, but it aborted it between attempt
    // windows, which is what bounds this join. If we killed the child via
    // subprocess.stop() above, processExitCommon sees the flag and skips
    // the push outright. On the real-close path the surface is already
    // gone from the app's list (App.deleteSurface ran before
    // Surface.deinit reached this join), so the notice would have been
    // discarded on arrival anyway; see processExitCommon for the other
    // teardown shapes and what the skip costs on each.
    if (comptime builtin.target.os.tag == .windows) {
        if (exec.process_wait_thread) |wt| wt.join();
    }
}

pub fn focusGained(
    self: *Exec,
    td: *termio.Termio.ThreadData,
    focused: bool,
) !void {
    _ = self;

    assert(td.backend == .exec);
    const execdata = &td.backend.exec;

    // Windows has no termios, so there is nothing to poll.
    if (comptime builtin.target.os.tag == .windows) return;

    if (!focused) {
        // Flag the timer to end on the next iteration. This is
        // a lot cheaper than doing full timer cancellation.
        execdata.termios_timer_running = false;
    } else {
        // Always set this to true. There is a race condition if we lose
        // focus and regain focus before the termios timer ticks where
        // if we don't set this unconditionally the timer will end on
        // the next iteration.
        execdata.termios_timer_running = true;

        // If we're focused, we want to start our termios timer. We
        // only do this if it isn't already running. We use the termios
        // callback because that'll trigger an immediate state check AND
        // start the timer.
        // Skip on Windows where termios polling is not yet implemented.
        if (comptime builtin.target.os.tag != .windows) {
            if (execdata.termios_timer_c.state() != .active) {
                _ = termiosTimer(td, undefined, undefined, {});
            }
        }
    }
}

pub fn resize(
    self: *Exec,
    grid_size: renderer.GridSize,
    screen_size: renderer.ScreenSize,
) !void {
    return try self.subprocess.resize(grid_size, screen_size);
}

fn processExitCommon(td: *termio.Termio.ThreadData, exit_code: u32) void {
    assert(td.backend == .exec);
    const execdata = &td.backend.exec;
    // Non-atomic write is intentional and matches the POSIX xev-callback-thread
    // pattern. Single-byte writes are architecturally atomic on x86/ARM and the
    // read in queueWrite tolerates a stale value for one cycle.
    execdata.exited = true;

    // Determine how long the process was running for.
    const runtime_ms: u64 = @max(
        0,
        execdata.start.untilNow(global.io(), .awake).toMilliseconds(),
    );
    log.debug("child process exited status={} runtime={}ms", .{ exit_code, runtime_ms });

    // We always notify the surface immediately that the child has
    // exited and some metadata about the exit.
    //
    // `pushRequired`, not `push`: this runs once per surface lifetime and
    // nothing re-derives it, so a drop is permanent and user-visible.
    // `Surface.childExited` is what sets `self.child_exited`, and without
    // it `close-on-exit` never fires, the exit overlay never appears, and
    // the close confirmation keeps asking about a process that is already
    // gone -- for the life of the surface. The streaming producers on this
    // queue (search results, the stream handler's OSC replies) fail fast
    // against a wedged app thread precisely so that this one can afford to
    // spend its budget.
    //
    // Collapsing this back to `push` type-checks and fails no test --
    // this file is in no test graph, and both spellings pass the exe
    // build -- so `apprt.surface.Message.dropAllowed` classifies
    // `.child_exited` as undroppable and `push` asserts on it. After a
    // rebase that collapses this line, the first child exit panics in a
    // Debug build rather than losing the notice quietly.
    //
    // Unless teardown has latched. `execdata.teardown` is set by
    // `threadExit` before it stops the subprocess, and on this platform
    // this function's caller is a thread that teardown joins out of
    // existence: `winProcessWaitThread` is joined by `threadExit`, which
    // the UI thread reaches through `Surface.deinit`'s io-thread join.
    // Against a full app mailbox the push below would spend its whole
    // delivery budget on the UI thread itself (#1064).
    //
    // The two shapes:
    //
    //   * Killed by the close itself: teardown latched before the kill,
    //     so the load below skips the push outright. Zero added stall.
    //   * Natural exit racing the close: the push is already inside its
    //     budget when the flag rises, and the same flag handed to
    //     `pushRequired` as its abort token ends it at the next attempt
    //     window -- one 250 ms window, not the 60 s budget.
    //
    // What the skip loses, by teardown shape. On a real close: nothing.
    // `App.deleteSurface` removed the surface from the app list before
    // `Surface.deinit` started joining, so `App.surfaceMessage`'s
    // `hasSurface` gate would have discarded the notice on arrival. On
    // the embedded init-failure path: nothing either -- the errdefers
    // run core deinit while the surface is still listed, but the only
    // app-mailbox consumer is the very thread sitting in that join, so
    // the notice cannot be consumed before deleteSurface discards it.
    // The exception is `Termio.threadEnter`'s errdefer (io startup
    // failure on a live surface, e.g. a failed wait-thread spawn or
    // input queueing): there threadExit runs on the io thread while the
    // surface is alive and the app thread keeps draining, so the notice
    // WAS deliverable and this skip drops it. The cost is confined to a
    // pane already telling the user it is non-functional: without the
    // notice its close confirmation may ask once about a child this
    // teardown itself killed, and `close-on-clean-exit` will not
    // auto-close it. That trade unblocks every real close, which is the
    // point. The POSIX drain-run edge (`Thread.zig`'s abnormal-exit
    // loop after the errdefer threadExit) has the same live-but-broken
    // shape and the same cost.
    if (execdata.teardown.load(.acquire)) {
        log.debug("child exited during teardown, skipping child_exited notice", .{});
        return;
    }

    _ = td.surface_mailbox.pushRequired(
        .{
            .child_exited = .{
                .exit_code = exit_code,
                .runtime_ms = runtime_ms,
            },
        },
        &execdata.teardown,
    );
}

fn processExit(
    td_: ?*termio.Termio.ThreadData,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Process.WaitError!u32,
) xev.CallbackAction {
    const exit_code = r catch unreachable;
    processExitCommon(td_.?, exit_code);
    return .disarm;
}

fn flatpakExit(
    td_: ?*termio.Termio.ThreadData,
    _: *xev.Loop,
    _: *FlatpakHostCommand.Completion,
    r: FlatpakHostCommand.WaitError!u8,
) void {
    const exit_code = r catch unreachable;
    processExitCommon(td_.?, exit_code);
}

fn termiosTimer(
    td_: ?*termio.Termio.ThreadData,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Timer.RunError!void,
) xev.CallbackAction {
    // log.debug("termios timer fired", .{});

    // This should never happen because we guard starting our
    // timer on windows but we want this assertion to fire if
    // we ever do start the timer on windows.
    // TODO: support on windows
    if (comptime builtin.target.os.tag == .windows) {
        @panic("termios timer not implemented on Windows");
    }

    _ = r catch |err| switch (err) {
        // This is sent when our timer is canceled. That's fine.
        error.Canceled => return .disarm,

        else => {
            log.warn("error in termios timer callback err={}", .{err});
            @panic("crash in termios timer callback");
        },
    };

    const td = td_.?;
    assert(td.backend == .exec);
    const exec = &td.backend.exec;

    // This is kind of hacky but we rebuild a Pty struct to get the
    // termios data.
    const mode: ptypkg.TerminalMode = (Pty{
        .master = exec.read_thread_fd,
        .slave = undefined,
    }).getMode() catch |err| err: {
        log.warn("error getting termios mode err={}", .{err});

        // If we have an error we return the default mode values
        // which are the likely values.
        break :err .{};
    };

    // If the mode changed, then we process it.
    if (!std.meta.eql(mode, exec.termios_mode)) mode_change: {
        log.debug("termios change mode={}", .{mode});

        // We assume we're in some sort of password input if we're
        // in canonical mode and not echoing. This is a heuristic.
        const password_input = mode.canonical and !mode.echo;

        // If our password input state changed on the terminal then
        // we notify the surface.
        {
            td.renderer_state.mutex.lockUncancelable(global.io());
            defer td.renderer_state.mutex.unlock(global.io());
            // The poll timer runs regardless of dormancy, and reading
            // the torn-down terminal's flags would mismatch every tick
            // (poison in Debug, stale in Release) and spam the surface
            // with phantom mode changes for the whole dormancy.
            if (td.renderer_state.dormant.load(.acquire)) {
                break :mode_change;
            }
            const t = td.renderer_state.terminal;
            if (t.flags.password_input == password_input) {
                exec.termios_mode = mode;
                break :mode_change;
            }
        }

        // Notify the surface that we're in password input. The balanced
        // true/false state of this is critical to apprt behavior: on
        // macOS the `false` turns `EnableSecureEventInput` back off, a
        // mode with effects outside this process, and `passwordInput`'s
        // own `if (old == v) return` means a later duplicate re-arms
        // nothing. A dropped `false` therefore sticks the surface in
        // secure input for as long as it lives.
        //
        // We do not block to prevent that, because a producer that waits
        // without a limit on a wedged app thread does not deliver the
        // message either. We commit the observed mode only once the
        // message is actually queued: a give-up leaves `termios_mode`
        // where it was, so the next poll (TERMIOS_POLL_MS) sees the same
        // change again and re-sends. The guard above reads the terminal
        // flag the consumer itself sets, so the retry stops exactly when
        // the surface has caught up -- and if the mode has flipped back
        // by then, the guard commits without a send. The state is
        // balanced by re-deriving the *undelivered change* rather than by
        // never dropping it, which also recovers from a wedge that
        // outlasts any budget we could have picked.
        //
        // Be precise about the scope of that, because it is narrower than
        // "re-derived every poll": the re-derivation only runs while
        // `mode != exec.termios_mode`. Nothing polls the terminal flag
        // itself, so a path that clears `t.flags.password_input` behind
        // our back leaves the apprt armed with no send to correct it.
        // `Terminal.fullReset` is exactly such a path -- it assigns
        // `self.flags = .{ .visible = visible }` -- so RIS after a
        // delivered `true` desyncs the apprt for the surface's life. That
        // hole is pre-existing (the merge base committed `termios_mode`
        // unconditionally and had the same gap) and is not fixed here;
        // closing it means the reset path telling the surface, which is
        // not this function's to do.
        if (td.surface_mailbox.push(.{
            .password_input = password_input,
        }, .{ .forever = {} }) > 0) {
            exec.termios_mode = mode;
        } else {
            log.warn(
                "password input notification dropped, retrying next poll",
                .{},
            );
        }
    }

    // Repeat the timer
    if (exec.termios_timer_running) {
        exec.termios_timer.run(
            td.loop,
            &exec.termios_timer_c,
            TERMIOS_POLL_MS,
            termio.Termio.ThreadData,
            td,
            termiosTimer,
        );
    }

    return .disarm;
}

pub fn queueWrite(
    self: *Exec,
    alloc: Allocator,
    td: *termio.Termio.ThreadData,
    data: []const u8,
    linefeed: bool,
) !void {
    _ = self;
    const exec = &td.backend.exec;

    // If our process is exited then we don't send any more writes.
    if (exec.exited) return;

    // We go through and chunk the data if necessary to fit into
    // our cached buffers that we can queue to the stream.
    var i: usize = 0;
    while (i < data.len) {
        const w = try exec.write_pool.create(alloc);
        w.td = exec;
        const buf = &w.buf;
        const slice = slice: {
            // The maximum end index is either the end of our data or
            // the end of our buffer, whichever is smaller.
            const max = @min(data.len, i + buf.len);

            // Fast
            if (!linefeed) {
                fastmem.copy(u8, buf, data[i..max]);
                const len = max - i;
                i = max;
                break :slice buf[0..len];
            }

            // Slow, have to replace \r with \r\n
            var buf_i: usize = 0;
            while (i < data.len and buf_i < buf.len - 1) {
                const ch = data[i];
                i += 1;

                if (ch != '\r') {
                    buf[buf_i] = ch;
                    buf_i += 1;
                    continue;
                }

                // CRLF
                buf[buf_i] = '\r';
                buf[buf_i + 1] = '\n';
                buf_i += 2;
            }

            break :slice buf[0..buf_i];
        };

        //for (slice) |b| log.warn("write: {x}", .{b});

        // Account for the backlog before queueing so that a pty which
        // has stopped draining is visible to the read thread, which
        // decides whether terminal replies are still worth queueing.
        w.len = slice.len;
        exec.write_limit.queued(slice.len);

        exec.write_stream.queueWrite(
            td.loop,
            &exec.write_queue,
            &w.req,
            .{ .slice = slice },
            ThreadData.Write,
            w,
            ttyWrite,
        );
    }
}

fn ttyWrite(
    w_: ?*ThreadData.Write,
    _: *xev.Loop,
    _: *xev.Completion,
    _: xev.Stream,
    _: xev.WriteBuffer,
    r: xev.WriteError!usize,
) xev.CallbackAction {
    const w = w_.?;
    w.td.write_limit.completed(w.len);
    w.td.write_pool.destroy(w);

    const d = r catch |err| {
        log.err("write error: {}", .{err});
        return .disarm;
    };
    _ = d;
    //log.info("WROTE: {d}", .{d});

    return .disarm;
}

/// The thread local data for the exec implementation.
pub const ThreadData = struct {
    /// The state for a single queued pty write. The write request and
    /// the buffer it writes from must both remain pointer-stable until
    /// the write completes, so they're pooled together and checked out
    /// per write.
    pub const Write = struct {
        /// Backpointer to the thread data so the write completion
        /// callback can put this back into the pool.
        td: *ThreadData,

        /// The libxev write request.
        req: xev.WriteRequest,

        /// The buffer for the data being written.
        buf: [64]u8,

        /// How much of `buf` this write covers, so the completion can
        /// take it back off the outstanding-bytes count.
        len: usize = 0,
    };

    /// Process start time and boolean of whether its already exited.
    start: std.Io.Timestamp,
    exited: bool = false,

    /// The data stream is the main IO for the pty.
    write_stream: xev.Stream,

    /// Bounds the data we have queued to the pty. Owned by the Termio
    /// so that the read thread can see it too.
    write_limit: *termio.WriteLimit,

    /// The process watcher
    process: ?xev.Process,

    /// This is the pool of available (unused) write states. If you grab
    /// one from the pool, you must put it back when you're done!
    write_pool: std.heap.MemoryPool(Write) = .empty,

    /// The write queue for the data stream.
    write_queue: xev.WriteQueue = .{},

    /// This is used for both waiting for the process to exit and then
    /// subsequently to wait for the data_stream to close.
    process_wait_c: xev.Completion = .{},

    // The completion specific to Flatpak process waiting. If
    // we aren't compiling with Flatpak support this is zero-sized.
    flatpak_wait_c: FlatpakHostCommand.Completion = .{},

    /// Reader thread state
    read_thread: std.Thread,
    read_thread_pipe: posix.fd_t,
    read_thread_fd: posix.fd_t,

    /// The reader's abort token, `StreamHandler.teardown` on the Termio
    /// that owns this run. `stopReadThread` latches it before any join.
    read_teardown: *std.atomic.Value(bool),

    /// Dedicated Windows process-exit watcher thread. Null on POSIX.
    /// Must be joined in threadExit before td is freed. Only valid when
    /// builtin.target.os.tag == .windows; always null on other platforms.
    process_wait_thread: if (builtin.target.os.tag == .windows) ?std.Thread else void =
        if (builtin.target.os.tag == .windows) null else {},

    /// Latched by `threadExit` before it stops the subprocess, and handed
    /// to the child-exit push as its abort token. The wait thread reads
    /// it, so it is an atomic with a stated ordering rather than a plain
    /// bool. Windows-only by use rather than by type: POSIX sets it too
    /// (the flag is harmless there) so the field needs no platform
    /// conditional, but the stall it exists to close is the Windows join
    /// chain through `process_wait_thread`.
    teardown: std.atomic.Value(bool) = .init(false),

    /// The timer to detect termios state changes.
    termios_timer: xev.Timer,
    termios_timer_c: xev.Completion = .{},
    termios_timer_running: bool = true,

    /// The last known termios mode. Used for change detection
    /// to prevent unnecessary locking of expensive mutexes.
    termios_mode: ptypkg.TerminalMode = .{},

    pub fn deinit(self: *ThreadData, alloc: Allocator) void {
        internal_os.closePipeEnd(self.read_thread_pipe);

        // Clear our write pool. We know we aren't ever going to do
        // any more IO since we stop our data stream below so we can just
        // drop this.
        self.write_pool.deinit(alloc);

        // Stop our process watcher
        if (self.process) |*p| p.deinit();

        // Stop our write stream
        self.write_stream.deinit();

        // Stop our termios timer
        self.termios_timer.deinit();
    }
};

pub const Config = struct {
    command: ?configpkg.Command = null,

    /// The environment for the subprocess. init takes ownership of this
    /// whether or not it succeeds, so the caller must not free it after
    /// calling init.
    env: EnvMap,
    env_override: configpkg.RepeatableStringMap = .{},
    shell_integration: configpkg.Config.ShellIntegration = .detect,
    shell_integration_features: configpkg.Config.ShellIntegrationFeatures = .{},
    cursor_blink: ?bool = null,
    working_directory: ?[]const u8 = null,

    /// Whether `working_directory` is a default this process filled in rather
    /// than one the user wrote. Carried because the answer is not the same
    /// directory for every command: see `Config.WorkingDirectoryDefaulted`,
    /// which is where the rule lives and what the spawn path asks.
    working_directory_defaulted: bool = false,

    resources_dir: ?[]const u8,
    term: []const u8,

    /// Windows UTF-8 console preamble policy. Resolved at spawn time
    /// against the system ANSI codepage (see `resolveUtf8Console`).
    /// Ignored on POSIX.
    utf8_console: if (builtin.target.os.tag == .windows)
        configpkg.Config.Utf8Console
    else
        void = if (builtin.target.os.tag == .windows) .auto else {},

    rt_pre_exec_info: Command.RtPreExecInfo,
    rt_post_fork_info: Command.RtPostForkInfo,
};

/// Everything needed to spawn the same command again in the same surface
/// after its child exits.
///
/// Built once from the config the first spawn used and owned by the
/// surface: every string is duplicated (and the command cloned) because the
/// config arena is freed right after `Surface.init`. The environment is not
/// part of the spec -- it is recaptured per spawn by the surface, so a config
/// reload can revoke a value (`Surface.childEnv`). Nothing here is mutated
/// after construction except `env_override`, refreshed on config reload.
pub const RestartSpec = struct {
    command: ?configpkg.Command,
    working_directory: ?[]const u8,
    working_directory_defaulted: bool,
    env_override: configpkg.RepeatableStringMap,
    shell_integration: configpkg.Config.ShellIntegration,
    shell_integration_features: configpkg.Config.ShellIntegrationFeatures,
    cursor_blink: ?bool,
    utf8_console: if (builtin.os.tag == .windows) configpkg.Config.Utf8Console else void,
    resources_dir: ?[]const u8,
    term: []const u8,
    rt_pre_exec_info: Command.RtPreExecInfo,
    rt_post_fork_info: Command.RtPostForkInfo,

    /// The borrowed values a spec is built from, shaped like `Config`.
    pub const Options = struct {
        command: ?configpkg.Command = null,
        working_directory: ?[]const u8 = null,
        working_directory_defaulted: bool = false,
        env_override: configpkg.RepeatableStringMap = .{},
        shell_integration: configpkg.Config.ShellIntegration = .detect,
        shell_integration_features: configpkg.Config.ShellIntegrationFeatures = .{},
        cursor_blink: ?bool = null,
        utf8_console: if (builtin.os.tag == .windows)
            configpkg.Config.Utf8Console
        else
            void = if (builtin.os.tag == .windows) .auto else {},
        resources_dir: ?[]const u8 = null,
        term: []const u8,
        rt_pre_exec_info: Command.RtPreExecInfo,
        rt_post_fork_info: Command.RtPostForkInfo,
    };

    /// Clone/dupe everything the spec keeps. On failure nothing is leaked:
    /// each allocation is disarmed by the one errdefer after it.
    pub fn init(alloc: Allocator, opts: Options) !RestartSpec {
        const command: ?configpkg.Command = if (opts.command) |cmd|
            try cmd.clone(alloc)
        else
            null;
        errdefer if (command) |cmd| cmd.deinit(alloc);

        const working_directory: ?[]const u8 = if (opts.working_directory) |wd|
            try alloc.dupe(u8, wd)
        else
            null;
        errdefer if (working_directory) |wd| alloc.free(wd);

        const resources_dir: ?[]const u8 = if (opts.resources_dir) |dir|
            try alloc.dupe(u8, dir)
        else
            null;
        errdefer if (resources_dir) |dir| alloc.free(dir);

        const term = try alloc.dupe(u8, opts.term);
        errdefer alloc.free(term);

        var env_override = try opts.env_override.clone(alloc);
        errdefer freeEnvOverride(alloc, &env_override);

        return .{
            .command = command,
            .working_directory = working_directory,
            .working_directory_defaulted = opts.working_directory_defaulted,
            .env_override = env_override,
            .shell_integration = opts.shell_integration,
            .shell_integration_features = opts.shell_integration_features,
            .cursor_blink = opts.cursor_blink,
            .utf8_console = opts.utf8_console,
            .resources_dir = resources_dir,
            .term = term,
            .rt_pre_exec_info = opts.rt_pre_exec_info,
            .rt_post_fork_info = opts.rt_post_fork_info,
        };
    }

    /// Free every allocation the spec owns.
    ///
    /// `RepeatableStringMap` has no deinit (its allocator is always the
    /// config arena), so its clone's keys, values and backing storage are
    /// released here by hand.
    pub fn deinit(self: *const RestartSpec, alloc: Allocator) void {
        if (self.command) |cmd| cmd.deinit(alloc);
        if (self.working_directory) |wd| alloc.free(wd);
        if (self.resources_dir) |dir| alloc.free(dir);
        alloc.free(self.term);
        var env_override = self.env_override;
        freeEnvOverride(alloc, &env_override);
    }

    /// The `Exec.Config` for a new run. Borrows the spec's allocations and
    /// hands `env` to `Subprocess.init`, which owns it from entry.
    pub fn toConfig(self: *const RestartSpec, env: EnvMap) Config {
        return .{
            .command = self.command,
            .env = env,
            .env_override = self.env_override,
            .shell_integration = self.shell_integration,
            .shell_integration_features = self.shell_integration_features,
            .cursor_blink = self.cursor_blink,
            .working_directory = self.working_directory,
            .working_directory_defaulted = self.working_directory_defaulted,
            .resources_dir = self.resources_dir,
            .term = self.term,
            .utf8_console = self.utf8_console,
            .rt_pre_exec_info = self.rt_pre_exec_info,
            .rt_post_fork_info = self.rt_post_fork_info,
        };
    }

    /// Replace the cloned `env` override with a fresh clone of the reloaded
    /// config's map, so a reload that removes a value revokes it for the next
    /// restart. The old clone is kept when cloning fails.
    pub fn updateEnvOverride(
        self: *RestartSpec,
        alloc: Allocator,
        map: configpkg.RepeatableStringMap,
    ) void {
        const clone = map.clone(alloc) catch |err| {
            log.warn("error cloning restart env override err={}", .{err});
            return;
        };
        freeEnvOverride(alloc, &self.env_override);
        self.env_override = clone;
    }

    /// Release a cloned `RepeatableStringMap` and its entries.
    fn freeEnvOverride(alloc: Allocator, map: *configpkg.RepeatableStringMap) void {
        var it = map.iterator();
        while (it.next()) |entry| {
            alloc.free(entry.key_ptr.*);
            alloc.free(entry.value_ptr.*);
        }
        map.map.deinit(alloc);
        map.* = .{};
    }
};

const Subprocess = struct {
    const c = if (builtin.target.os.tag != .windows) @import("posix_c") else {};

    arena: std.heap.ArenaAllocator,
    cwd: ?[:0]const u8,
    env: ?EnvMap,
    args: []const [:0]const u8,
    grid_size: renderer.GridSize,
    screen_size: renderer.ScreenSize,
    pty: ?Pty = null,
    process: ?Process = null,

    /// Captured from Config.utf8_console at init time; resolved against
    /// the system ACP per-spawn inside maybeInjectUtf8Preamble.
    utf8_console: if (builtin.target.os.tag == .windows)
        configpkg.Config.Utf8Console
    else
        void = if (builtin.target.os.tag == .windows) .auto else {},

    rt_pre_exec_info: Command.RtPreExecInfo,
    rt_post_fork_info: Command.RtPostForkInfo,

    /// Union that represents the running process type.
    const Process = union(enum) {
        /// Standard POSIX fork/exec
        fork_exec: Command,

        /// Flatpak DBus command
        flatpak: FlatpakHostCommand,
    };

    const ArgsFormatter = struct {
        args: []const [:0]const u8,

        pub fn format(this: @This(), writer: *std.Io.Writer) std.Io.Writer.Error!void {
            for (this.args, 0..) |a, i| {
                if (i > 0) try writer.writeAll(", ");
                try writer.print("`{s}`", .{a});
            }
        }
    };

    /// Initialize the subprocess. This will NOT start it, this only sets
    /// up the internal state necessary to start it later.
    pub fn init(gpa: Allocator, cfg: Config) !Subprocess {
        // We have a lot of maybe-allocations that all share the same lifetime
        // so use an arena so we don't end up in an accounting nightmare.
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const alloc = arena.allocator();

        // Get our env. If a default env isn't provided by the caller
        // then we get it ourselves.
        var env = cfg.env;
        // We own `cfg.env` from entry (the caller must not free it if this
        // fails): every `put` below can fail, and the arena's errdefer does
        // not free the map itself or its entry allocations.
        errdefer env.deinit();

        // If we have a resources dir then set our env var
        if (cfg.resources_dir) |dir| {
            log.info("found Ghostty resources dir: {s}", .{dir});
            try env.put("GHOSTTY_RESOURCES_DIR", dir);
        }

        try terminfo_env.setupTermEnv(&env, cfg.resources_dir, cfg.term);

        // Add our binary to the path if we can find it.
        ghostty_path: {
            // Skip this for flatpak since host cannot reach them
            if ((comptime build_config.flatpak) and
                internal_os.isFlatpak())
            {
                break :ghostty_path;
            }

            var exe_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const exe_bin_path = exe_buf[0 .. std.process.executablePath(
                global.io(),
                &exe_buf,
            ) catch |err| {
                log.warn("failed to get ghostty exe path err={}", .{err});
                break :ghostty_path;
            }];
            const exe_dir = std.fs.path.dirname(exe_bin_path) orelse break :ghostty_path;
            log.debug("appending ghostty bin to path dir={s}", .{exe_dir});

            // We always set this so that if the shell overwrites the path
            // scripts still have a way to find the Ghostty binary when
            // running in Ghostty.
            try env.put("GHOSTTY_BIN_DIR", exe_dir);

            // Append if we have a path. We want to append so that ghostty is
            // the last priority in the path. If we don't have a path set
            // then we just set it to the directory of the binary.
            if (env.get("PATH")) |path| {
                // Verify that our path doesn't already contain this entry
                var it = std.mem.tokenizeScalar(u8, path, std.fs.path.delimiter);
                while (it.next()) |entry| {
                    if (std.mem.eql(u8, entry, exe_dir)) break :ghostty_path;
                }

                try env.put(
                    "PATH",
                    try appendEnv(alloc, path, exe_dir),
                );
            } else {
                try env.put("PATH", exe_dir);
            }
        }

        // On macOS, export additional data directories from our
        // application bundle.
        if (comptime builtin.target.os.tag.isDarwin()) darwin: {
            const resources_dir = cfg.resources_dir orelse break :darwin;

            var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;

            const xdg_data_dir_key = "XDG_DATA_DIRS";
            if (std.mem.print(&buf, "{s}/..", .{resources_dir})) |data_dir| {
                try env.put(
                    xdg_data_dir_key,
                    try appendEnv(
                        alloc,
                        env.get(xdg_data_dir_key) orelse "/usr/local/share:/usr/share",
                        data_dir,
                    ),
                );
            } else |err| {
                log.warn("error building {s}; err={}", .{ xdg_data_dir_key, err });
            }

            const manpath_key = "MANPATH";
            if (std.mem.print(&buf, "{s}/../man", .{resources_dir})) |man_dir| {
                // Always append with colon in front, as it mean that if
                // `MANPATH` is empty, then it should be treated as an extra
                // path instead of overriding all paths set by OS.
                try env.put(
                    manpath_key,
                    try appendEnvAlways(
                        alloc,
                        env.get(manpath_key) orelse "",
                        man_dir,
                    ),
                );
            } else |err| {
                log.warn("error building {s}; man pages may not be available; err={}", .{ manpath_key, err });
            }
        }

        // Set environment variables used by some programs (such as neovim) to detect
        // which terminal emulator and version they're running under.
        try env.put("TERM_PROGRAM", build_config.term_program);
        try env.put("TERM_PROGRAM_VERSION", build_config.version_string);
        // iTerm2's feature-reporting string, so a program can read what this
        // terminal supports without probing it. Replaces any value inherited
        // from a terminal this one runs inside, which describes that one.
        try terminfo_env.applyTermFeaturesEnv(&env);

        // VTE_VERSION is set by gnome-terminal and other VTE-based terminals.
        // We don't want our child processes to think we're running under VTE.
        // This is not apprt-specific, so we do it here.
        _ = env.orderedRemove("VTE_VERSION");

        // Setup our shell integration, if we can.
        const shell_command: configpkg.Command = shell: {
            const default_shell_command: configpkg.Command =
                cfg.command orelse .{ .shell = switch (builtin.target.os.tag) {
                    .windows => "cmd.exe",
                    else => "sh",
                } };

            // Always set up shell features (GHOSTTY_SHELL_FEATURES). These are
            // used by both automatic and manual shell integrations.
            try shell_integration.setupFeatures(
                &env,
                cfg.shell_integration_features,
                cfg.cursor_blink orelse true,
            );

            const force: ?shell_integration.Shell = switch (cfg.shell_integration) {
                .none => {
                    // This is a source of confusion for users despite being
                    // opt-in since it results in some Ghostty features not
                    // working. We always want to log it.
                    log.info("shell integration disabled by configuration", .{});
                    break :shell default_shell_command;
                },

                .detect => null,
                .bash => .bash,
                .cmd => .cmd,
                .elvish => .elvish,
                .fish => .fish,
                .nushell => .nushell,
                .powershell => .powershell,
                .zsh => .zsh,
            };

            const dir = cfg.resources_dir orelse {
                log.warn("no resources dir set, shell integration disabled", .{});
                break :shell default_shell_command;
            };

            // On Windows, a `wsl.exe` launch can't be integrated through
            // detectShell (it sees the launcher, not the distro's shell).
            // Inject zsh/fish integration into the distro via WSLENV instead.
            // Login bash is unreachable (documented no-op).
            if (comptime builtin.target.os.tag == .windows) wsl: {
                var it = default_shell_command.argIterator(alloc) catch break :wsl;
                defer it.deinit();
                const arg0 = it.next() orelse break :wsl;
                if (!internal_os.windows_shell.isWslExe(arg0)) break :wsl;
                // WSL integration is best-effort, so unlike the native
                // shell_integration.setup below (which `try`s and treats OOM as
                // fatal) we catch and downgrade to a warning: a failed WSL
                // injection should never abort the spawn.
                wsl_shell_integration.setup(alloc, dir, &env) catch |err| {
                    log.warn("WSL shell integration failed: {}", .{err});
                };
                log.info("WSL shell integration injected via WSLENV", .{});
                break :shell default_shell_command;
            }

            const integration = try shell_integration.setup(
                alloc,
                dir,
                default_shell_command,
                &env,
                force,
            ) orelse {
                log.warn("shell could not be detected, no automatic shell integration will be injected", .{});
                break :shell default_shell_command;
            };

            log.info(
                "shell integration automatically injected shell={}",
                .{integration.shell},
            );

            break :shell integration.command;
        };

        // Add the environment variables that override any others.
        {
            var it = cfg.env_override.iterator();
            while (it.next()) |entry| try env.put(
                entry.key_ptr.*,
                entry.value_ptr.*,
            );
        }

        // Build our args list. cfg.utf8_console is `void` on
        // non-Windows; pass `.auto` as a no-op concrete value so the
        // shape of the call site stays cross-platform (execCommand's
        // body reads utf8_console only inside Windows-gated blocks).
        const args: []const [:0]const u8 = execCommand(
            alloc,
            shell_command,
            internal_os.passwd,
            if (comptime builtin.target.os.tag == .windows)
                cfg.utf8_console
            else
                .auto,
        ) catch |err| switch (err) {
            // If we fail to allocate space for the command we want to
            // execute, we'd still like to try to run something so
            // Ghostty can launch (and maybe the user can debug this further).
            // Realistically, if you're getting OOM, I think other stuff is
            // about to crash, but we can try.
            error.OutOfMemory => oom: {
                log.warn("failed to allocate space for command args, falling back to basic shell", .{});

                // The comptime here is important to ensure the full slice
                // is put into the binary data and not the stack.
                break :oom comptime switch (builtin.target.os.tag) {
                    .windows => &.{"cmd.exe"},
                    else => &.{"/bin/sh"},
                };
            },

            // This logs on its own, this is a bad error.
            error.SystemError => return err,
        };

        // We have to copy the cwd because there is no guarantee that
        // pointers in full_config remain valid.
        //
        // A WSL shell with no directory of its own opens in the Linux HOME:
        // no cwd (the Windows home becomes /mnt/c, the slow 9p bridge, #1268)
        // and `--cd ~`, since wsl.exe otherwise translates the inherited cwd.
        const wsl_default_cwd = configpkg.Config.WorkingDirectoryDefaulted(
            args[0],
            cfg.working_directory_defaulted,
        );
        const cwd: ?[:0]u8 = if (wsl_default_cwd)
            null
        else if (cfg.working_directory) |cwd|
            try alloc.dupeSentinel(u8, cwd, 0)
        else
            null;
        const spawn_args: []const [:0]const u8 = if (wsl_default_cwd)
            (try internal_os.windows_shell.wslArgsWithHomeCd(alloc, args)) orelse args
        else
            args;

        // Propagate the current working directory (CWD) to the shell, enabling
        // the shell to display the current directory name rather than the
        // resolved path for symbolic links. This is important and based
        // on the same behavior in Konsole and Kitty (see the linked issues):
        // https://bugs.kde.org/show_bug.cgi?id=242114
        // https://github.com/kovidgoyal/kitty/issues/1595
        // https://github.com/ghostty-org/ghostty/discussions/7769
        if (cwd) |pwd| try env.put("PWD", pwd);

        return .{
            .arena = arena,
            .env = env,
            .cwd = cwd,
            .args = spawn_args,

            .utf8_console = cfg.utf8_console,

            .rt_pre_exec_info = cfg.rt_pre_exec_info,
            .rt_post_fork_info = cfg.rt_post_fork_info,

            // Should be initialized with initTerminal call.
            .grid_size = .{},
            .screen_size = .{ .width = 1, .height = 1 },
        };
    }

    /// Clean up the subprocess. This will stop the subprocess if it is started.
    pub fn deinit(self: *Subprocess) void {
        self.stop();
        if (self.pty) |*pty| pty.deinit();
        if (self.env) |*env| env.deinit();
        self.arena.deinit();
        self.* = undefined;
    }

    /// Start the subprocess. If the subprocess is already started this
    /// will crash.
    pub fn start(self: *Subprocess, alloc: Allocator) !struct {
        read: Pty.Fd,
        write: Pty.Fd,
    } {
        assert(self.pty == null and self.process == null);

        // Windows: provision Ghostty's xterm-ghostty terminfo into a target
        // WSL distro before we spawn the shell, so the first session resolves
        // it. Best-effort and self-gating to `wsl` commands; never fails the
        // spawn. Runs here (the IO-thread spawn site) rather than at argv-build
        // time, which is on the UI thread.
        if (comptime builtin.target.os.tag == .windows) {
            terminfo_env.maybeProvisionWslTerminfo(alloc, self.args);
        }

        // This function is funny because on POSIX systems it can
        // fail in the forked process. This is flipped to true if
        // we're in an error state in the forked process (child
        // process).
        var in_child: bool = false;

        // ConPTY is the sole Windows transport; POSIX ignores opts.mode.
        const mode: ptypkg.Mode = .conpty;

        // Create our pty
        var pty = try Pty.open(.{
            .size = .{
                .ws_row = @intCast(self.grid_size.rows),
                .ws_col = @intCast(self.grid_size.columns),
                .ws_xpixel = @intCast(self.screen_size.width),
                .ws_ypixel = @intCast(self.screen_size.height),
            },
            .mode = mode,
        });
        self.pty = pty;
        errdefer if (!in_child) {
            if (comptime builtin.target.os.tag != .windows) {
                _ = posix.system.close(pty.slave);
            }

            pty.deinit();
            self.pty = null;
        };

        // Cleanup we only run in our parent when we successfully start
        // the process.
        defer if (!in_child and self.process != null) {
            if (comptime builtin.target.os.tag != .windows) {
                // Once our subcommand is started we can close the slave
                // side. This prevents the slave fd from being leaked to
                // future children.
                _ = posix.system.close(pty.slave);
            }
            // On Windows ConPTY owns the pipe pair internally; we keep
            // those handles alive until `Pty.deinit` and do nothing here.

            // Successful start we can clear out some memory.
            if (self.env) |*env| {
                env.deinit();
                self.env = null;
            }
        };

        log.debug("starting command command={f}", .{ArgsFormatter{ .args = self.args }});

        // If we can't access the cwd, then don't set any cwd and inherit.
        // This is important because our cwd can be set by the shell (OSC 7)
        // and we don't want to break new windows.
        const cwd: ?[:0]const u8 = if (self.cwd) |proposed| cwd: {
            if ((comptime build_config.flatpak) and internal_os.isFlatpak()) {
                // Flatpak sandboxing prevents access to certain reserved paths
                // regardless of configured permissions. Perform a test spawn
                // to get around this problem
                //
                // https://docs.flatpak.org/en/latest/sandbox-permissions.html#reserved-paths
                log.info("flatpak detected, will use host command to verify cwd access", .{});
                const dev_null = try std.Io.Dir.cwd().openFile(
                    global.io(),
                    "/dev/null",
                    .{ .mode = .read_write },
                );
                defer dev_null.close(global.io());
                var cmd: internal_os.FlatpakHostCommand = .{
                    .argv = &[_][]const u8{
                        "/bin/sh",
                        "-c",
                        ":",
                    },
                    .cwd = proposed,
                    .stdin = dev_null.handle,
                    .stdout = dev_null.handle,
                    .stderr = dev_null.handle,
                };
                _ = cmd.spawn(alloc) catch |err| {
                    log.warn("cannot spawn command at cwd, ignoring: {}", .{err});
                    break :cwd null;
                };
                _ = try cmd.wait();

                break :cwd proposed;
            }

            if (std.Io.Dir.cwd().access(global.io(), proposed, .{})) {
                break :cwd proposed;
            } else |err| {
                log.warn("cannot access cwd, ignoring: {}", .{err});
                break :cwd null;
            }
        } else null;

        // In flatpak, we use the HostCommand to execute our shell.
        if (internal_os.isFlatpak()) flatpak: {
            if (comptime !build_config.flatpak) {
                log.warn("flatpak detected, but flatpak support not built-in", .{});
                break :flatpak;
            }

            // Flatpak command must have a stable pointer.
            self.process = .{ .flatpak = .{
                .argv = self.args,
                .cwd = cwd,
                .env = if (self.env) |*env| env else null,
                .stdin = pty.slave,
                .stdout = pty.slave,
                .stderr = pty.slave,
            } };
            var cmd = &self.process.?.flatpak;
            const pid = try cmd.spawn(alloc);
            errdefer killCommandFlatpak(cmd);

            log.info("started subcommand on host via flatpak API path={s} pid={}", .{
                self.args[0],
                pid,
            });

            return .{
                .read = pty.master,
                .write = pty.master,
            };
        }

        // Build our subcommand. On Windows ConPTY owns stdio via the
        // pseudoconsole handle, so the std handles passed to Command are
        // null and the pseudoconsole is attached instead.
        var cmd: Command = .{
            .path = self.args[0],
            .args = self.args,
            .env = if (self.env) |*env| env else null,
            .cwd = cwd,
            .stdin = if (comptime builtin.target.os.tag == .windows)
                null
            else
                .{
                    .handle = pty.slave,
                    .flags = .{ .nonblocking = false },
                },
            .stdout = if (comptime builtin.target.os.tag == .windows)
                null
            else
                .{
                    .handle = pty.slave,
                    .flags = .{ .nonblocking = false },
                },
            .stderr = if (comptime builtin.target.os.tag == .windows)
                null
            else
                .{
                    .handle = pty.slave,
                    .flags = .{ .nonblocking = false },
                },
            .pseudo_console = if (comptime builtin.target.os.tag == .windows)
                pty.pseudo_console
            else {},
            .os_pre_exec = switch (comptime builtin.target.os.tag) {
                .windows => null,
                else => f: {
                    const f = struct {
                        fn callback(cmd: *Command) ?u8 {
                            const sp = cmd.getData(Subprocess) orelse unreachable;
                            sp.childPreExec() catch |err| log.err(
                                "error initializing child: {}",
                                .{err},
                            );
                            return null;
                        }
                    };
                    break :f f.callback;
                },
            },
            .rt_pre_exec = if (comptime @hasDecl(apprt.runtime, "pre_exec")) apprt.runtime.pre_exec.preExec else null,
            .rt_pre_exec_info = self.rt_pre_exec_info,
            .rt_post_fork = if (comptime @hasDecl(apprt.runtime, "post_fork")) apprt.runtime.post_fork.postFork else null,
            .rt_post_fork_info = self.rt_post_fork_info,
            .data = self,
        };

        cmd.start(alloc) catch |err| {
            // We have to do this because start on Windows can't
            // ever return ExecFailedInChild
            const StartError = error{ExecFailedInChild} || @TypeOf(err);
            switch (@as(StartError, err)) {
                // If we fail in our child we need to flag it so our
                // errdefers don't run.
                error.ExecFailedInChild => {
                    in_child = true;
                    return err;
                },

                else => return err,
            }
        };
        errdefer killCommand(&cmd) catch |err| {
            log.warn("error killing command during cleanup err={}", .{err});
        };
        log.info("started subcommand path={s} pid={?}", .{ self.args[0], cmd.pid });

        self.process = .{ .fork_exec = cmd };
        return switch (builtin.target.os.tag) {
            .windows => .{
                .read = pty.out_pipe,
                .write = pty.in_pipe,
            },

            else => .{
                .read = pty.master,
                .write = pty.master,
            },
        };
    }

    /// This should be called after fork but before exec in the child process.
    /// To repeat: this function RUNS IN THE FORKED CHILD PROCESS before
    /// exec is called; it does NOT run in the main Ghostty process.
    fn childPreExec(self: *Subprocess) !void {
        // Setup our pty
        try self.pty.?.childPreExec();
    }

    /// Called to notify that we exited externally so we can unset our
    /// running state.
    pub fn externalExit(self: *Subprocess) void {
        self.process = null;
    }

    /// Stop the subprocess. This is safe to call anytime. This will wait
    /// for the subprocess to register that it has been signalled, but not
    /// for it to terminate, so it will not block.
    /// This does not close the pty.
    pub fn stop(self: *Subprocess) void {
        switch (self.process orelse return) {
            .fork_exec => |*cmd| {
                // Note: this will also wait for the command to exit, so
                // DO NOT call cmd.wait
                killCommand(cmd) catch |err|
                    log.err("error sending SIGHUP to command, may hang: {}", .{err});
            },

            .flatpak => |*cmd| if (comptime build_config.flatpak) {
                killCommandFlatpak(cmd) catch |err|
                    log.err("error sending SIGHUP to command, may hang: {}", .{err});
                _ = cmd.wait() catch |err|
                    log.err("error waiting for command to exit: {}", .{err});
            },
        }

        self.process = null;
    }

    /// Resize the pty subprocess. This is safe to call anytime.
    pub fn resize(
        self: *Subprocess,
        grid_size: renderer.GridSize,
        screen_size: renderer.ScreenSize,
    ) !void {
        self.grid_size = grid_size;
        self.screen_size = screen_size;

        if (self.pty) |*pty| {
            // It is theoretically possible for the grid or screen size to
            // exceed u16, although the terminal in that case isn't very
            // usable. This should be protected upstream but we still clamp
            // in case there is a bad caller which has happened before.
            try pty.setSize(.{
                .ws_row = std.math.cast(u16, grid_size.rows) orelse std.math.maxInt(u16),
                .ws_col = std.math.cast(u16, grid_size.columns) orelse std.math.maxInt(u16),
                .ws_xpixel = std.math.cast(u16, screen_size.width) orelse std.math.maxInt(u16),
                .ws_ypixel = std.math.cast(u16, screen_size.height) orelse std.math.maxInt(u16),
            });
        }
    }

    /// Kill the underlying subprocess. This sends a SIGHUP to the child
    /// process. This also waits for the command to exit and will return the
    /// exit code.
    fn killCommand(command: *Command) !void {
        if (command.pid) |pid| {
            switch (builtin.target.os.tag) {
                .windows => {
                    if (windows.exp.kernel32.TerminateProcess(pid, 0) == windows.FALSE) {
                        return windows.unexpectedError(windows.GetLastError());
                    }

                    _ = try command.wait(false);
                },

                else => try killPid(pid),
            }
        }
    }

    fn killPid(pid: c.pid_t) !void {
        const pgid = getpgid(pid) orelse return;

        // It is possible to send a killpg between the time that
        // our child process calls setsid but before or simultaneous
        // to calling execve. In this case, the direct child dies
        // but grandchildren survive. To work around this, we loop
        // and repeatedly kill the process group until all
        // descendents are well and truly dead. We will not rest
        // until the entire family tree is obliterated.
        while (true) {
            switch (posix.errno(c.killpg(pgid, c.SIGHUP))) {
                .SUCCESS => log.debug("process group killed pgid={}", .{pgid}),
                else => |err| killpg: {
                    if ((comptime builtin.target.os.tag.isDarwin()) and
                        err == .PERM)
                    {
                        log.debug("killpg failed with EPERM, expected on Darwin and ignoring", .{});
                        break :killpg;
                    }

                    log.warn("error killing process group pgid={} err={}", .{ pgid, err });
                    return error.KillFailed;
                },
            }

            // See Command.zig wait for why we specify WNOHANG.
            // The gist is that it lets us detect when children
            // are still alive without blocking so that we can
            // kill them again.
            const res_pid = while (true) {
                const rc = posix.system.waitpid(pid, null, std.c.W.NOHANG);
                if (posix.errno(rc) == .INTR) continue;
                break rc;
            };
            log.debug("waitpid result={}", .{res_pid});
            if (res_pid != 0) break;
            try std.Io.sleep(global.io(), .fromMilliseconds(10), .awake);
        }
    }

    fn getpgid(pid: c.pid_t) ?c.pid_t {
        // Get our process group ID. Before the child pid calls setsid
        // the pgid will be ours because we forked it. Its possible that
        // we may be calling this before setsid if we are killing a surface
        // VERY quickly after starting it.
        const my_pgid = c.getpgid(0);

        // We loop while pgid == my_pgid. The expectation if we have a valid
        // pid is that setsid will eventually be called because it is the
        // FIRST thing the child process does and as far as I can tell,
        // setsid cannot fail. I'm sure that's not true, but I'd rather
        // have a bug reported than defensively program against it now.
        while (true) {
            const pgid = c.getpgid(pid);
            if (pgid == my_pgid) {
                log.warn("pgid is our own, retrying", .{});
                std.Io.sleep(global.io(), .fromMilliseconds(10), .awake) catch {};
                continue;
            }

            // Don't know why it would be zero but its not a valid pid
            if (pgid == 0) return null;

            // If the pid doesn't exist then... we're done!
            if (pgid == c.ESRCH) return null;

            // If we have an error we're done.
            if (pgid < 0) {
                log.warn("error getting pgid for kill", .{});
                return null;
            }

            return pgid;
        }
    }

    /// Kill the underlying process started via Flatpak host command.
    /// This sends a signal via the Flatpak API.
    fn killCommandFlatpak(command: *FlatpakHostCommand) !void {
        try command.signal(c.SIGHUP, true);
    }

    /// Get information about the process(es) running within the subprocess.
    /// Returns `null` if there was an error getting the information or the
    /// information is not available on a particular platform.
    pub fn getProcessInfo(self: *Subprocess, comptime info: ProcessInfo) ?ProcessInfo.Type(info) {
        // On Windows the pty layer does not (and cannot) track a foreground
        // process group the way POSIX does. The semantically-useful PID for
        // our callers (the apprt active-process tracker / tab-icon picker)
        // is the spawned shell itself; descendants are walked client-side
        // via Toolhelp32. Resolve that here from the Command HANDLE rather
        // than going through Pty, which returns null on Windows.
        if (comptime builtin.target.os.tag == .windows) {
            if (info == .foreground_pid) {
                // Local capture intentionally named differently from the
                // file-level `c = @cImport(...)` to avoid a shadow error
                // under Zig 0.15.
                const cmd = switch (self.process orelse return null) {
                    .fork_exec => |*sub| sub,
                    // Flatpak path is POSIX-only; unreachable on Windows
                    // but keep the switch exhaustive.
                    .flatpak => return null,
                };
                const handle = cmd.pid orelse return null;
                const pid = windows.exp.kernel32.GetProcessId(handle);
                if (pid == 0) return null;
                return @intCast(pid);
            }
        }

        const pty = &(self.pty orelse return null);
        return pty.getProcessInfo(info);
    }
};

/// Context passed to winProcessWaitThread. Heap-allocated and owned by the
/// thread; the thread frees it before returning.
const WinProcessWaitCtx = struct {
    /// Duplicated process HANDLE. The thread owns this copy and must close it.
    handle: windows.HANDLE,
    /// Pointer to the io thread's ThreadData. Valid for the lifetime of the
    /// io thread (see threadExit which joins process_wait_thread before td
    /// is freed).
    td: *termio.Termio.ThreadData,
};

/// Dedicated Windows process-exit watcher. Blocks on WaitForSingleObject and
/// calls processExitCommon when the child exits. Used instead of xev.Process
/// on Windows because xev.Process uses CreateJobObject + AssignProcessToJobObject,
/// which silently no-ops when the child is already in ConPTY's job object.
fn winProcessWaitThread(alloc: Allocator, ctx: *WinProcessWaitCtx) void {
    defer alloc.destroy(ctx);
    defer windows.CloseHandle(ctx.handle);

    switch (windows.exp.kernel32.WaitForSingleObject(ctx.handle, windows.INFINITE)) {
        windows.WAIT_OBJECT_0 => {},
        windows.WAIT_FAILED => {
            log.err("proc-wait: WaitForSingleObject failed err={}", .{windows.GetLastError()});
            return;
        },
        else => |r| {
            log.err("proc-wait: WaitForSingleObject unexpected result={x}", .{r});
            return;
        },
    }

    var exit_code: windows.DWORD = 1;
    if (windows.exp.kernel32.GetExitCodeProcess(ctx.handle, &exit_code) == .FALSE) {
        log.err("proc-wait: GetExitCodeProcess failed err={}", .{windows.GetLastError()});
        // processExitCommon with a best-effort code of 1
    }

    log.debug("proc-wait: child exited code={}", .{exit_code});
    processExitCommon(ctx.td, exit_code);
}

/// The read thread works with a companion gather thread to form a two-stage
/// pipeline that moves pty output into the terminal:
///
///   io-gather:  read()/poll() the pty into one of a few rotating
///               buffers, batching bulk output.
///   io-reader:  hand each filled buffer to processOutput (terminal
///               lock, VT parse, state update, render scheduling).
///
/// This used to be a single serial loop (and still is on Windows):
///
///   while (true) { blocking_read(); exit_if_eof(); process(); }
///
/// I found on macOS that the kernel tty output queue caps every read
/// on the master at 1 KB no matter how large the read buffer is. This means
/// that producers (e.g. `cat`) stall with the above architecture because
/// there are windows in the `process()` part where we aren't draining
/// the kernel pty fd.
///
/// Instead, having a separate thread gather and drain the kernel pty
/// into a rotating set of preallocated buffers minimizes this stall
/// period to effectively zero: while the io-reader thread parses
/// one batch, the gather thread is draining the kernel queue. There is
/// still stalling (our VT parse is a bottleneck now), but we don't stall
/// between them.
///
/// Interactive latency is preserved: a batch is delivered on the
/// first EAGAIN unless the stream is saturated (>= 1 KiB gathered
/// means the writer filled the kernel queue), in which case we bridge
/// the producer's microsecond refill gaps with a short poll, bounded
/// by a small total budget per batch that is well under a display
/// frame. This means that small outputs that are more typical continue
/// to be interactive.
///
/// We use basic poll/read syscalls here because we are only
/// monitoring two fds and this is still much faster and lower
/// overhead than any async mechanism.
pub const ReadThread = struct {
    /// The number of buffers rotated between the gather and parse
    /// stages. The gather stage can run at most this many batches
    /// ahead of the parse stage before it blocks, which (via the
    /// kernel pty queue) is also what preserves flow control to the
    /// child. Empirically chosen through measurements on an M4 Max.
    /// Less than 4 there are minor slowdowns, above 4 there are no
    /// improvements.
    const buffer_count = 4;

    /// The capacity of each gather buffer. One batch is also the unit
    /// of work the parse stage does per terminal lock acquisition, so
    /// this bounds both gather latency and lock hold time.
    const buffer_capacity = 64 * 1024;

    /// Read buffer size for the Windows serial loop
    /// (threadMainWindows). ConPTY has no analogue of the ~1 KiB pty
    /// read cap on macOS/Linux: measured against both the in-box
    /// conhost and the bundled OpenConsole pair, a read this size
    /// returns 46-65 KiB per call under bulk output, so a 1 KiB
    /// buffer only multiplied ReadFile calls, terminal lock
    /// acquisitions, and render wakeups 45-63x for the same stream.
    /// Throughput doesn't change either way; ConPTY's own VT
    /// rendering caps it well below what either buffer size can
    /// drain.
    ///
    /// Deliberately equal to buffer_capacity so one batch bounds
    /// terminal lock hold time the same on every platform. If the
    /// posix pipeline ever retunes that const for gather-specific
    /// reasons, revisit this value independently.
    const windows_read_capacity = buffer_capacity;

    /// How many gathered bytes mark a stream as saturated. The macOS
    /// kernel tty output queue hands the master at most about 1 KiB
    /// per read, so gathering a full 1 KiB means the writer filled
    /// the queue (a bulk stream worth briefly waiting on), while
    /// anything smaller is an interactive trickle that must be
    /// delivered with no added latency.
    const bridge_threshold = 1024;

    /// How many times an EAGAIN on a saturated stream is retried
    /// with an immediate read before we're willing to sleep in poll.
    /// Basically, a spin retry.
    ///
    /// The writer refills the drained kernel queue within a few
    /// microseconds, while a sleep and wakeup through poll costs
    /// several more. If the gather stage sleeps on every refill gap,
    /// the whole pipeline degenerates to lockstep with the writer at
    /// about 1 KiB per wakeup. A short burst of nonblocking reads
    /// bridges nearly all refill gaps without sleeping. Measured, 8
    /// to 16 retries catches over 90% of the gaps and nearly doubles
    /// the saturated drain rate, and larger values helped little.
    /// The cost is bounded to at most this many extra ~0.5us read
    /// syscalls per gap, and we only spin on streams that already
    /// gathered a full kernel queue, so an idle or interactive
    /// terminal never spins.
    const bridge_spin_max = 16;

    /// How long one bridge poll waits for the writer's next refill
    /// once the spin retries above have failed. If the stream is
    /// quiet for this long the burst is over and we deliver what we
    /// have.
    const bridge_poll_timeout_ms = 1;

    /// The longest one batch may spend bridging refill gaps before it
    /// is delivered regardless. This bounds output latency for
    /// streams that produce just enough to keep bridging. Three
    /// milliseconds is well under one display frame, so batching is
    /// invisible on screen.
    const gather_budget_ns = 3 * std.time.ns_per_ms;

    /// The state shared between the gather and parse stages. This is
    /// a fixed ring of buffers plus the metadata to rotate ownership
    /// between the two threads. A buffer is owned by exactly one
    /// stage at a time, so buffer contents need no locking. Only the
    /// ring metadata is guarded by the mutex.
    const Pipeline = struct {
        mutex: std.Io.Mutex = .init,

        /// Signaled when a batch is published or the gather stage is
        /// done. Waited on by the parse stage.
        batch_ready: std.Io.Condition = .init,

        /// Signaled when a batch has been consumed. Waited on by the
        /// gather stage when all buffers are in flight (backpressure).
        slot_free: std.Io.Condition = .init,

        /// The number of valid bytes in each buffer. Set at publish
        /// time by the gather stage, read by the parse stage.
        lens: [buffer_count]usize = @splat(0),

        /// Ring state: head is the next slot the gather stage fills,
        /// tail is the next slot the parse stage consumes, count is
        /// the number of published, unconsumed batches.
        head: usize = 0,
        tail: usize = 0,
        count: usize = 0,

        /// Set by the gather stage (under the mutex) while it sleeps
        /// in a bridge poll. The parse stage only writes to the idle
        /// pipe when this is set, so an interactive terminal never
        /// pays the pipe syscalls.
        bridging: bool = false,

        /// A self-pipe the parse stage uses to interrupt the gather
        /// stage's bridge poll the moment it runs out of batches.
        /// Bridging a refill gap is only free while the parse stage
        /// is busy; once it goes idle, every additional microsecond
        /// spent bridging is added straight to output latency. The
        /// write end is used by the parse stage, the read end is
        /// polled by the gather stage. -1 when unavailable, in which
        /// case bridge polls are bounded by their timeout only.
        idle_read_fd: posix.fd_t = -1,
        idle_write_fd: posix.fd_t = -1,

        /// Set by the gather stage when the stream is over (quit
        /// signal, EOF, or pty error). The parse stage drains any
        /// remaining batches and then exits.
        done: bool = false,

        /// The buffer storage itself.
        bufs: [buffer_count][buffer_capacity]u8 = undefined,
    };

    fn threadMainPosix(fd: posix.fd_t, io: *termio.Termio, quit: posix.fd_t) void {
        // Always close our end of the pipe when we exit.
        defer internal_os.closePipeEnd(quit);

        // Right now, on Darwin, `std.Thread.setName` can only name the current
        // thread, and we have no way to get the current thread from within it,
        // so instead we use this code to name the thread instead.
        if (builtin.target.os.tag.isDarwin()) {
            internal_os.macos.pthread_setname_np(&"io-reader".*);
            setQosClass();
        }

        // Setup our crash metadata
        crash.sentry.thread_state = .{
            .type = .io,
            .surface = io.surface_mailbox.surface,
        };
        defer crash.sentry.thread_state = null;

        // Set the fd to non-blocking so the gather stage can drain it
        // in a tight loop and fall back to poll for readiness. The
        // pipeline can't run with a blocking fd (a blocking read
        // would hang the gather stage on a quiet pty), but this also
        // can't realistically fail on a valid pty master.
        if (!setNonblock(fd)) {
            log.err("read thread exiting, pty fd must be non-blocking", .{});
            return;
        }

        // Shared pipeline
        var pipeline: Pipeline = .{};

        // The idle self-pipe (see the Pipeline field docs). If we
        // can't create it we still run correctly, bridge polls are
        // just bounded by their timeout instead of being interrupted
        // when the parse stage goes idle.
        if (compat_fd.pipe2(.{
            .CLOEXEC = true,
            .NONBLOCK = true,
        })) |fds| {
            pipeline.idle_read_fd = fds[0];
            pipeline.idle_write_fd = fds[1];
        } else |err| {
            log.warn("read thread failed to create idle pipe err={}", .{err});
        }
        defer if (pipeline.idle_read_fd >= 0) {
            compat_fd.close(pipeline.idle_read_fd);
            compat_fd.close(pipeline.idle_write_fd);
        };

        const gather_thread = std.Thread.spawn(
            .{},
            gatherMainPosix,
            .{ fd, quit, &pipeline },
        ) catch |err| {
            // If we can't spawn a thread the process is already
            // doomed (every surface spawns several), so don't try
            // to limp along.
            log.err("read thread exiting, failed to spawn gather thread err={}", .{err});
            return;
        };
        defer gather_thread.join();
        if (comptime !builtin.target.os.tag.isDarwin()) {
            gather_thread.setName(global.io(), "io-gather") catch {};
        }

        // This thread is the parse stage. We consume batches in ring
        // order until the gather stage reports the stream is over and
        // the ring is drained.
        while (true) {
            const batch: []const u8 = batch: {
                pipeline.mutex.lockUncancelable(global.io());
                defer pipeline.mutex.unlock(global.io());
                while (pipeline.count == 0) {
                    if (pipeline.done) return;
                    pipeline.batch_ready.waitUncancelable(global.io(), &pipeline.mutex);
                }
                const slot = pipeline.tail;
                break :batch pipeline.bufs[slot][0..pipeline.lens[slot]];
            };

            // The batch buffer is owned by this stage until we advance
            // the tail below, so it is safe to read outside the lock.
            io.processOutput(batch);

            {
                pipeline.mutex.lockUncancelable(global.io());
                pipeline.tail = (pipeline.tail + 1) % buffer_count;
                pipeline.count -= 1;
                const wake = pipeline.count == 0 and
                    pipeline.bridging and
                    pipeline.idle_write_fd >= 0;
                pipeline.mutex.unlock(global.io());
                pipeline.slot_free.signal(global.io());

                // We ran out of batches while the gather stage is
                // bridging a refill gap: interrupt its poll so it
                // delivers what it has instead of sleeping out the
                // timeout while we sit idle.
                if (wake) {
                    _ = posix.system.write(pipeline.idle_write_fd, "i", 1);
                }
            }

            // Batch boundary: hand the renderer state mutex off if
            // the renderer is waiting. See renderer.State.lockDemand.
            io.renderer_state.yieldToDemand(global.io());
        }
    }

    /// The gather stage. This drains the pty into rotating buffers,
    /// bridging the kernel queue's refill gaps for saturated streams,
    /// and publishes each batch to the parse stage. This thread owns
    /// all fd monitoring, including the quit fd.
    fn gatherMainPosix(fd: posix.fd_t, quit: posix.fd_t, pipeline: *Pipeline) void {
        if (builtin.target.os.tag.isDarwin()) {
            internal_os.macos.pthread_setname_np(&"io-gather".*);
            setQosClass();
        }

        // However we exit, tell the parse stage the stream is over so
        // it drains the ring and joins us.
        defer {
            pipeline.mutex.lockUncancelable(global.io());
            pipeline.done = true;
            pipeline.mutex.unlock(global.io());
            pipeline.batch_ready.signal(global.io());
        }

        // The fds we poll: data on the pty, our quit notification,
        // and the parse stage's idle wake. The idle fd only
        // participates in bridge polls (the parse stage only writes
        // while we're bridging), so the outer poll slices it off.
        var pollfds: [3]posix.pollfd = .{
            .{ .fd = fd, .events = posix.POLL.IN, .revents = undefined },
            .{ .fd = quit, .events = posix.POLL.IN, .revents = undefined },
            .{ .fd = pipeline.idle_read_fd, .events = posix.POLL.IN, .revents = undefined },
        };

        while (true) {
            // Claim the next free buffer. This blocks only when the
            // parse stage is a full ring behind, which is exactly when
            // we should stop reading and let the kernel queue exert
            // backpressure on the child.
            const buf: *[buffer_capacity]u8 = buf: {
                pipeline.mutex.lockUncancelable(global.io());
                defer pipeline.mutex.unlock(global.io());
                while (pipeline.count == buffer_count) {
                    pipeline.slot_free.waitUncancelable(global.io(), &pipeline.mutex);
                }
                break :buf &pipeline.bufs[pipeline.head];
            };

            var total: usize = 0;
            var bridge_start: ?std.Io.Timestamp = null;
            var spins: usize = 0;
            var fatal = false;

            // Fill the buffer from the pty. For a saturated stream the
            // kernel queue momentarily runs dry while the writer
            // refills it in parallel, so we bridge those gaps with
            // spin retries and a short poll instead of delivering a
            // tiny batch.
            gather: while (total < buffer_capacity) {
                const n = posix.read(
                    fd,
                    buf[total..],
                ) catch |err| switch (err) {
                    error.WouldBlock => {
                        // Anything below the threshold is interactive.
                        if (total < bridge_threshold) break :gather;

                        // The stream is saturated, so we bridge the
                        // gap. First retry the read directly a bounded
                        // number of times, since the refill usually
                        // lands within microseconds.
                        if (spins < bridge_spin_max) {
                            spins += 1;
                            continue :gather;
                        }

                        // Still dry, so we want to sleep in poll for
                        // the next refill, within our latency budget.
                        const now = std.Io.Timestamp.now(global.io(), .awake);
                        if (bridge_start) |start| {
                            if (start.durationTo(now).toNanoseconds() >= gather_budget_ns)
                                break :gather;
                        } else bridge_start = now;

                        // Bridging a refill gap is only free while the
                        // parse stage is busy, since the wait hides
                        // behind parse time. Once the parser is idle,
                        // every microsecond we hold this batch is
                        // added straight to output latency, and for a
                        // request/response producer (a burst ending
                        // in a query, e.g. frame + cursor position
                        // report) the writer is blocked on a reply to
                        // data sitting in this buffer, so a poll here
                        // would always sleep its full timeout. Deliver
                        // now if the parser is idle, and otherwise arm
                        // the idle wake so it can interrupt our poll
                        // the moment that changes.
                        {
                            pipeline.mutex.lockUncancelable(global.io());
                            defer pipeline.mutex.unlock(global.io());
                            if (pipeline.count == 0) break :gather;
                            pipeline.bridging = true;
                        }

                        const r = posix.poll(
                            &pollfds,
                            bridge_poll_timeout_ms,
                        ) catch |poll_err| {
                            clearBridging(pipeline);
                            log.warn("bridge poll failed err={}", .{poll_err});
                            break :gather;
                        };
                        clearBridging(pipeline);

                        // Quiet for a full timeout means the burst
                        // ended.
                        if (r == 0) break :gather;

                        // On a quit signal we deliver what we have
                        // and stop.
                        if (pollfds[1].revents & posix.POLL.IN != 0) {
                            log.info("read thread got quit signal", .{});
                            fatal = true;
                            break :gather;
                        }

                        // The parse stage went idle: drain the wake
                        // and deliver what we have. The pty may have
                        // data as well, but the next batch can pick
                        // that up; an idle parser means delivery must
                        // not wait.
                        if (pollfds[2].revents & posix.POLL.IN != 0) {
                            var trash: [16]u8 = undefined;
                            while (true) {
                                const drained = posix.read(
                                    pipeline.idle_read_fd,
                                    &trash,
                                ) catch break;
                                if (drained < trash.len) break;
                            }
                            break :gather;
                        }

                        // HUP without IN means no more data is
                        // coming. Deliver and let the outer poll
                        // decide what to do.
                        if (pollfds[0].revents & posix.POLL.IN == 0)
                            break :gather;

                        continue :gather;
                    },

                    // The pty is closed. We're probably gracefully
                    // shutting down.
                    error.NotOpenForReading,
                    error.InputOutput,
                    => {
                        log.info("io gather exiting", .{});
                        fatal = true;
                        break :gather;
                    },

                    else => {
                        log.err("io gather error err={}", .{err});
                        unreachable;
                    },
                };

                // This happens on macOS instead of WouldBlock when the
                // child process dies. Deliver what we have and let the
                // outer poll detect HUP.
                if (n == 0) break :gather;

                total += n;

                // Each refill gap gets a fresh spin budget.
                spins = 0;
            }

            // Publish the batch (if any) to the parse stage and rotate
            // to the next buffer.
            if (total > 0) {
                pipeline.mutex.lockUncancelable(global.io());
                pipeline.lens[pipeline.head] = total;
                pipeline.head = (pipeline.head + 1) % buffer_count;
                pipeline.count += 1;
                pipeline.mutex.unlock(global.io());
                pipeline.batch_ready.signal(global.io());
            }

            if (fatal) return;

            // A full buffer means the stream is still hot, so go
            // claim the next buffer without an intervening poll.
            if (total == buffer_capacity) continue;

            // Wait for data. The idle fd is sliced off: the parse
            // stage only writes to it while we're bridging.
            _ = posix.poll(pollfds[0..2], -1) catch |err| {
                log.warn("poll failed on read thread, exiting early err={}", .{err});
                return;
            };

            // If our quit fd is set, we're done.
            if (pollfds[1].revents & posix.POLL.IN != 0) {
                log.info("read thread got quit signal", .{});
                return;
            }

            // If our pty fd is closed, then we're also done with our
            // read thread.
            if (pollfds[0].revents & posix.POLL.HUP != 0) {
                log.info("pty fd closed, read thread exiting", .{});
                return;
            }
        }
    }

    /// Clears the bridging flag armed before a bridge poll, closing
    /// the window in which the parse stage writes idle wakes.
    fn clearBridging(pipeline: *Pipeline) void {
        pipeline.mutex.lockUncancelable(global.io());
        defer pipeline.mutex.unlock(global.io());
        pipeline.bridging = false;
    }

    /// Sets the QoS class of the calling thread for the read pipeline
    /// (macOS only). Both pipeline threads feed content the user is
    /// actively watching, and at default QoS the scheduler may place
    /// them on efficiency cores with wakeup latencies that are large
    /// compared to the ~10us cadence of the pty producer/consumer
    /// dance. Measured on an M4 Max, this results in a 15% throughput
    /// difference (on the change, not 15% total).
    fn setQosClass() void {
        internal_os.macos.setQosClass(.user_initiated) catch |err| {
            log.warn("error setting QoS class err={}", .{err});
        };
    }

    /// Sets the fd to non-blocking mode. Returns false on failure.
    fn setNonblock(fd: posix.fd_t) bool {
        const flags = posix.system.fcntl(fd, posix.F.GETFL);
        if (flags == -1) {
            log.warn("read thread failed to get flags err=E{s}", .{@tagName(posix.errno(-1))});
            return false;
        }

        switch (posix.errno(posix.system.fcntl(
            fd,
            posix.F.SETFL,
            flags | @as(u32, @bitCast(posix.O{ .NONBLOCK = true })),
        ))) {
            .SUCCESS => {},
            else => |e| {
                log.warn("read thread failed to set flags err=E{s}", .{@tagName(e)});
                return false;
            },
        }
        return true;
    }

    /// The shutdown handshake between `threadExit` and the Windows
    /// reader thread. Lives on the Exec (not the thread data) because
    /// the reader is handed a pointer to it before the thread data
    /// exists.
    pub const Quit = struct {
        /// Set by threadExit to ask the reader to stop.
        stop: std.atomic.Value(bool) = .init(false),

        /// Set by the reader on its way out, so threadExit knows it no
        /// longer needs interrupting.
        done: std.atomic.Value(bool) = .init(false),

        pub fn request(self: *Quit) void {
            self.stop.store(true, .release);
        }

        pub fn requested(self: *const Quit) bool {
            return self.stop.load(.acquire);
        }

        pub fn ack(self: *Quit) void {
            self.done.store(true, .release);
        }

        pub fn acked(self: *const Quit) bool {
            return self.done.load(.acquire);
        }
    };

    /// The outcome of a single read in the Windows reader loop.
    const WindowsRead = union(enum) {
        /// Bytes for the terminal.
        data: []const u8,

        /// The read was interrupted by CancelIoEx, which only
        /// threadExit calls.
        aborted,

        /// Every writer closed the pipe.
        eof,

        /// Unrecoverable read error. Already logged.
        failed,
    };

    /// The Windows reader loop. Factored out of `threadMainWindows` so
    /// the shutdown handshake can be exercised without a real pty;
    /// `ops` supplies `read`, `process` and `quitRequested`.
    fn readLoopWindows(ops: anytype) void {
        while (true) {
            // A quit request can land while we are in `process`, when
            // there is no pending read for CancelIoEx to interrupt, so
            // look for one before every read rather than only after an
            // interrupted one. Otherwise the read we issue next blocks
            // until a writer goes away, which cannot happen while
            // threadExit is waiting on us.
            if (ops.quitRequested()) {
                log.info("read thread got quit signal", .{});
                return;
            }

            switch (ops.read()) {
                .data => |d| ops.process(d),

                // Only threadExit interrupts us, so the quit check at
                // the top of the loop is where this is acted on.
                .aborted => {},

                .eof, .failed => return,
            }
        }
    }

    /// Interrupt a reader blocked in a read until it acknowledges the
    /// quit request. Returns false if it never did.
    fn cancelUntilAcked(ops: anytype, max_attempts: usize) bool {
        // One interrupt is not enough: CancelIoEx cancels reads that are
        // already pending, and the reader may be parsing output rather
        // than reading. Repeat until one of the interrupts lands while it
        // is blocked, or it finishes on its own.
        for (0..max_attempts) |attempt| {
            if (ops.acked()) return true;
            ops.cancel();
            if (ops.acked()) return true;
            ops.wait(attempt);
        }

        return ops.acked();
    }

    /// How many interrupt attempts spin before we start sleeping between
    /// them. The reader normally acknowledges on the first attempt, and
    /// the case that needs a second one is a batch of output it is a few
    /// microseconds from finishing, so the first attempts hand the core
    /// over rather than paying a scheduler round trip.
    const cancel_yield_attempts = 8;

    /// How long to wait between the remaining interrupt attempts, and how
    /// many to make before giving up and joining anyway. The interval is
    /// a floor, not a period: without a raised timer resolution the
    /// scheduler rounds a 2 ms sleep up to a ~15.6 ms tick, so spending
    /// the whole budget blocks the IO thread for something like eight
    /// seconds, not one. The budget is diagnostic rather than a recovery
    /// mechanism: it exists to get the warning into the log, because the
    /// join that follows hangs outright in the only case that reaches
    /// the end of it.
    const cancel_interval_ms = 2;
    const cancel_max_attempts = 500;

    /// The real read surface for `readLoopWindows`.
    const WindowsReader = struct {
        fd: posix.fd_t,
        /// The pty's input, for the one reply this reader writes itself:
        /// conpty's startup DA1 (see conpty_handshake.zig).
        reply_fd: posix.fd_t,
        io: *termio.Termio,
        quit: *Quit,
        handshake: conpty_handshake.Handshake = .{},
        buf: [windows_read_capacity]u8 = undefined,

        fn read(self: *WindowsReader) WindowsRead {
            var n: windows.DWORD = 0;
            // The read starts at CARRY_MAX so the handshake can keep a
            // request prefix cut by a chunk seam in the head of this buffer,
            // held back from the parser until the next read resolves it
            // (see conpty_handshake.zig).
            const capacity: windows.DWORD = @intCast(self.buf.len - conpty_handshake.CARRY_MAX);
            if (windows.exp.kernel32.ReadFile(
                self.fd,
                self.buf[conpty_handshake.CARRY_MAX..].ptr,
                capacity,
                &n,
                null,
            ) == windows.FALSE) {
                const err = windows.GetLastError();
                switch (err) {
                    // CancelIoEx was called (threadExit signaling shutdown)
                    .OPERATION_ABORTED => return .aborted,

                    // All writers closed the write end of the pipe.
                    // The child has exited and the PTY output pipe is done.
                    .BROKEN_PIPE => {
                        log.info("io reader: pipe EOF (BROKEN_PIPE), child exited", .{});
                        return .eof;
                    },

                    else => {
                        // Any other error is unexpected. Log it and stop
                        // rather than hitting unreachable (which is UB in
                        // ReleaseFast and a panic in Debug).
                        log.err("io reader error err={}", .{err});
                        return .failed;
                    },
                }
            }

            if (n == 0) {
                // ReadFile succeeded with zero bytes: all writers have closed.
                log.info("io reader: zero-byte read, pipe EOF", .{});
                return .eof;
            }

            // conpty holds the child's first output until its startup DA1
            // is answered (forever, for a WSL child: #1268). Answer it here,
            // before the bytes reach the parser, rather than through the
            // parser's reply path, which needs the IO loop that may not be
            // running yet; the request leaves the stream so the parser does
            // not answer it a second time, and a prefix of it cut by the
            // read seam is held back with it (see conpty_handshake.zig).
            const filtered = self.handshake.filter(&self.buf, n);
            if (filtered.reply) writeHandshakeReply(self.reply_fd);
            return .{ .data = filtered.bytes };
        }

        fn process(self: *WindowsReader, data: []const u8) void {
            // A chunk that was only the handshake request is empty now.
            if (data.len == 0) return;
            @call(.always_inline, termio.Termio.processOutput, .{ self.io, data });

            // See threadMainPosix: hand the renderer state mutex
            // off if the renderer is waiting, since this loop
            // would otherwise starve it under heavy output.
            self.io.renderer_state.yieldToDemand(global.io());
        }

        fn quitRequested(self: *const WindowsReader) bool {
            return self.quit.requested();
        }
    };

    /// The real interrupt surface for `cancelUntilAcked`.
    const WindowsCancel = struct {
        fd: posix.fd_t,
        quit: *const Quit,

        /// A failure that is not NOT_FOUND will repeat on every attempt,
        /// so report it once instead of hundreds of times.
        reported: bool = false,

        fn cancel(self: *WindowsCancel) void {
            if (windows.exp.kernel32.CancelIoEx(self.fd, null) == windows.FALSE) {
                switch (windows.GetLastError()) {
                    // Nothing was pending, so the reader is either
                    // between reads or already done.
                    .NOT_FOUND => {},
                    else => |err| {
                        if (!self.reported) {
                            self.reported = true;
                            log.warn("error interrupting read thread err={}", .{err});
                        }
                    },
                }
            }
        }

        fn acked(self: *const WindowsCancel) bool {
            return self.quit.acked();
        }

        fn wait(_: *WindowsCancel, attempt: usize) void {
            if (attempt < cancel_yield_attempts) {
                std.Thread.yield() catch {};
                return;
            }

            std.Io.sleep(
                global.io(),
                .fromMilliseconds(cancel_interval_ms),
                .awake,
            ) catch {};
        }
    };

    /// Write conpty's startup DA1 reply to the pty's input from the reader
    /// thread. The input pipe is overlapped (the IO loop writes it through
    /// IOCP), so this write is overlapped too, waited on its own event. The
    /// event handle's low bit is set so the completion is NOT posted to the
    /// IO loop's completion port, which would receive a packet for an
    /// OVERLAPPED it never issued. Best effort: a failure is logged and
    /// leaves the parser's own answer to the next DA1 conpty sees, which is
    /// no worse than before.
    fn writeHandshakeReply(fd: posix.fd_t) void {
        const reply = conpty_handshake.DA1_REPLY;
        const event = windows.exp.kernel32.CreateEventW(
            null,
            windows.TRUE,
            windows.FALSE,
            null,
        ) orelse {
            log.warn("conpty handshake: no event for the DA1 reply err={}", .{windows.GetLastError()});
            return;
        };
        defer windows.CloseHandle(event);

        var ov = std.mem.zeroes(windows.OVERLAPPED);
        ov.hEvent = @ptrFromInt(@intFromPtr(event) | 1);
        if (windows.exp.kernel32.WriteFile(
            fd,
            reply.ptr,
            @intCast(reply.len),
            null,
            &ov,
        ) == windows.FALSE) {
            switch (windows.GetLastError()) {
                .IO_PENDING => {},
                else => |err| {
                    log.warn("conpty handshake: DA1 reply write failed err={}", .{err});
                    return;
                },
            }
        }

        // conpty reads its input continuously, so this is a few
        // microseconds; the bound only keeps a wedged pipe from parking
        // the reader. An abandoned write is cancelled and waited out,
        // because `ov` lives on this stack frame.
        switch (windows.exp.kernel32.WaitForSingleObject(event, 1000)) {
            windows.WAIT_OBJECT_0 => log.info("conpty handshake: answered the startup DA1", .{}),
            else => {
                _ = windows.exp.kernel32.CancelIoEx(fd, &ov);
                _ = windows.exp.kernel32.WaitForSingleObject(event, windows.INFINITE);
                log.warn("conpty handshake: DA1 reply did not complete within 1s; cancelled", .{});
            },
        }
    }

    fn threadMainWindows(
        fd: posix.fd_t,
        reply_fd: posix.fd_t,
        io: *termio.Termio,
        quit: posix.fd_t,
        quit_state: *Quit,
    ) void {
        // Always close our end of the pipe when we exit.
        defer internal_os.closePipeEnd(quit);

        // Stop threadExit from interrupting a thread that is on its way
        // out. Registered as a defer so it runs on every return path,
        // including the error ones, and never leaves threadExit spending
        // its whole budget on a reader that has already stopped.
        defer quit_state.ack();

        // Setup our crash metadata
        crash.sentry.thread_state = .{
            .type = .io,
            .surface = io.surface_mailbox.surface,
        };
        defer crash.sentry.thread_state = null;

        var reader: WindowsReader = .{
            .fd = fd,
            .reply_fd = reply_fd,
            .io = io,
            .quit = quit_state,
        };
        readLoopWindows(&reader);
    }
};

/// Builds the argv array for the process we should exec for the
/// configured command. This isn't as straightforward as it seems since
/// we deal with shell-wrapping, macOS login shells, etc.
///
/// The passwdpkg comptime argument is expected to have a single function
/// `get(Allocator)` that returns a passwd entry. This is used by macOS
/// to determine the username and home directory for the login shell.
/// It is unused on other platforms.
///
/// Memory ownership:
///
/// The allocator should be an arena, since the returned value may or
/// may not be allocated and args may or may not be allocated (or copied).
/// Pointers in the return value may point to pointers in the command
/// struct.
fn execCommand(
    alloc: Allocator,
    command: configpkg.Command,
    comptime passwdpkg: type,
    /// Configured UTF-8 console preamble policy; used only on Windows
    /// to gate UTF-8 preamble injection under ConPTY (the sole Windows
    /// transport). Ignored on other platforms. We keep the parameter
    /// concrete (rather than `void` off-Windows) so darwin/posix unit
    /// tests can keep passing `.auto` literally as a "don't care"
    /// argument; the function never reads it outside Windows-gated
    /// blocks.
    utf8_console: configpkg.Config.Utf8Console,
) (Allocator.Error || error{SystemError})![]const [:0]const u8 {
    // A direct command with no arguments has no program to execute and
    // every consumer of the result indexes argv[0]. Nothing should hand
    // us one, but we'd rather start a shell than spawn nothing.
    if (command == .direct and command.direct.len == 0) {
        log.warn("command has no arguments, falling back to basic shell", .{});

        // The comptime here is important to ensure the full slice
        // is put into the binary data and not the stack.
        return comptime switch (builtin.target.os.tag) {
            .windows => &.{"cmd.exe"},
            else => &.{"/bin/sh"},
        };
    }

    // If we're on macOS, we have to use `login(1)` to get all of
    // the proper environment variables set, a login shell, and proper
    // hushlogin behavior.
    if (comptime builtin.target.os.tag.isDarwin()) darwin: {
        const passwd = passwdpkg.get(alloc) catch |err| {
            log.warn("failed to read passwd, not using a login shell err={}", .{err});
            break :darwin;
        };

        const username = passwd.name orelse {
            log.warn("failed to get username, not using a login shell", .{});
            break :darwin;
        };

        const hush = if (passwd.home) |home| hush: {
            var dir = std.Io.Dir.openDirAbsolute(global.io(), home, .{}) catch |err| {
                log.warn(
                    "failed to open home dir, not checking for hushlogin err={}",
                    .{err},
                );
                break :hush false;
            };
            defer dir.close(global.io());

            break :hush if (dir.access(global.io(), ".hushlogin", .{})) true else |_| false;
        } else false;

        // If we made it this far we're going to start building
        // the actual command.
        var args: std.ArrayList([:0]const u8) = try .initCapacity(
            alloc,

            // This capacity is chosen based on what we'd need to
            // execute a shell command (very common). We can/will
            // grow if necessary for a longer command (uncommon).
            9,
        );
        defer args.deinit(alloc);

        // The reason for executing login this way is unclear. This
        // comment will attempt to explain but prepare for a truly
        // unhinged reality.
        //
        // The first major issue is that on macOS, a lot of users
        // put shell configurations in ~/.bash_profile instead of
        // ~/.bashrc (or equivalent for another shell). This file is only
        // loaded for a login shell so macOS users expect all their terminals
        // to be login shells. No other platform behaves this way and its
        // totally braindead but somehow the entire dev community on
        // macOS has cargo culted their way to this reality so we have to
        // do it...
        //
        // To get a login shell, you COULD just prepend argv0 with a `-`
        // but that doesn't fully work because `getlogin()` C API will
        // return the wrong value, SHELL won't be set, and various
        // other login behaviors that macOS users expect.
        //
        // The proper way is to use `login(1)`. But login(1) forces
        // the working directory to change to the home directory,
        // which we may not want. If we specify "-l" then we can avoid
        // this behavior but now the shell isn't a login shell.
        //
        // There is another issue: `login(1)` on macOS 14.3 and earlier
        // checked for ".hushlogin" in the working directory. This means
        // that if we specify "-l" then we won't get hushlogin honored
        // if its in the home directory (which is standard). To get
        // around this, we check for hushlogin ourselves and if present
        // specify the "-q" flag to login(1).
        //
        // So to get all the behaviors we want, we specify "-l" but
        // execute "bash" (which is built-in to macOS). We then use
        // the bash builtin "exec" to replace the process with a login
        // shell ("-l" on exec) with the command we really want.
        //
        // We use "bash" instead of other shells that ship with macOS
        // because as of macOS Sonoma, we found with a microbenchmark
        // that bash can `exec` into the desired command ~2x faster
        // than zsh.
        //
        // To figure out a lot of this logic I read the login.c
        // source code in the OSS distribution Apple provides for
        // macOS.
        //
        // Awesome.
        try args.append(alloc, "/usr/bin/login");
        if (hush) try args.append(alloc, "-q");
        try args.append(alloc, "-flp");
        try args.append(alloc, username);

        switch (command) {
            // Direct args can be passed directly to login, since
            // login uses execvp we don't need to worry about PATH
            // searching.
            .direct => |v| try args.appendSlice(alloc, v),

            .shell => |v| {
                // Use "exec" to replace the bash process with
                // our intended command so we don't have a parent
                // process hanging around.
                const cmd = try alloc.printSentinel(
                    "exec -l {s}",
                    .{v},
                    0,
                );

                // We execute bash with "--noprofile --norc" so that it doesn't
                // load startup files so that (1) our shell integration doesn't
                // break and (2) user configuration doesn't mess this process
                // up.
                try args.append(alloc, "/bin/bash");
                try args.append(alloc, "--noprofile");
                try args.append(alloc, "--norc");
                try args.append(alloc, "-c");
                try args.append(alloc, cmd);
            },
        }

        return try args.toOwnedSlice(alloc);
    }

    return switch (command) {
        // We need to clone the command since there's no guarantee the config remains valid.
        .direct => direct: {
            const cloned = (try command.clone(alloc)).direct;
            if (comptime builtin.target.os.tag == .windows) {
                break :direct try windows_command.prepareDirect(alloc, cloned, utf8_console);
            }
            break :direct cloned;
        },

        .shell => |v| shell: {
            if (comptime builtin.target.os.tag == .windows) {
                break :shell try windows_command.prepareShell(alloc, v, utf8_console);
            }

            // POSIX: wrap with `/bin/sh -c` so the shell handles argument
            // splitting, quoting, and expansion. On POSIX the extra sh
            // is usually optimized away via tail exec.
            var args: std.ArrayList([:0]const u8) = try .initCapacity(alloc, 4);
            defer args.deinit(alloc);
            try args.append(alloc, "/bin/sh");
            if (internal_os.isFlatpak()) try args.append(alloc, "-l");
            try args.append(alloc, "-c");
            try args.append(alloc, v);
            break :shell try args.toOwnedSlice(alloc);
        },
    };
}

/// Append a value to an environment variable such as PATH.
/// The returned value is always allocated so it must be freed.
fn appendEnv(
    alloc: Allocator,
    current: []const u8,
    value: []const u8,
) Allocator.Error![]u8 {
    // If there is no prior value, we return it as-is
    if (current.len == 0) return try alloc.dupe(u8, value);

    // Otherwise we must prefix.
    return try appendEnvAlways(alloc, current, value);
}

/// Always append value to environment, even when it is empty.
/// This is useful because some env vars (like MANPATH) want there
/// to be an empty prefix to preserve existing values.
///
/// The returned value is always allocated so it must be freed.
fn appendEnvAlways(
    alloc: Allocator,
    current: []const u8,
    value: []const u8,
) Allocator.Error![]u8 {
    return try alloc.print("{s}{c}{s}", .{
        current,
        std.fs.path.delimiter,
        value,
    });
}

/// Get information about the process(es) running within the backend. Returns
/// `null` if there was an error getting the information or the information is
/// not available on a particular platform.
pub fn getProcessInfo(self: *Exec, comptime info: ProcessInfo) ?ProcessInfo.Type(info) {
    return self.subprocess.getProcessInfo(info);
}

test "execCommand darwin: shell command" {
    if (comptime !builtin.target.os.tag.isDarwin()) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try execCommand(alloc, .{ .shell = "foo bar baz" }, struct {
        fn get(_: Allocator) !PasswdEntry {
            return .{
                .name = "testuser",
            };
        }
    }, .auto);

    try testing.expectEqual(8, result.len);
    try testing.expectEqualStrings(result[0], "/usr/bin/login");
    try testing.expectEqualStrings(result[1], "-flp");
    try testing.expectEqualStrings(result[2], "testuser");
    try testing.expectEqualStrings(result[3], "/bin/bash");
    try testing.expectEqualStrings(result[4], "--noprofile");
    try testing.expectEqualStrings(result[5], "--norc");
    try testing.expectEqualStrings(result[6], "-c");
    try testing.expectEqualStrings(result[7], "exec -l foo bar baz");
}

test "execCommand darwin: direct command" {
    if (comptime !builtin.target.os.tag.isDarwin()) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try execCommand(alloc, .{ .direct = &.{
        "foo",
        "bar baz",
    } }, struct {
        fn get(_: Allocator) !PasswdEntry {
            return .{
                .name = "testuser",
            };
        }
    }, .auto);

    try testing.expectEqual(5, result.len);
    try testing.expectEqualStrings(result[0], "/usr/bin/login");
    try testing.expectEqualStrings(result[1], "-flp");
    try testing.expectEqualStrings(result[2], "testuser");
    try testing.expectEqualStrings(result[3], "foo");
    try testing.expectEqualStrings(result[4], "bar baz");
}

test "execCommand: empty direct command" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try execCommand(
        alloc,
        .{ .direct = &.{} },
        struct {
            fn get(_: Allocator) !PasswdEntry {
                return .{ .name = "testuser" };
            }
        },
        .auto,
    );

    // Never empty: argv[0] is always read by the caller.
    try testing.expectEqual(1, result.len);
    try testing.expectEqualStrings(
        if (comptime builtin.target.os.tag == .windows) "cmd.exe" else "/bin/sh",
        result[0],
    );
}

test "execCommand: shell command, empty passwd" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try execCommand(
        alloc,
        .{ .shell = "foo bar baz" },
        struct {
            fn get(_: Allocator) !PasswdEntry {
                // Empty passwd entry means we can't construct a macOS
                // login command and falls back to POSIX behavior.
                return .{};
            }
        },
        .auto,
    );

    try testing.expectEqual(3, result.len);
    try testing.expectEqualStrings(result[0], "/bin/sh");
    try testing.expectEqualStrings(result[1], "-c");
    try testing.expectEqualStrings(result[2], "foo bar baz");
}

test "execCommand: shell command, error passwd" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try execCommand(
        alloc,
        .{ .shell = "foo bar baz" },
        struct {
            fn get(_: Allocator) !PasswdEntry {
                // Failed passwd entry means we can't construct a macOS
                // login command and falls back to POSIX behavior.
                return error.Fail;
            }
        },
        .auto,
    );

    try testing.expectEqual(3, result.len);
    try testing.expectEqualStrings(result[0], "/bin/sh");
    try testing.expectEqualStrings(result[1], "-c");
    try testing.expectEqualStrings(result[2], "foo bar baz");
}

test "execCommand: direct command, error passwd" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try execCommand(alloc, .{
        .direct = &.{
            "foo",
            "bar baz",
        },
    }, struct {
        fn get(_: Allocator) !PasswdEntry {
            // Failed passwd entry means we can't construct a macOS
            // login command and falls back to POSIX behavior.
            return error.Fail;
        }
    }, .auto);

    try testing.expectEqual(2, result.len);
    try testing.expectEqualStrings(result[0], "foo");
    try testing.expectEqualStrings(result[1], "bar baz");
}

test "execCommand: direct command, config freed" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var command_arena = ArenaAllocator.init(testing.allocator);
    const command_alloc = command_arena.allocator();
    const command = try (configpkg.Command{
        .direct = &.{
            "foo",
            "bar baz",
        },
    }).clone(command_alloc);

    const result = try execCommand(alloc, command, struct {
        fn get(_: Allocator) !PasswdEntry {
            // Failed passwd entry means we can't construct a macOS
            // login command and falls back to POSIX behavior.
            return error.Fail;
        }
    }, .auto);

    command_arena.deinit();

    try testing.expectEqual(2, result.len);
    try testing.expectEqualStrings(result[0], "foo");
    try testing.expectEqualStrings(result[1], "bar baz");
}

test "execCommand windows: bare cmd.exe resolves via COMSPEC" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try execCommand(
        alloc,
        .{ .shell = "cmd.exe" },
        struct {
            fn get(_: Allocator) !PasswdEntry {
                return .{};
            }
        },
        // utf8-console=never to disable the chcp preamble; this test
        // verifies COMSPEC resolution, not preamble injection.
        .never,
    );

    try testing.expectEqual(1, result.len);
    try testing.expectEqualStrings(try expectedCmdExeArg0(alloc), result[0]);
}

/// Helper for the Windows execCommand tests: what we expect `args[0]`
/// to be when the configured shell is the bare token "cmd.exe". The
/// production code at execCommand's shell-handling block resolves it
/// via %COMSPEC% when set, otherwise leaves the input unchanged -- so
/// the unset case returns "cmd.exe" literally, not a hard-coded path.
fn expectedCmdExeArg0(alloc: Allocator) Allocator.Error![]const u8 {
    return std.testing.environ.getAlloc(alloc, "COMSPEC") catch
        try alloc.dupe(u8, "cmd.exe");
}

test "execCommand windows: shell command, single token spawns directly" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // utf8-console=never disables the preamble injection (# 341) so this
    // test stays focused on what it's actually checking: shell-string
    // parsing.
    const result = try execCommand(
        alloc,
        .{ .shell = "pwsh.exe" },
        struct {
            fn get(_: Allocator) !PasswdEntry {
                return .{};
            }
        },
        .never,
    );

    // No cmd.exe /C wrapper: args[0] is the configured shell itself.
    try testing.expectEqual(1, result.len);
    try testing.expectEqualStrings("pwsh.exe", result[0]);
}

test "execCommand windows: shell command, args split without cmd wrap" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try execCommand(
        alloc,
        .{ .shell = "pwsh.exe -NoLogo -NoProfile" },
        struct {
            fn get(_: Allocator) !PasswdEntry {
                return .{};
            }
        },
        .never,
    );

    try testing.expectEqual(3, result.len);
    try testing.expectEqualStrings("pwsh.exe", result[0]);
    try testing.expectEqualStrings("-NoLogo", result[1]);
    try testing.expectEqualStrings("-NoProfile", result[2]);
}

test "execCommand windows: shell command, quoted path kept as one arg" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try execCommand(
        alloc,
        .{ .shell = "\"C:\\Program Files\\PowerShell\\7\\pwsh.exe\" -NoLogo" },
        struct {
            fn get(_: Allocator) !PasswdEntry {
                return .{};
            }
        },
        .never,
    );

    try testing.expectEqual(2, result.len);
    try testing.expectEqualStrings(
        "C:\\Program Files\\PowerShell\\7\\pwsh.exe",
        result[0],
    );
    try testing.expectEqualStrings("-NoLogo", result[1]);
}

test "execCommand windows: shell command with pipe falls back to cmd.exe" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // utf8-console=never disables the chcp prepend so this test stays
    // focused on cmd-wrap routing, not preamble injection (covered by
    // its own test).
    const result = try execCommand(
        alloc,
        .{ .shell = "dir | findstr foo" },
        struct {
            fn get(_: Allocator) !PasswdEntry {
                return .{};
            }
        },
        .never,
    );

    // Metachar present: wrap with cmd.exe /C so cmd handles the pipe.
    try testing.expectEqual(3, result.len);
    try testing.expect(std.mem.endsWith(u8, result[0], "cmd.exe"));
    try testing.expectEqualStrings("/C", result[1]);
    try testing.expectEqualStrings("dir | findstr foo", result[2]);
}

test "execCommand windows: shell command with redirect falls back to cmd.exe" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try execCommand(
        alloc,
        .{ .shell = "echo hi > out.txt" },
        struct {
            fn get(_: Allocator) !PasswdEntry {
                return .{};
            }
        },
        .never,
    );

    try testing.expectEqual(3, result.len);
    try testing.expect(std.mem.endsWith(u8, result[0], "cmd.exe"));
    try testing.expectEqualStrings("/C", result[1]);
    try testing.expectEqualStrings("echo hi > out.txt", result[2]);
}

test "execCommand windows: direct command is passed through unchanged" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try execCommand(
        alloc,
        .{ .direct = &.{
            "C:\\tools\\foo.exe",
            "arg with spaces",
        } },
        struct {
            fn get(_: Allocator) !PasswdEntry {
                return .{};
            }
        },
        .auto,
    );

    try testing.expectEqual(2, result.len);
    try testing.expectEqualStrings("C:\\tools\\foo.exe", result[0]);
    try testing.expectEqualStrings("arg with spaces", result[1]);
}

// UTF-8 preamble injection tests: assert the injection decision (when
// do we inject? on what shells?) and the argv shape (length + flag
// markers). The preamble's *content* is covered by `utf8Preamble` tests
// in os/windows_shell.zig.

fn testExecWindowsShell(
    alloc: Allocator,
    shell: [:0]const u8,
) ![]const [:0]const u8 {
    return try execCommand(
        alloc,
        .{ .shell = shell },
        struct {
            fn get(_: Allocator) !PasswdEntry {
                return .{};
            }
        },
        .auto,
    );
}

fn utf8FromUtf16LeBase64(alloc: Allocator, b64: []const u8) ![]u8 {
    const dec = std.base64.standard.Decoder;
    const n = try dec.calcSizeForSlice(b64);
    const bytes = try alloc.alloc(u8, n);
    defer alloc.free(bytes);
    try dec.decode(bytes, b64);
    const u16s = try alloc.alloc(u16, bytes.len / 2);
    defer alloc.free(u16s);
    for (u16s, 0..) |*u, i| u.* = std.mem.readInt(u16, bytes[i * 2 ..][0..2], .little);
    return std.unicode.utf16LeToUtf8Alloc(alloc, u16s);
}

test "execCommand windows: cmd.exe under auto mode gets cmd preamble" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const result = try testExecWindowsShell(alloc, "cmd.exe");

    // auto + cmd (console_api) → ConPTY → cmd preamble appended.
    try testing.expectEqual(@as(usize, 3), result.len);
    try testing.expectEqualStrings(try expectedCmdExeArg0(alloc), result[0]);
    try testing.expectEqualStrings("/K", result[1]);
    try testing.expectEqualStrings("chcp 65001 >nul", result[2]);
}

test "execCommand windows: pwsh under forced never mode gets pwsh preamble" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try testExecWindowsShell(arena.allocator(), "pwsh.exe");

    // never → ConPTY even for vt_aware shells. pwsh is identified as
    // the powershell family, so we inject the Console encoding setup.
    try testing.expectEqual(@as(usize, 4), result.len);
    try testing.expectEqualStrings("pwsh.exe", result[0]);
    try testing.expectEqualStrings("-NoExit", result[1]);
    try testing.expectEqualStrings("-Command", result[2]);
    try testing.expect(std.mem.indexOf(u8, result[3], "[Console]::OutputEncoding") != null);
}

test "execCommand windows: powershell 5.1 under auto mode gets pwsh preamble" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try testExecWindowsShell(arena.allocator(), "powershell.exe");

    // Windows PowerShell 5.1 is console_api → auto picks ConPTY → pwsh
    // preamble (same [Console]::*Encoding API as pwsh 7).
    try testing.expectEqual(@as(usize, 4), result.len);
    try testing.expectEqualStrings("powershell.exe", result[0]);
    try testing.expectEqualStrings("-NoExit", result[1]);
    try testing.expectEqualStrings("-Command", result[2]);
}

test "execCommand windows: unknown shell under ConPTY has no preamble" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try testExecWindowsShell(arena.allocator(), "my-custom.exe");

    // Unknown → no preamble even under forced ConPTY; we don't know
    // what syntax to inject.
    try testing.expectEqual(@as(usize, 1), result.len);
    try testing.expectEqualStrings("my-custom.exe", result[0]);
}

test "execCommand windows: vt-aware non-powershell (bash) under ConPTY has no preamble" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try testExecWindowsShell(arena.allocator(), "bash.exe");

    // bash et al. don't care about the Windows console CP; they decode
    // their own output.
    try testing.expectEqual(@as(usize, 1), result.len);
    try testing.expectEqualStrings("bash.exe", result[0]);
}

test "execCommand windows: utf8-console=never is a kill switch across transports" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // The preamble decision is owned by the utf8-console policy, not
    // the transport. `never` must mean "no preamble anywhere",
    // regardless of how transport resolves.
    const cmd_result = try execCommand(
        alloc,
        .{ .shell = "cmd.exe" },
        struct {
            fn get(_: Allocator) !PasswdEntry {
                return .{};
            }
        },
        .never,
    );
    try testing.expectEqual(@as(usize, 1), cmd_result.len);
    // %COMSPEC% resolution still happens here (transport-independent
    // shell-name handling); .never only suppresses preamble injection.
    try testing.expectEqualStrings(try expectedCmdExeArg0(alloc), cmd_result[0]);

    const pwsh_result = try execCommand(
        alloc,
        .{ .shell = "pwsh.exe" },
        struct {
            fn get(_: Allocator) !PasswdEntry {
                return .{};
            }
        },
        .never,
    );
    try testing.expectEqual(@as(usize, 1), pwsh_result.len);
    try testing.expectEqualStrings("pwsh.exe", pwsh_result[0]);
}

test "execCommand windows: cmd with existing /c arg wraps user script" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try testExecWindowsShell(arena.allocator(), "cmd.exe /c echo hi");

    // User's `/c` consumes "the rest of the command line", so we wrap
    // instead of appending: collapse the tail tokens back into one
    // script and prepend `chcp 65001 >nul && ` (see issue # 299).
    try testing.expectEqual(@as(usize, 3), result.len);
    try testing.expectEqualStrings("cmd.exe", result[0]);
    try testing.expectEqualStrings("/c", result[1]);
    try testing.expectEqualStrings("chcp 65001 >nul && echo hi", result[2]);
}

test "execCommand windows: cmd with existing /K arg wraps user script" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try testExecWindowsShell(
        arena.allocator(),
        "cmd.exe /K title UTF8",
    );

    // /K keeps the shell interactive after running the script; the
    // wrap still applies because cmd re-reads everything after /K as
    // one command line.
    try testing.expectEqual(@as(usize, 3), result.len);
    try testing.expectEqualStrings("cmd.exe", result[0]);
    try testing.expectEqualStrings("/K", result[1]);
    try testing.expectEqualStrings("chcp 65001 >nul && title UTF8", result[2]);
}

test "execCommand windows: pwsh with existing -Command wraps user script" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try testExecWindowsShell(
        arena.allocator(),
        "pwsh.exe -NoProfile -Command Write-Host",
    );

    // -Command consumes "the rest of the command line". We collapse
    // the user's tail tokens back into one script and prepend the
    // chcp + [Console]::*Encoding setup so their script runs UTF-8.
    try testing.expectEqual(@as(usize, 4), result.len);
    try testing.expectEqualStrings("pwsh.exe", result[0]);
    try testing.expectEqualStrings("-NoProfile", result[1]);
    try testing.expectEqualStrings("-Command", result[2]);
    try testing.expect(std.mem.startsWith(u8, result[3], "chcp 65001"));
    try testing.expect(std.mem.indexOf(u8, result[3], "[Console]::OutputEncoding") != null);
    try testing.expect(std.mem.indexOf(u8, result[3], "[Console]::InputEncoding") != null);
    try testing.expect(std.mem.endsWith(u8, result[3], "; Write-Host"));
}

test "execCommand windows: pwsh with multi-token -Command script is joined" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try testExecWindowsShell(
        arena.allocator(),
        "pwsh.exe -Command Write-Host hello world",
    );

    // pwsh joins remaining positional args after `-Command` into the
    // script; our wrap must match that behavior by space-joining the
    // tail before prepending the setup.
    try testing.expectEqual(@as(usize, 3), result.len);
    try testing.expectEqualStrings("pwsh.exe", result[0]);
    try testing.expectEqualStrings("-Command", result[1]);
    try testing.expect(std.mem.endsWith(u8, result[2], "; Write-Host hello world"));
}

test "execCommand windows: pwsh -Command script with spaces stays executable" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // A quoted -Command script collapses to a single tail token that
    // contains spaces (here a dot-source, the shape the PowerShell
    // shell-integration auto-inject produces). The wrap must keep it as
    // executable script text, NOT re-quote it into a string literal that
    // pwsh would print instead of run.
    const result = try testExecWindowsShell(
        arena.allocator(),
        "pwsh.exe -Command \". 'C:/x/ghostty.ps1'\"",
    );

    try testing.expectEqual(@as(usize, 3), result.len);
    try testing.expectEqualStrings("pwsh.exe", result[0]);
    try testing.expectEqualStrings("-Command", result[1]);
    // Tail kept verbatim after the UTF-8 setup; no wrapping double quotes.
    try testing.expect(std.mem.endsWith(u8, result[2], "; . 'C:/x/ghostty.ps1'"));
    try testing.expect(std.mem.indexOf(u8, result[2], "\". '") == null);
}

test "execCommand windows: pwsh -Command quoted path among tokens is not re-quoted" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // A quoted path among positional -Command tokens: the tokenizer strips
    // the quotes (as CommandLineToArgvW would before pwsh concatenates), so
    // the verbatim join must reproduce the unquoted form pwsh sees natively.
    // This is the one shape where pwsh (no re-quote) deliberately diverges
    // from the cmd /c path (which DOES re-quote).
    const result = try testExecWindowsShell(
        arena.allocator(),
        "pwsh.exe -Command Get-ChildItem \"C:\\Program Files\"",
    );

    try testing.expectEqual(@as(usize, 3), result.len);
    try testing.expectEqualStrings("-Command", result[1]);
    try testing.expect(std.mem.endsWith(u8, result[2], "; Get-ChildItem C:\\Program Files"));
    // No re-introduced double quotes anywhere in the pwsh script.
    try testing.expect(std.mem.indexOfScalar(u8, result[2], '"') == null);
}

test "execCommand windows: cmd /c with quoted path preserves quoting on wrap" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // The config tokenizer strips the outer quotes, giving us
    // ["cmd.exe", "/c", "dir", "C:\\Program Files"]. If we space-join
    // blindly, cmd would see `dir C:\Program Files` and break path
    // resolution. The wrap must re-quote args containing spaces so
    // cmd re-tokenizes into `dir "C:\Program Files"` on the inside.
    const result = try testExecWindowsShell(
        arena.allocator(),
        "cmd.exe /c dir \"C:\\Program Files\"",
    );

    try testing.expectEqual(@as(usize, 3), result.len);
    try testing.expectEqualStrings("cmd.exe", result[0]);
    try testing.expectEqualStrings("/c", result[1]);
    try testing.expectEqualStrings(
        "chcp 65001 >nul && dir \"C:\\Program Files\"",
        result[2],
    );
}

test "execCommand windows: cmd /c single quoted script is wrapped verbatim" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // The tokenizer strips the grouping quotes, so the whole script
    // arrives as ONE tail element (`-e cmd.exe /c "<script>"` lands the
    // same way after CommandLineToArgvW). That element IS the script:
    // re-quoting it would nest a second pair inside the one pair the
    // command-line builder wraps the script in, and cmd.exe would then
    // see the script's own quote at the start of the `&&`-right segment
    // and treat its redirection operators as literal text (#1184).
    // (No metacharacters here: a `>` would take the raw-string cmd.exe
    // wrapping path instead of this one; the argv-level tests below
    // cover the full repro shape.)
    const result = try testExecWindowsShell(
        arena.allocator(),
        "cmd.exe /c \"echo hi there\"",
    );

    try testing.expectEqual(@as(usize, 3), result.len);
    try testing.expectEqualStrings("cmd.exe", result[0]);
    try testing.expectEqualStrings("/c", result[1]);
    try testing.expectEqualStrings(
        "chcp 65001 >nul && echo hi there",
        result[2],
    );
}

test "execCommand windows: pwsh with -c short form wraps user script" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try testExecWindowsShell(
        arena.allocator(),
        "pwsh.exe -c Write-Host",
    );

    // `-c` is the unambiguous 2-letter short form of -Command; treat
    // it the same as the long form.
    try testing.expectEqual(@as(usize, 3), result.len);
    try testing.expectEqualStrings("pwsh.exe", result[0]);
    try testing.expectEqualStrings("-c", result[1]);
    try testing.expect(std.mem.endsWith(u8, result[2], "; Write-Host"));
}

test "execCommand windows: pwsh with -File leaves args untouched" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try testExecWindowsShell(
        arena.allocator(),
        "pwsh.exe -File C:\\scripts\\my.ps1",
    );

    // We can't safely rewrite a user-supplied script file. Leave argv
    // intact; a log.debug tells operators why the preamble was
    // skipped. Users who need UTF-8 in -File scripts set
    // [Console]::OutputEncoding themselves (documented in issue # 299).
    try testing.expectEqual(@as(usize, 3), result.len);
    try testing.expectEqualStrings("pwsh.exe", result[0]);
    try testing.expectEqualStrings("-File", result[1]);
    try testing.expectEqualStrings("C:\\scripts\\my.ps1", result[2]);
}

test "execCommand windows: pwsh -EncodedCommand gets preamble injected end-to-end" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // The value is base64 UTF-16LE of "Write-Host hi" (no first-statement
    // construct). Use an explicit .always policy so this is deterministic
    // regardless of the test host's ANSI codepage.
    const result = try execCommand(
        alloc,
        .{ .shell = "pwsh.exe -EncodedCommand VwByAGkAdABlAC0ASABvAHMAdAAgAGgAaQA=" },
        struct {
            fn get(_: Allocator) !PasswdEntry {
                return .{};
            }
        },
        .always,
    );

    // The .shell path tokenizes, spawns pwsh directly, and routes through
    // maybeInjectUtf8Preamble -> wrapEncodedCommand: the encoded value is
    // re-encoded as prefix ++ original script.
    try testing.expectEqual(@as(usize, 3), result.len);
    try testing.expectEqualStrings("pwsh.exe", result[0]);
    try testing.expectEqualStrings("-EncodedCommand", result[1]);
    const decoded = try utf8FromUtf16LeBase64(alloc, result[2]);
    const prefix = internal_os.windows_shell.Preamble.pwsh.prefix();
    try testing.expect(std.mem.startsWith(u8, decoded, prefix));
    try testing.expect(std.mem.endsWith(u8, decoded, "Write-Host hi"));
}

test "execCommand windows: pwsh with trailing -Command (no script) leaves args untouched" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try testExecWindowsShell(
        arena.allocator(),
        "pwsh.exe -Command",
    );

    // No tail after `-Command`: fabricating one would change whatever
    // pwsh does by default with a bare flag. Keep argv intact.
    try testing.expectEqual(@as(usize, 2), result.len);
    try testing.expectEqualStrings("pwsh.exe", result[0]);
    try testing.expectEqualStrings("-Command", result[1]);
}

test "execCommand windows: cmd with trailing /c (no script) leaves args untouched" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try testExecWindowsShell(arena.allocator(), "cmd.exe /c");

    try testing.expectEqual(@as(usize, 2), result.len);
    try testing.expectEqualStrings("cmd.exe", result[0]);
    try testing.expectEqualStrings("/c", result[1]);
}

test "execCommand windows: pwsh -Command with param() is left untouched" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // Prepending `[Console]::...; ` would demote the param() block out
    // of first-statement position and break pwsh's parse. The skip
    // branch is preferred: user keeps their script, we log why the
    // preamble was not injected.
    //
    // We build argv directly because the string-shell path triggers
    // `windowsShellNeedsCmdWrapping` on `(` / `)` and would re-route
    // through cmd.exe, which is a separate code path with its own
    // chcp prepend (covered by other tests).
    const result = try execCommand(
        arena.allocator(),
        .{ .direct = &.{
            "pwsh.exe",
            "-Command",
            "param($x) Write-Host $x",
        } },
        struct {
            fn get(_: Allocator) !PasswdEntry {
                return .{};
            }
        },
        .auto,
    );

    try testing.expectEqual(@as(usize, 3), result.len);
    try testing.expectEqualStrings("pwsh.exe", result[0]);
    try testing.expectEqualStrings("-Command", result[1]);
    try testing.expectEqualStrings("param($x) Write-Host $x", result[2]);
}

test "execCommand windows: pwsh -Command with #requires is left untouched" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // `#requires -Version 7` must be the first non-comment/non-blank
    // line; prepending `[Console]::...; ` silently demotes it to a
    // plain comment.
    const result = try testExecWindowsShell(
        arena.allocator(),
        "pwsh.exe -Command \"#requires -Version 7\"",
    );

    try testing.expectEqual(@as(usize, 3), result.len);
    try testing.expectEqualStrings("pwsh.exe", result[0]);
    try testing.expectEqualStrings("-Command", result[1]);
    try testing.expectEqualStrings("#requires -Version 7", result[2]);
}

test "execCommand windows: pwsh -Command with leading scriptblock is left untouched" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // `-Command "{ Get-Date }"` is unusual but legal; prepending our
    // setup would turn the scriptblock into a discarded literal value
    // rather than something that executes.
    const result = try testExecWindowsShell(
        arena.allocator(),
        "pwsh.exe -Command \"{ Get-Date }\"",
    );

    try testing.expectEqual(@as(usize, 3), result.len);
    try testing.expectEqualStrings("pwsh.exe", result[0]);
    try testing.expectEqualStrings("-Command", result[1]);
    try testing.expectEqualStrings("{ Get-Date }", result[2]);
}

test "execCommand windows: pwsh -Command with leading whitespace + param is left untouched" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // Detection must trim leading whitespace, otherwise a formatted
    // `-Command "  param(...)"` silently regresses. Use direct argv
    // so `(`/`)` don't route through the cmd-wrap path.
    const result = try execCommand(
        arena.allocator(),
        .{ .direct = &.{
            "pwsh.exe",
            "-Command",
            "  param($x) 'ok'",
        } },
        struct {
            fn get(_: Allocator) !PasswdEntry {
                return .{};
            }
        },
        .auto,
    );

    try testing.expectEqual(@as(usize, 3), result.len);
    try testing.expectEqualStrings("pwsh.exe", result[0]);
    try testing.expectEqualStrings("-Command", result[1]);
    try testing.expectEqualStrings("  param($x) 'ok'", result[2]);
}

test "execCommand windows: pwsh with benign args gets appended preamble" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try testExecWindowsShell(arena.allocator(), "pwsh.exe -NoProfile");

    // -NoProfile doesn't conflict with -Command, so we append the
    // preamble after the user's flags.
    try testing.expectEqual(@as(usize, 5), result.len);
    try testing.expectEqualStrings("pwsh.exe", result[0]);
    try testing.expectEqualStrings("-NoProfile", result[1]);
    try testing.expectEqualStrings("-NoExit", result[2]);
    try testing.expectEqualStrings("-Command", result[3]);
}

test "execCommand windows: cmd-wrap path (pipes) gets chcp prepended to /C script" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try testExecWindowsShell(arena.allocator(), "dir | findstr foo");

    // Metachars force a cmd.exe /C wrap (existing behavior). The
    // preamble goes *inside* the /C string so the whole pipeline runs
    // in the same UTF-8 codepage.
    try testing.expectEqual(@as(usize, 3), result.len);
    try testing.expect(std.mem.endsWith(u8, result[0], "cmd.exe"));
    try testing.expectEqualStrings("/C", result[1]);
    try testing.expectEqualStrings("chcp 65001 >nul && dir | findstr foo", result[2]);
}

test "execCommand windows: direct command for cmd.exe gets cmd preamble" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const result = try execCommand(
        arena.allocator(),
        .{ .direct = &.{"cmd.exe"} },
        struct {
            fn get(_: Allocator) !PasswdEntry {
                return .{};
            }
        },
        .auto,
    );

    try testing.expectEqual(@as(usize, 3), result.len);
    try testing.expectEqualStrings("cmd.exe", result[0]);
    try testing.expectEqualStrings("/K", result[1]);
    try testing.expectEqualStrings("chcp 65001 >nul", result[2]);
}

test "execCommand windows: direct command for pwsh under never gets pwsh preamble" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const result = try execCommand(
        arena.allocator(),
        .{ .direct = &.{ "pwsh.exe", "-NoLogo" } },
        struct {
            fn get(_: Allocator) !PasswdEntry {
                return .{};
            }
        },
        .auto,
    );

    try testing.expectEqual(@as(usize, 5), result.len);
    try testing.expectEqualStrings("pwsh.exe", result[0]);
    try testing.expectEqualStrings("-NoLogo", result[1]);
    try testing.expectEqualStrings("-NoExit", result[2]);
    try testing.expectEqualStrings("-Command", result[3]);
}

test "execCommand windows: pwsh.exe under auto/auto gets pwsh preamble (regression for #341)" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // Under ConPTY (the sole Windows transport) pwsh still needs the
    // preamble (see maybeInjectUtf8Preamble), so the user sees
    // `chcp 65001` + `[Console]::OutputEncoding = UTF8` applied at
    // startup.
    const result = try execCommand(
        alloc,
        .{ .shell = "pwsh.exe" },
        struct {
            fn get(_: Allocator) !PasswdEntry {
                return .{};
            }
        },
        .auto, // utf8_console - non-CJK ACP resolves to .always
    );

    // Expect: ["pwsh.exe", "-NoExit", "-Command", "<UTF-8 setup script>"]
    // The exact suffix string is owned by windows_shell.suffix(.pwsh);
    // assert structural shape, not the literal script text (which may
    // evolve).
    try testing.expect(result.len >= 4);
    try testing.expectEqualStrings(result[0], "pwsh.exe");
    try testing.expectEqualStrings(result[1], "-NoExit");
    try testing.expectEqualStrings(result[2], "-Command");
    // Script text contains both chcp and OutputEncoding setup.
    try testing.expect(std.mem.indexOf(u8, result[3], "chcp") != null);
    try testing.expect(std.mem.indexOf(u8, result[3], "OutputEncoding") != null);
}

test "execCommand windows: pwsh.exe under utf8-console=never returns args unchanged" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try execCommand(
        alloc,
        .{ .shell = "pwsh.exe" },
        struct {
            fn get(_: Allocator) !PasswdEntry {
                return .{};
            }
        },
        .never, // utf8_console - kill switch
    );

    try testing.expectEqual(@as(usize, 1), result.len);
    try testing.expectEqualStrings(result[0], "pwsh.exe");
}

test "execCommand windows: bash.exe never gets a preamble (Preamble.none guard)" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try execCommand(
        alloc,
        .{ .shell = "bash.exe" },
        struct {
            fn get(_: Allocator) !PasswdEntry {
                return .{};
            }
        },
        .always, // even with always, bash should be untouched
    );

    try testing.expectEqual(@as(usize, 1), result.len);
    try testing.expectEqualStrings(result[0], "bash.exe");
}

test "ReadThread windows: a quit request during output processing stops the loop" {
    const testing = std.testing;

    // Models the shutdown race. The reader is inside processOutput when
    // threadExit asks it to quit, so CancelIoEx finds no pending read to
    // cancel and the reader is never interrupted. Its next read then has
    // nothing to return and nothing to break it: the pty write end stays
    // open until the pseudoconsole is closed, which only happens after
    // the join this loop is holding up.
    const Ops = struct {
        quit: bool = false,
        reads: usize = 0,
        processed: usize = 0,
        blocked: bool = false,

        fn read(self: *@This()) ReadThread.WindowsRead {
            self.reads += 1;
            if (self.reads == 1) return .{ .data = "hello" };

            // A read issued after the quit request would block forever.
            // Record it and unwind so the test can report instead of hang.
            self.blocked = true;
            return .failed;
        }

        fn process(self: *@This(), data: []const u8) void {
            self.processed += data.len;
            self.quit = true;
        }

        fn quitRequested(self: *const @This()) bool {
            return self.quit;
        }
    };

    var ops: Ops = .{};
    ReadThread.readLoopWindows(&ops);

    try testing.expect(!ops.blocked);
    try testing.expectEqual(@as(usize, 5), ops.processed);
    try testing.expectEqual(@as(usize, 1), ops.reads);
}

test "ReadThread windows: an interrupted read without a quit request keeps reading" {
    const testing = std.testing;

    // CancelIoEx is only called on shutdown, but a spurious abort must
    // not silently drop the rest of the child's output.
    const Ops = struct {
        reads: usize = 0,
        processed: usize = 0,

        fn read(self: *@This()) ReadThread.WindowsRead {
            self.reads += 1;
            return switch (self.reads) {
                1 => .aborted,
                2 => .{ .data = "hi" },
                else => .eof,
            };
        }

        fn process(self: *@This(), data: []const u8) void {
            self.processed += data.len;
        }

        fn quitRequested(_: *const @This()) bool {
            return false;
        }
    };

    var ops: Ops = .{};
    ReadThread.readLoopWindows(&ops);

    try testing.expectEqual(@as(usize, 3), ops.reads);
    try testing.expectEqual(@as(usize, 2), ops.processed);
}

test "ReadThread windows: the reader is interrupted until it acknowledges" {
    const testing = std.testing;

    // The reader only acknowledges once one of the interrupts lands while
    // it is actually blocked in a read, so a single CancelIoEx is not
    // enough.
    const Ops = struct {
        cancels: usize = 0,
        waits: usize = 0,
        ack_after: usize,

        fn cancel(self: *@This()) void {
            self.cancels += 1;
        }

        fn acked(self: *const @This()) bool {
            return self.cancels >= self.ack_after;
        }

        fn wait(self: *@This(), _: usize) void {
            self.waits += 1;
        }
    };

    var ops: Ops = .{ .ack_after = 3 };
    try testing.expect(ReadThread.cancelUntilAcked(&ops, 500));
    try testing.expectEqual(@as(usize, 3), ops.cancels);

    // A reader that never acknowledges must not spin forever.
    var stuck: Ops = .{ .ack_after = std.math.maxInt(usize) };
    try testing.expect(!ReadThread.cancelUntilAcked(&stuck, 4));
    try testing.expectEqual(@as(usize, 4), stuck.cancels);
}

test "ReadThread windows: a blocked real read is interrupted and decoded" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;

    // The loops above run on fakes; this runs the two syscall wrappers
    // they stand in for. An anonymous pipe with an idle writer parks a
    // reader in ReadFile the same way an idle pty does, so the only way
    // out is an interrupt from the thread calling threadExit.
    var read_end: windows.HANDLE = undefined;
    var write_end: windows.HANDLE = undefined;
    if (windows.exp.kernel32.CreatePipe(
        &read_end,
        &write_end,
        null,
        0,
    ) == windows.FALSE) return error.CreatePipeFailed;
    defer windows.CloseHandle(read_end);
    var write_open = true;
    defer if (write_open) windows.CloseHandle(write_end);

    var quit: ReadThread.Quit = .{};

    // Wraps the real reader so the test can see which outcome each read
    // decoded, and when the thread is parked in one.
    const Ops = struct {
        inner: ReadThread.WindowsReader,
        in_read: std.atomic.Value(bool) = .init(false),
        aborts: usize = 0,

        fn threadMain(self: *@This()) void {
            defer self.inner.quit.ack();
            ReadThread.readLoopWindows(self);
        }

        fn read(self: *@This()) ReadThread.WindowsRead {
            self.in_read.store(true, .release);
            const result = self.inner.read();
            switch (result) {
                .aborted => self.aborts += 1,
                else => {},
            }
            return result;
        }

        fn process(_: *@This(), _: []const u8) void {
            // Nobody writes to the pipe, so no read returns data and the
            // reader's terminal pointer is never followed.
            unreachable;
        }

        fn quitRequested(self: *const @This()) bool {
            return self.inner.quitRequested();
        }
    };

    var ops: Ops = .{
        .inner = .{
            .fd = read_end,
            // No read returns data, so the handshake reply is never written.
            .reply_fd = write_end,
            .io = undefined,
            .quit = &quit,
        },
    };

    var cancel: ReadThread.WindowsCancel = .{
        .fd = read_end,
        .quit = &quit,
    };

    // No read has been issued yet, so this is the NOT_FOUND path. It has
    // to be swallowed, and must not be mistaken for an acknowledgement.
    cancel.cancel();
    try testing.expect(!cancel.acked());

    const thread = try std.Thread.spawn(.{}, Ops.threadMain, .{&ops});

    // The reader issues its first read as its first act, so this parks
    // for microseconds in a healthy run. The deadline bounds two
    // regressions: the thread gone before reading (past it the cancel
    // cannot be acked, the join is free, and the assertions below name
    // what never happened), and the thread never arriving at all. It
    // does NOT bound a thread wedged alive before its first read: the
    // EOF escape below can only release a reader that reaches ReadFile,
    // so that shape still hangs in the join, exactly as it did before
    // this guard existed.
    const read_from: std.Io.Timestamp = .now(global.io(), .awake);
    while (!ops.in_read.load(.acquire)) {
        if (read_from.durationTo(.now(global.io(), .awake)).toMilliseconds() > 10 * std.time.ms_per_s) break;
        std.Thread.yield() catch {};
    }

    quit.request();
    const acked = ReadThread.cancelUntilAcked(
        &cancel,
        ReadThread.cancel_max_attempts,
    );

    // A failing assertion must not hang the suite in join(), so if the
    // interrupt never landed give the reader the EOF it would otherwise
    // wait for forever.
    if (!acked) {
        windows.CloseHandle(write_end);
        write_open = false;
    }
    thread.join();
    try testing.expect(acked);

    // The read that was parked came back as OPERATION_ABORTED rather
    // than an error or a spurious EOF, and the loop then saw the quit.
    try testing.expect(ops.aborts >= 1);
}

test "ReadThread windows: conpty's startup DA1 is answered on the pty input and kept from the parser" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;

    // #1268: a pane must answer the bundled conpty's startup DA1 itself,
    // before the parser is reachable. Real pipes in the
    // shapes the pty uses: an anonymous pipe for conpty's output, and an
    // overlapped named pipe for its input, which is what makes the reply
    // write overlapped.
    var out_read: windows.HANDLE = undefined;
    var out_write: windows.HANDLE = undefined;
    if (windows.exp.kernel32.CreatePipe(
        &out_read,
        &out_write,
        null,
        0,
    ) == windows.FALSE) return error.CreatePipeFailed;
    defer windows.CloseHandle(out_read);
    defer windows.CloseHandle(out_write);

    var name_buf: [128]u8 = undefined;
    var name_buf_w: [128]u16 = undefined;
    const name = try std.mem.print(
        &name_buf,
        "\\\\.\\pipe\\LOCAL\\ghostty-test-handshake-{d}",
        .{windows.GetCurrentProcessId()},
    );
    const name_w_len = try std.unicode.utf8ToUtf16Le(&name_buf_w, name);
    name_buf_w[name_w_len] = 0;
    const name_w = name_buf_w[0..name_w_len :0];

    const in_write = windows.exp.kernel32.CreateNamedPipeW(
        name_w.ptr,
        windows.PIPE_ACCESS_OUTBOUND |
            windows.FILE_FLAG_FIRST_PIPE_INSTANCE |
            windows.FILE_FLAG_OVERLAPPED,
        windows.PIPE_TYPE_BYTE,
        1,
        4096,
        4096,
        0,
        null,
    );
    if (in_write == windows.INVALID_HANDLE_VALUE) return error.CreateNamedPipeFailed;
    defer windows.CloseHandle(in_write);
    const in_read = windows.exp.kernel32.CreateFileW(
        name_w.ptr,
        windows.GENERIC_READ,
        0,
        null,
        windows.OPEN_EXISTING,
        windows.FILE_ATTRIBUTE_NORMAL,
        null,
    );
    if (in_read == windows.INVALID_HANDLE_VALUE) return error.CreateFileFailed;
    defer windows.CloseHandle(in_read);

    var quit: ReadThread.Quit = .{};
    var reader: ReadThread.WindowsReader = .{
        .fd = out_read,
        .reply_fd = in_write,
        // read() never follows it; only process() does, and it is not
        // called here.
        .io = undefined,
        .quit = &quit,
    };

    // What conpty 1.25 writes first, as a probe recorded it.
    const preamble = "\x1b[1t\x1b[c\x1b[?1004h\x1b[?9001h";
    var written: windows.DWORD = 0;
    try testing.expect(windows.exp.kernel32.WriteFile(
        out_write,
        preamble,
        preamble.len,
        &written,
        null,
    ) != windows.FALSE);

    // The parser gets everything but the request...
    switch (reader.read()) {
        .data => |d| try testing.expectEqualStrings("\x1b[1t\x1b[?1004h\x1b[?9001h", d),
        else => return error.TestUnexpectedResult,
    }

    // ...and conpty gets the reply on its input, already written by the
    // time read() returned.
    var reply_buf: [64]u8 = undefined;
    var got: windows.DWORD = 0;
    try testing.expect(windows.exp.kernel32.ReadFile(
        in_read,
        &reply_buf,
        reply_buf.len,
        &got,
        null,
    ) != windows.FALSE);
    try testing.expectEqualStrings(conpty_handshake.DA1_REPLY, reply_buf[0..got]);

    // Answered once: a DA1 the child asks later is the parser's.
    const later = "$ \x1b[c";
    try testing.expect(windows.exp.kernel32.WriteFile(
        out_write,
        later,
        later.len,
        &written,
        null,
    ) != windows.FALSE);
    switch (reader.read()) {
        .data => |d| try testing.expectEqualStrings(later, d),
        else => return error.TestUnexpectedResult,
    }

    // The same handshake on a pty whose preamble arrived in two reads. A pipe
    // read returns what is available, not what a write produced, so the
    // request can straddle the seam; the reader has to carry the partial
    // prefix, or conpty waits out its timeout and the pane sits blank. The
    // cut-off introducer is held back rather than handed to the parser: a
    // dangling `ESC [` would eat the next chunk's first byte as a sequence
    // final unless the child's output opened with an ESC.
    var split: ReadThread.WindowsReader = .{
        .fd = out_read,
        .reply_fd = in_write,
        .io = undefined,
        .quit = &quit,
    };

    const head = "\x1b[1t\x1b[";
    try testing.expect(windows.exp.kernel32.WriteFile(
        out_write,
        head,
        head.len,
        &written,
        null,
    ) != windows.FALSE);
    switch (split.read()) {
        .data => |d| try testing.expectEqualStrings("\x1b[1t", d),
        else => return error.TestUnexpectedResult,
    }

    const rest = "c\x1b[?1004h";
    try testing.expect(windows.exp.kernel32.WriteFile(
        out_write,
        rest,
        rest.len,
        &written,
        null,
    ) != windows.FALSE);
    switch (split.read()) {
        .data => |d| try testing.expectEqualStrings("\x1b[?1004h", d),
        else => return error.TestUnexpectedResult,
    }

    // The reply for the straddled request is on the input pipe too, written
    // before the second read() returned.
    try testing.expect(windows.exp.kernel32.ReadFile(
        in_read,
        &reply_buf,
        reply_buf.len,
        &got,
        null,
    ) != windows.FALSE);
    try testing.expectEqualStrings(conpty_handshake.DA1_REPLY, reply_buf[0..got]);
}

test "init frees the env when it fails" {
    const testing = std.testing;

    var config = try configpkg.Config.default(testing.allocator);
    defer config.deinit();

    const Run = struct {
        fn initWithEnv(alloc: Allocator, cfg: *const configpkg.Config) !void {
            var env: EnvMap = .init(alloc);
            {
                errdefer env.deinit();
                try env.put("HOME", "/home/ghostty");
                try env.put("SHELL", "/bin/sh");
            }

            // The env is not freed here once init has it: the failing
            // allocator reports it as a leak unless init freed it.
            var exec = try init(alloc, .{
                .env = env,
                .resources_dir = null,
                .term = "xterm-ghostty",
                .rt_pre_exec_info = .init(cfg),
                .rt_post_fork_info = .init(cfg),
            });
            exec.deinit();
        }
    };

    // Fail each allocation in turn, while building the env and inside init,
    // as std.testing.checkAllAllocationFailures does. That function cannot
    // be used directly: init deliberately falls back to a basic shell when
    // building the command fails, so some runs succeed despite the failure.
    // Every run must still free all it allocated.
    const count = count: {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{});
        try Run.initWithEnv(failing.allocator(), &config);
        break :count failing.alloc_index;
    };
    for (0..count) |fail_index| {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{
            .fail_index = fail_index,
        });
        Run.initWithEnv(failing.allocator(), &config) catch |err| switch (err) {
            error.OutOfMemory => {},
            else => return err,
        };
        try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "RestartSpec.init frees a partially built spec on every allocation failure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var env: configpkg.RepeatableStringMap = .{};
    try env.parseCLI(arena.allocator(), "A=B");
    var argv = [_][:0]const u8{ "one", "two" };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(
            alloc: std.mem.Allocator,
            args: []const [:0]const u8,
            env_override: configpkg.RepeatableStringMap,
        ) !void {
            var spec = try RestartSpec.init(alloc, .{
                .command = .{ .direct = args },
                .working_directory = "/work",
                .resources_dir = "/res",
                .env_override = env_override,
                .term = "xterm-256color",
                .rt_pre_exec_info = undefined,
                .rt_post_fork_info = undefined,
            });
            spec.deinit(alloc);
        }
    }.run, .{ argv[0..], env });
}

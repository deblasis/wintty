//! The Windows pty reader: its read loop, the shutdown handshake it answers,
//! and the one reply it writes itself.
//!
//! Three pieces that only make sense together:
//!
//!   - `readLoopWindows` drives a reader through an injected `ops` (read,
//!     process, quitRequested) and checks for a quit request before every
//!     read, because a request can land while the reader is in `process`,
//!     where there is no pending read for CancelIoEx to interrupt.
//!   - `cancelUntilAcked` is the other side: it keeps re-issuing the cancel
//!     until the reader acknowledges, since one cancel only reaches a read
//!     that is already pending.
//!   - `WindowsReader` is the real read surface: ReadFile on the pty's
//!     output, with conpty's startup DA1 answered on the pty's input before
//!     the bytes reach the parser (see conpty_handshake.zig).
//!
//! The thread's lifecycle — spawning it and the `defer` that acknowledges
//! on every exit path — stays with the caller in Exec.zig.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const global = @import("../global.zig");
const conpty_handshake = @import("conpty_handshake.zig");
const internal_os = @import("../os/main.zig");
const termio = @import("../termio.zig");
const windows = internal_os.windows;

const log = std.log.scoped(.io_exec);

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
pub const WindowsRead = union(enum) {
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
pub fn readLoopWindows(ops: anytype) void {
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
pub fn cancelUntilAcked(ops: anytype, max_attempts: usize) bool {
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
pub const cancel_max_attempts = 500;

/// Read buffer size for the Windows serial loop. ConPTY has no analogue
/// of the ~1 KiB pty read cap on macOS/Linux: measured against both the
/// in-box conhost and the bundled OpenConsole pair, a read this size
/// returns 46-65 KiB per call under bulk output, so a 1 KiB buffer only
/// multiplied ReadFile calls, terminal lock acquisitions, and render
/// wakeups 45-63x for the same stream. Throughput doesn't change either
/// way; ConPTY's own VT rendering caps it well below what either buffer
/// size can drain.
///
/// Deliberately equal to the POSIX gather pipeline's `buffer_capacity`
/// (64 KiB, in Exec.zig) so one batch bounds terminal lock hold time the
/// same on every platform. If that pipeline ever retunes its const for
/// gather-specific reasons, revisit this value independently.
const windows_read_capacity = 64 * 1024;

/// The real read surface for `readLoopWindows`.
pub const WindowsReader = struct {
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
pub const WindowsCancel = struct {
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

        fn read(self: *@This()) WindowsRead {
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
    readLoopWindows(&ops);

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

        fn read(self: *@This()) WindowsRead {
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
    readLoopWindows(&ops);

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
    try testing.expect(cancelUntilAcked(&ops, 500));
    try testing.expectEqual(@as(usize, 3), ops.cancels);

    // A reader that never acknowledges must not spin forever.
    var stuck: Ops = .{ .ack_after = std.math.maxInt(usize) };
    try testing.expect(!cancelUntilAcked(&stuck, 4));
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

    var quit: Quit = .{};

    // Wraps the real reader so the test can see which outcome each read
    // decoded, and when the thread is parked in one.
    const Ops = struct {
        inner: WindowsReader,
        in_read: std.atomic.Value(bool) = .init(false),
        aborts: usize = 0,

        fn threadMain(self: *@This()) void {
            defer self.inner.quit.ack();
            readLoopWindows(self);
        }

        fn read(self: *@This()) WindowsRead {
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

    var cancel: WindowsCancel = .{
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
    const acked = cancelUntilAcked(
        &cancel,
        cancel_max_attempts,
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

    var quit: Quit = .{};
    var reader: WindowsReader = .{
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
    var split: WindowsReader = .{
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

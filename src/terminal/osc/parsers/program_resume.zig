//! OSC 7577: Program Resume Protocol
//!
//! Specification: https://www.superlogical.com/rex/docs/build/program-resume
//!
//! A program uses this protocol to tell the terminal which command brings
//! it back after a restart. Each report is a list of `key=value` pairs
//! separated by colons, and the last one is a hash called the `mac`:
//!
//! ```
//! ESC ] 7577 ; pid=74877:time=1795543200:argv=bnZpbQ==:mac=c651... ESC \
//! ```
//!
//! Every report ends in one of three ways:
//!
//! - **Ignored.** The report has no effect at all. Its `mac` is wrong, its
//!   time is more than a minute off or ahead of the terminal's clock, it
//!   doesn't name one process, or it is older than the last report from the
//!   same process.
//! - **Rejected.** The `mac` and time are good but something else is
//!   wrong. The process's command is removed, since it is out of date.
//! - **Accepted.** The report sets the process's command, or removes it
//!   with `clear=1`.
//!
//! The OSC parser has neither the token nor a clock, so it only splits the
//! `mac` from the rest. `Command.verify` does the checks, with the token
//! and the history of earlier reports that a `State` keeps. In
//! libghostty-vt, `stream_terminal.Handler` does all of this and calls its
//! `program_resume` effect, so most code never uses this file directly.
//!
//! Example:
//!
//! ```zig
//! var p: osc.Parser = .init(alloc);
//! defer p.deinit();
//! p.nextSlice("7577;pid=74877:time=1795543200:argv=bnZpbQ==:mac=c651...");
//! const cmd = p.end('\x1b').?.program_resume;
//!
//! var state: program_resume.State = try .init(token);
//! const report = cmd.verify(&state, now, .native) orelse return; // ignored
//! report.pid; // 74877
//! report.argv; // "bnZpbQ==", or empty if rejected or cleared
//!
//! var it = report.args();
//! while (it.next()) |arg| try Report.writeText(arg, writer); // "nvim"
//! ```

const std = @import("std");
const builtin = @import("builtin");
const assert = @import("../../../quirks.zig").inlineAssert;
const lib = @import("../../lib.zig");
const osc = @import("../../osc.zig");
const encoding = @import("../encoding.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;
const Parser = osc.Parser;
const OSCCommand = osc.Command;

const log = std.log.scoped(.osc_program_resume);

/// How far a report's `time` may be from the terminal's clock, in either
/// direction. This comes from the specification.
pub const time_window_seconds = 60;

/// The most `argv` elements accepted. This comes from the specification.
pub const max_argv = 64;

const mac_prefix = ":mac=";
const mac_len = Sha256.digest_length * 2;

/// Parse OSC 7577. This only finds the final `:mac=`, which must be the
/// last key. Everything else is checked by `Command.verify`, because a
/// report must have no effect at all until its `mac` matches.
pub fn parse(parser: *Parser, _: ?u8) ?*OSCCommand {
    assert(parser.state == .@"7577");

    const cap = if (parser.capture) |*c| c else {
        parser.state = .invalid;
        return null;
    };

    // Values can't contain ":", so the mac is always at a fixed distance
    // from the end. This also ignores `?`, which is reserved.
    const data = cap.trailing();
    const suffix_len = mac_prefix.len + mac_len;
    if (data.len < suffix_len or !std.mem.startsWith(
        u8,
        data[data.len - suffix_len ..],
        mac_prefix,
    )) {
        parser.state = .invalid;
        return null;
    }

    parser.command = .{ .program_resume = .{
        .body = data[0 .. data.len - suffix_len],
        .mac = data[data.len - mac_len ..],
    } };

    return &parser.command;
}

/// State is the state that a caller needs to maintain to work with OSC7577.
/// Keep a single state for the duration of a single OSC7577 session
/// (usually a single terminal instance), and pass it to every
/// `Command.verify`.
///
/// ```zig
/// var state: State = try .init(token);
/// ```
///
/// Anyone who knows the token can choose a command that runs later, so
/// don't log it, save it or show it.
pub const State = struct {
    token: Token,
    history: History = .{},

    /// Start with `token` and no reports. Returns an error unless the
    /// token is 22 to 64 characters of `A-Z`, `a-z`, `0-9`, `_` and `-`.
    pub fn init(token: []const u8) error{InvalidToken}!State {
        return .{ .token = try .init(token) };
    }

    /// Restore report history without a token, for a terminal restored
    /// from a snapshot. Reports stay ignored until a token is set with
    /// `setToken`; setting one keeps this history, so an older report is
    /// still refused.
    pub fn fromHistory(history: History) State {
        return .{
            .token = .{ .buf = @splat(0), .len = 0 },
            .history = history,
        };
    }

    /// Set or replace the token, keeping the report history. A report
    /// from before the last one accepted is still refused as older, which
    /// is the point of keeping it. Returns an error and changes nothing
    /// unless the token is valid.
    pub fn setToken(self: *State, token: []const u8) error{InvalidToken}!void {
        self.replaceToken(try Token.init(token));
    }

    /// Install an already validated token, wiping the previous one and
    /// keeping the report history. Callers that already hold a validated
    /// `Token`, such as the C API, use this so the secret is copied once.
    pub fn replaceToken(self: *State, token: Token) void {
        std.crypto.secureZero(u8, std.mem.asBytes(&self.token));
        self.token = token;
    }

    /// The secret that shows a report came from a program you started. Make a
    /// new random one for each program and put it in `OSC7577_TOKEN` in that
    /// program's environment. Never log or show it.
    pub const Token = struct {
        buf: [max_len]u8,
        len: u8,

        pub const min_len = 22;
        pub const max_len = 64;

        /// Copy a token. Returns an error unless it is 22 to 64 characters
        /// of `A-Z`, `a-z`, `0-9`, `_` and `-`.
        pub fn init(str: []const u8) error{InvalidToken}!Token {
            if (str.len < min_len or str.len > max_len) return error.InvalidToken;
            for (str) |c| switch (c) {
                'A'...'Z', 'a'...'z', '0'...'9', '_', '-' => {},
                else => return error.InvalidToken,
            };
            var result: Token = .{ .buf = undefined, .len = @intCast(str.len) };
            @memcpy(result.buf[0..str.len], str);
            return result;
        }

        fn slice(self: *const Token) []const u8 {
            return self.buf[0..self.len];
        }
    };

    /// Remembers when each process last reported, so that an older report
    /// can't replace a newer one. A recording of the terminal could otherwise
    /// bring back a command the program just cleared.
    ///
    /// It also remembers the `mac` digests accepted from a process in the
    /// second of its last report, and ignores an exact repeat. Reports are
    /// only accurate to the second, so without this a replay of an `argv`
    /// report sent before a `clear=1` in the same second would bring the
    /// cleared command back. A different report in the same second, such as
    /// a new command after a clear, is still accepted.
    ///
    /// This remembers 16 processes. When another one reports, it replaces the
    /// process whose last report is the oldest, but only when the new report
    /// is from a strictly later second. A process from a second that is still
    /// the oldest remembered keeps its digests, so its exact same-second
    /// replay is still refused. When every entry is from the incoming report's
    /// second or a later one, the report is ignored instead of evicting.
    ///
    /// From then on, a process that isn't remembered can only report from a
    /// strictly later second than the oldest one still remembered. So every
    /// older report from a replaced process is refused, and so is an exact
    /// same-second replay of it.
    ///
    /// A report's `time` never raises the floor above `now`: a process that
    /// isn't remembered may always report at `now`, whatever other reports
    /// dated ahead of the clock have been accepted.
    pub const History = struct {
        /// Zero is never a valid pid or time, so it marks a free entry.
        entries: [max_entries]Entry = @splat(.{ .pid = 0, .time = 0 }),

        pub const max_entries = 16;

        /// How many distinct reports from one process in one second are
        /// remembered for repeat detection. Beyond this the next distinct
        /// report in that second is ignored rather than forgetting a digest
        /// that could be replayed. A clear is never subject to this cap: it
        /// removes the command, and a program that asked not to be resumed
        /// must not be refused for lack of a slot. A clear past the cap
        /// replaces the oldest digest instead, so its own repeat is still
        /// recognised.
        pub const max_macs_per_second = 8;

        pub const Mac = [Sha256.digest_length]u8;

        pub const Entry = struct {
            pid: u32,
            time: u64,
            mac_count: u8 = 0,

            /// The slot the next digest takes once the set is full. Only a
            /// clear past the cap ever reaches it; see `max_macs_per_second`.
            mac_next: u8 = 0,
            macs: [max_macs_per_second]Mac = @splat(@as(Mac, @splat(0))),
        };

        /// Record a report's time and `mac` digest, including a report with
        /// an empty `argv`. Returns false if the report must be ignored: it
        /// is older than the last one from the same process, is an exact
        /// repeat at the same second, is a distinct report past the per-second
        /// cap (unless it is a clear), or its process isn't remembered and
        /// the report is not from a strictly later second than the oldest one
        /// that is. `now` is the terminal's clock and bounds the floor so
        /// future-dated reports cannot lock other processes out.
        fn advance(self: *History, pid: u32, time: u64, mac: Mac, now: u64, clear: bool) bool {
            // Find this pid's entry, or the oldest entry to reuse.
            var found: ?*Entry = null;
            var oldest: *Entry = &self.entries[0];
            for (&self.entries) |*e| {
                if (e.pid == pid) {
                    found = e;
                    break;
                }
                if (e.time < oldest.time) oldest = e;
            }

            if (found) |entry| {
                if (time < entry.time) return false;
                if (time == entry.time) {
                    // An exact repeat in the same second is ignored, so a
                    // report recorded earlier can't replay a command a
                    // later clear removed.
                    for (entry.macs[0..@as(usize, entry.mac_count)]) |seen| {
                        if (std.mem.eql(u8, &seen, &mac)) return false;
                    }
                    // Other reports stop at the cap. A clear always lands: a
                    // program that has asked not to be resumed must not be
                    // refused for lack of a slot. It takes the slot of the
                    // oldest digest instead, so its own repeat is still
                    // recognised and ignored like any other.
                    if (entry.mac_count >= max_macs_per_second) {
                        if (!clear) return false;
                        entry.macs[entry.mac_next % max_macs_per_second] = mac;
                        entry.mac_next = (entry.mac_next + 1) % max_macs_per_second;
                        return true;
                    }
                    entry.macs[entry.mac_count] = mac;
                    entry.mac_count += 1;
                    entry.mac_next = entry.mac_count % max_macs_per_second;
                    return true;
                }

                // A newer second from a remembered process.
                entry.* = .{ .pid = pid, .time = time, .mac_count = 1, .mac_next = 1 };
                entry.macs[0] = mac;
                return true;
            }

            // An unknown process replaces the oldest entry only when its
            // report is from a strictly later second, so no digest set from
            // the report's own second is dropped while that second can still
            // be replayed. The floor never rises above the clock.
            const floor = @min(oldest.time, now);
            if (oldest.pid != 0 and time <= floor) return false;
            oldest.* = .{ .pid = pid, .time = time, .mac_count = 1, .mac_next = 1 };
            oldest.macs[0] = mac;
            return true;
        }

        /// Whether any process has reported. Snapshot encoding skips the
        /// record when nothing is remembered.
        pub fn isEmpty(self: *const History) bool {
            for (self.entries) |e| {
                if (e.pid != 0) return false;
            }
            return true;
        }

        /// The size of one entry before its digests: pid, time, the digest
        /// count and the next slot to replace.
        const entry_header_len = 14;

        /// Write the history as snapshot payload bytes: a little-endian
        /// `u16` entry count, then each entry as pid (`u32`), time (`u64`),
        /// mac count (`u8`), next slot to replace (`u8`), and that many
        /// 32-byte digests. The token is never written.
        pub fn encode(
            self: *const History,
            writer: *std.Io.Writer,
        ) std.Io.Writer.Error!void {
            var count: u16 = 0;
            for (self.entries) |e| if (e.pid != 0) {
                count += 1;
            };
            var buf: [2 + entry_header_len + max_macs_per_second * Sha256.digest_length]u8 = undefined;
            std.mem.writeInt(u16, buf[0..2], count, .little);
            try writer.writeAll(buf[0..2]);
            for (self.entries) |e| {
                if (e.pid == 0) continue;
                std.mem.writeInt(u32, buf[0..4], e.pid, .little);
                std.mem.writeInt(u64, buf[4..12], e.time, .little);
                buf[12] = e.mac_count;
                buf[13] = e.mac_next;
                const macs_len: usize = @as(usize, e.mac_count) * Sha256.digest_length;
                @memcpy(buf[entry_header_len..][0..macs_len], std.mem.sliceAsBytes(e.macs[0..e.mac_count]));
                try writer.writeAll(buf[0 .. entry_header_len + macs_len]);
            }
        }

        /// Read history written by `encode`. Returns
        /// `error.InvalidHistory` if the bytes are malformed.
        pub fn decode(bytes: []const u8) error{InvalidHistory}!History {
            if (bytes.len < 2) return error.InvalidHistory;
            const count = std.mem.readInt(u16, bytes[0..2], .little);
            if (count > max_entries) return error.InvalidHistory;

            var result: History = .{};
            var i: usize = 2;
            for (0..count) |n| {
                if (bytes.len - i < entry_header_len) return error.InvalidHistory;
                const pid = std.mem.readInt(u32, bytes[i..][0..4], .little);
                const time = std.mem.readInt(u64, bytes[i + 4 ..][0..8], .little);
                const mac_count = bytes[i + 12];
                const mac_next = bytes[i + 13];
                i += entry_header_len;
                // A zero pid or time is a free entry, never a reported one,
                // and a time past year 9999 could only pin the floor for
                // every later report. Each process appears once.
                if (pid == 0 or time == 0 or time > max_decoded_time) {
                    return error.InvalidHistory;
                }
                if (mac_count == 0 or mac_count > max_macs_per_second or
                    mac_next >= max_macs_per_second)
                {
                    return error.InvalidHistory;
                }
                const macs_len: usize = @as(usize, mac_count) * Sha256.digest_length;
                if (bytes.len - i < macs_len) return error.InvalidHistory;
                for (result.entries[0..n]) |seen| {
                    if (seen.pid == pid) return error.InvalidHistory;
                }

                var entry: Entry = .{
                    .pid = pid,
                    .time = time,
                    .mac_count = mac_count,
                    .mac_next = mac_next,
                };
                for (0..mac_count) |m| {
                    entry.macs[m] = bytes[i..][0..Sha256.digest_length].*;
                    i += Sha256.digest_length;
                }
                result.entries[n] = entry;
            }
            if (i != bytes.len) return error.InvalidHistory;
            return result;
        }

        /// The latest time a decoded entry may carry. A snapshot is
        /// embedder-supplied, and a larger value would only refuse every
        /// report until the clock reached it.
        pub const max_decoded_time: u64 = 253_402_300_799;
    };
};

/// A report as the OSC parser found it. Nothing has checked it yet, and
/// any text the terminal displays can produce one. Use `verify` to read it.
pub const Command = struct {
    pub const C = void;

    /// The rule a report can break after its `mac` and time are good. The
    /// report is then rejected: it removes the owner's command.
    pub const ReadError = error{
        InvalidPair,
        RepeatedKey,
        UnsupportedNeed,
        InvalidArgv,
        TooManyArguments,
        InvalidCwd,
        InvalidText,
    };

    /// The body up to the final `:mac=`.
    body: []const u8,

    /// The 64 characters after the final `:mac=`.
    mac: []const u8,

    /// Check the report with `state`, and record it there if it counts.
    /// `now` is the current time in seconds since the Unix epoch, and
    /// `path_type` is the path rule of the system the reporting program
    /// runs on, which a freestanding build cannot know by itself.
    ///
    /// Returns null if the report must have no effect at all. That happens
    /// when the hash is wrong, when `time` is missing, malformed, more than
    /// a minute away from `now` or ahead of it, when the report doesn't
    /// name exactly one process, and when it is older than the last report
    /// from that process.
    ///
    /// Any other mistake returns a report with an empty `argv`, because
    /// the process's earlier command is out of date. The reason goes to
    /// the log.
    ///
    /// ```zig
    /// const report = cmd.verify(&state, now, .native) orelse return;
    /// ```
    pub fn verify(self: Command, state: *State, now: u64, path_type: PathType) ?Report {
        // A state without a token, restored from a snapshot but not
        // enabled yet, accepts nothing. Its history would still be used,
        // but a report checked against an empty token proves nothing.
        if (state.token.len == 0) return null;

        var sha: Sha256 = .init(.{});
        defer std.crypto.secureZero(u8, std.mem.asBytes(&sha));
        sha.update(self.body);
        sha.update(":");
        sha.update(state.token.slice());

        const digest = sha.finalResult();

        // Compare as text, because the specification only allows
        // lowercase and a decoder would accept uppercase too.
        var expected = std.fmt.bytesToHex(digest, .lower);
        defer std.crypto.secureZero(u8, &expected);
        if (self.mac.len != expected.len) return null;
        if (!std.crypto.timing_safe.eql(
            [mac_len]u8,
            expected,
            self.mac[0..mac_len].*,
        )) return null;

        const report = self.read(now, path_type) orelse return null;
        if (!state.history.advance(report.pid, report.time, digest, now, report.clear)) return null;
        return report;
    }

    /// Read the body. Only call this after the `mac` matches. Returns null
    /// if the report must be ignored, and a report with an empty `argv` if
    /// it is rejected.
    fn read(self: Command, now: u64, path_type: PathType) ?Report {
        // Find out who this is about first, and skip anything else that is
        // wrong. A broken report still has an owner whose command must be
        // removed.
        var pid: ?u32 = null;
        var time: ?u64 = null;
        var pairs: encoding.KV = .init(self.body, ':');
        while (pairs.next()) |pair| {
            const key, const maybe_value = pair;
            const value = maybe_value orelse continue;
            switch (Key.parse(key) orelse continue) {
                .pid => {
                    // The specification allows 1 to 2^31 - 1. The type
                    // is wider so the API stays the same if that grows.
                    const n = parseNumber(u32, value) orelse return null;
                    if (n > std.math.maxInt(i32)) return null;
                    if (pid) |previous| {
                        // A repeated pid naming the same owner is a
                        // rejected report below (it repeats a key), so the
                        // owner's old command is removed. Different pids
                        // name no single owner, so the report is ignored.
                        if (previous != n) return null;
                    } else {
                        pid = n;
                    }
                },
                .time => {
                    const t = parseNumber(u64, value) orelse return null;
                    // The window is symmetric in the specification, but a
                    // report dated ahead of the clock is refused here rather
                    // than clamped: its time would otherwise become the
                    // floor other reports are measured against. A clock that
                    // runs a little fast loses those reports until it catches
                    // up, which is the program's problem, not the pane's.
                    if (t > now or now - t > time_window_seconds) {
                        log.debug("ignored OSC 7577 report time={d} now={d}", .{ t, now });
                        return null;
                    }
                    time = t;
                },
                else => {},
            }
        }

        var report: Report = .{
            .pid = pid orelse return null,
            .time = time orelse return null,
        };
        // `readCommand` sets `clear` only for a report that validated with
        // `clear=1`; a rejected report stays false.
        self.readCommand(path_type, &report) catch |err| {
            // Never log the body. Arguments can contain secrets.
            log.warn("rejected OSC 7577 report pid={d} err={}", .{ report.pid, err });
        };
        return report;
    }

    /// Check every pair, and set `argv` and `cwd` if they are all good.
    pub fn readCommand(self: Command, path_type: PathType, report: *Report) ReadError!void {
        var argv_value: ?[]const u8 = null;
        var cwd_value: ?[]const u8 = null;
        var clear = false;

        var pairs: encoding.KV = .init(self.body, ':');
        while (pairs.next()) |pair| {
            // Extract key/value
            const key, const maybe_value = pair;
            const value = maybe_value orelse return error.InvalidPair;

            // Validate key
            if (key.len == 0) return error.InvalidPair;
            for (key) |c| if (!std.ascii.isLower(c)) return error.InvalidPair;

            // Validate value
            for (value) |c| switch (c) {
                'A'...'Z', 'a'...'z', '0'...'9', '_', '.', ',', '+', '/', '=', '-' => {},
                else => return error.InvalidPair,
            };

            // Unknown keys may not repeat either.
            var rest = pairs;
            while (rest.next()) |other| {
                if (other[1] != null and std.mem.eql(u8, key, other[0]))
                    return error.RepeatedKey;
            }

            switch (Key.parse(key) orelse continue) {
                // Already read by `read`.
                .pid, .time => {},

                // The real one was split off by the parser.
                .mac => return error.RepeatedKey,

                // Actual state we care to store
                .argv => argv_value = value,
                .cwd => cwd_value = value,
                .clear => {
                    if (!std.mem.eql(u8, value, "1")) return error.InvalidPair;
                    clear = true;
                },

                // When we see need, we parse the value and make sure all
                // values are understood as keys.
                .need => {
                    var names = std.mem.splitScalar(u8, value, ',');
                    while (names.next()) |name| {
                        _ = Key.parse(name) orelse return error.UnsupportedNeed;
                    }
                },
            }
        }

        // Clear can't be set when we have args...
        if (clear == (argv_value != null)) return error.InvalidArgv;

        // Decode the text to check it, but keep it encoded. Callers
        // decode only what they use, with `Report.writeText`. Decoding
        // shrinks text, so this fits anything the parser can hold and
        // `TooLong` can't happen.
        var buf: [Parser.MAX_BUF]u8 = undefined;
        if (cwd_value) |value| {
            const cwd = encoding.decodeBase64SafeUtf8(
                value,
                &buf,
            ) catch |err| switch (err) {
                error.InvalidText => return error.InvalidText,
                error.TooLong => unreachable,
            };
            if (!path_type.isAbsolute(cwd)) return error.InvalidCwd;
        }

        const argv = argv_value orelse {
            // A clear that broke no rule: `clear=1` and no `argv`.
            report.clear = true;
            return;
        };
        var it: Report.ArgIterator = .{ .rest = argv };
        var len: usize = 0;
        while (it.next()) |element| : (len += 1) {
            if (len == max_argv) return error.TooManyArguments;
            const arg = encoding.decodeBase64SafeUtf8(
                element,
                &buf,
            ) catch |err| switch (err) {
                error.InvalidText => return error.InvalidText,
                error.TooLong => unreachable,
            };
            if (len == 0 and !path_type.isCommand(arg)) return error.InvalidArgv;
        }

        report.argv = argv;
        report.cwd = cwd_value;
    }
};

/// The current resume command of one process. It replaces every earlier
/// command of that process.
///
/// The text is still base64, as the program sent it, and points into the
/// `Command` it came from. `verify` has already checked that it decodes,
/// so decode only what you use, with `writeText`:
///
/// ```zig
/// var argv: std.ArrayList([]const u8) = .empty;
/// var it = report.args();
/// while (it.next()) |arg| {
///     var aw: std.Io.Writer.Allocating = .init(arena);
///     try Report.writeText(arg, &aw.writer);
///     try argv.append(arena, aw.written());
/// }
/// ```
pub const Report = struct {
    /// The process the command belongs to.
    pid: u32,

    /// When the program made the report, in seconds since the Unix epoch.
    time: u64,

    /// The command and its arguments, separated by commas. Read them with
    /// `args`. Empty if the process must not be resumed, because it sent
    /// `clear` or its report broke a rule. The two cases look the same on
    /// purpose: both remove the command.
    argv: []const u8 = "",

    /// The absolute directory to resume in, or null if the program didn't
    /// send one.
    cwd: ?[]const u8 = null,

    /// True when the report was accepted as a clear: the program sent
    /// `clear=1` and every other rule held. A report that broke a rule
    /// reaches the embedder with an empty `argv` and `clear` false. Both
    /// remove the command; the report history distinguishes them because a
    /// clear is never held back by the per-second digest cap.
    clear: bool = false,

    /// Iterate the command and its arguments, in order. There are none if
    /// `argv` is empty.
    pub fn args(self: Report) ArgIterator {
        return .{ .rest = if (self.argv.len > 0) self.argv else null };
    }

    pub const ArgIterator = struct {
        rest: ?[]const u8,

        /// Return the next argument, still encoded, or null when there are
        /// none left. An argument can be empty.
        pub fn next(self: *ArgIterator) ?[]const u8 {
            const rest = self.rest orelse return null;
            const arg, self.rest = if (std.mem.indexOfScalar(
                u8,
                rest,
                ',',
            )) |i|
                .{ rest[0..i], rest[i + 1 ..] }
            else
                .{ rest, null };
            return arg;
        }
    };

    /// Write the decoded text of `cwd` or of an argument from `args` to
    /// `writer`. It is valid UTF-8 with no control characters, but it is
    /// still text from the program.
    ///
    /// Only pass text from a report that `verify` returned. Anything else
    /// may not decode.
    pub fn writeText(
        encoded: []const u8,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        // `verify` already checked that this decodes, so it can't fail.
        var buf: [Parser.MAX_BUF]u8 = undefined;
        try writer.writeAll(encoding.decodeBase64SafeUtf8(
            encoded,
            &buf,
        ) catch unreachable);
    }
};

/// The rules for paths in a report according to the spec and dependent
/// on the OS the reporting program runs on. A native build takes that
/// from its own target; a freestanding build such as WebAssembly cannot
/// know it, so its embedder selects the rule.
pub const PathType = enum {
    posix,
    windows,

    /// The rule for the OS this library was built for.
    pub const native: PathType = if (builtin.target.os.tag == .windows) .windows else .posix;

    /// Whether `path` is absolute. On POSIX that means it starts with `/`.
    ///
    /// On Windows we only accept the two kinds of path that always mean
    /// the same place no matter what the current drive or directory is:
    ///
    /// - A drive and a root, as in `C:\x` or `C:/x`.
    /// - A network share, as in `\\server\share\x`.
    ///
    /// We don't use `std.fs.path.isAbsoluteWindows` because it also
    /// accepts `\x` and `/x`, which are relative to the current drive, and
    /// `/C:/x`, which is the current drive's root followed by a name
    /// Windows doesn't allow.
    pub fn isAbsolute(self: PathType, path: []const u8) bool {
        switch (self) {
            .posix => return std.mem.startsWith(u8, path, "/"),
            .windows => {
                // The shortest absolute path is a drive and a root, `C:\`.
                if (path.len < 3) return false;

                // A drive must be followed by a separator. Without one,
                // as in `C:x`, the path is relative to the current
                // directory on that drive.
                if (hasDrive(path)) return isSeparator(path[2]);

                // Otherwise it must be a network share, which starts with
                // exactly two separators. A third one, as in `\\\x`,
                // would leave the server name empty.
                if (!isSeparator(path[0]) or !isSeparator(path[1])) return false;
                if (isSeparator(path[2])) return false;

                // Next is the server name. `?` and `.` aren't servers.
                // They start device paths like `\\?\C:\x` and
                // `\\.\pipe\x`, which skip the usual path rules and can
                // name things that aren't directories.
                var parts = std.mem.tokenizeAny(u8, path[2..], "/\\");
                const server = parts.next() orelse return false;
                if (std.mem.eql(u8, server, "?") or std.mem.eql(u8, server, ".")) return false;

                // A share needs a name after the server too, so `\\server`
                // alone isn't enough. Repeated separators between the parts
                // are fine, just as Windows allows them.
                return parts.next() != null;
            },
        }
    }

    /// Whether `argv[0]` can be run: a command name or an absolute path.
    pub fn isCommand(self: PathType, name: []const u8) bool {
        return isCommandName(name) or self.isAbsolute(name);
    }

    /// Whether this is a command name to look up on PATH, like `nvim`.
    ///
    /// The rule is the same on every system, so a path from another
    /// system is never taken for a name. A name can't contain `/` or `\`,
    /// and can't start with a drive, so `bin\x` and `C:nvim` are refused
    /// even on POSIX. It also can't start with `-`, which would read as an
    /// option.
    pub fn isCommandName(name: []const u8) bool {
        return name.len > 0 and
            name[0] != '-' and
            std.mem.indexOfAny(u8, name, "/\\") == null and
            !hasDrive(name);
    }

    /// Whether `path` starts with a Windows drive letter and a colon, as
    /// in `C:`.
    fn hasDrive(path: []const u8) bool {
        return path.len >= 2 and std.ascii.isAlphabetic(path[0]) and path[1] == ':';
    }

    /// Windows accepts both `/` and `\` between the parts of a path.
    fn isSeparator(c: u8) bool {
        return c == '/' or c == '\\';
    }
};

/// Every key this parser implements, which is what `need` may name.
const Key = enum {
    pid,
    time,
    argv,
    cwd,
    clear,
    need,
    mac,

    /// Out of line because it is used in three places and inlines into a
    /// large lookup. It only runs on reports with a correct mac.
    noinline fn parse(name: []const u8) ?Key {
        return std.meta.stringToEnum(Key, name);
    }
};

/// Parse `[1-9][0-9]*`. This is a small wrapper because the OSC7577 spec
/// doesn't allow a leading 0 in the number.
fn parseNumber(comptime T: type, value: []const u8) ?T {
    if (std.mem.startsWith(u8, value, "0")) return null;
    return lib.parseInt(T, value, 10) catch null;
}

test "OSC 7577: vectors" {
    const testing = std.testing;
    const now = 1795543200;

    // The conformance vectors for revision 0.6 of the specification. The
    // macs come from its reference program, not from this file. `want` is
    // null when the report must have no effect at all, and a rejected
    // report wants an empty `argv`. `last` is the time of an earlier
    // report from the same pid.
    // S1 and S2 fill the minimum length with a long argument, and S3 and
    // E1 have many empty ones.
    const yyy: [482 * 4]u8 = @bitCast(@as([482][4]u8, @splat("YWFh".*)));
    const a1447: [1447]u8 = @splat('a');
    const a1448: [1448]u8 = @splat('a');
    const commas: [64]u8 = @splat(',');
    const empty: [63][]const u8 = @splat("");

    const Want = struct {
        pid: u32,
        time: u64,
        argv: []const []const u8 = &.{},
        cwd: ?[]const u8 = null,
    };
    const vectors = [_]struct {
        data: []const u8,
        path_type: PathType = .posix,
        last: u64 = 0,
        want: ?Want = null,
        // The rule a rejected report broke, so that a reject cannot pass
        // for a clear: both want no argv.
        reject: ?Command.ReadError = null,
        // True only for a vector accepted as a clear. A rejected report
        // never reads as one, whatever keys it carried.
        clear: bool = false,
    }{
        // A1: bare name nvim
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==" ++ ":mac=c651a1c22fd8e73bc900e543977dd189651f39909532c348d515ed541b8bc9db", .want = .{ .pid = 74877, .time = 1795543200, .argv = &.{"nvim"} } },
        // A2: nvim -S, no padding
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ,LVM" ++ ":mac=bcd5f93e23534d33bab2db61c9141b90409135d9f1fee0563a610cc80a436511", .want = .{ .pid = 74877, .time = 1795543200, .argv = &.{ "nvim", "-S" } } },
        // A3: empty 2nd and last elements: nvim, , -S,
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==,,LVM=," ++ ":mac=2c27b207662a2f8dccbd8b9da410daf08e0e6576314f79f5c0194ebfc27ad4c6", .want = .{ .pid = 74877, .time = 1795543200, .argv = &.{ "nvim", "", "-S", "" } } },
        // A4: any order, unknown key, absolute argv[0], cwd /
        .{ .data = "7577;" ++ "argv=L3Vzci9iaW4vbnZpbQ==:future=x:time=1795543200:cwd=Lw==:pid=74877" ++ ":mac=5112d54890c5dea25f2defd72a2b6fc7574b71822a11d145942e6971a5d12fee", .want = .{ .pid = 74877, .time = 1795543200, .argv = &.{"/usr/bin/nvim"}, .cwd = "/" } },
        // A5: need names known keys; cwd itself absent
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==:need=argv,cwd" ++ ":mac=5c955413be50fe6d59c5299f53165484556e1f434ca83213190d06f52447aa59", .want = .{ .pid = 74877, .time = 1795543200, .argv = &.{"nvim"} } },
        // A6: U+202E is allowed; embedder must escape it to show it
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==,4oCuZXZpbA==" ++ ":mac=019f31189110e8bc2dd86beeda8d28cc748e67c451b9c5b02b323c9730cc02b4", .want = .{ .pid = 74877, .time = 1795543200, .argv = &.{ "nvim", "\u{202E}evil" } } },
        // A7: largest pid
        .{ .data = "7577;" ++ "pid=2147483647:time=1795543200:argv=bnZpbQ==" ++ ":mac=0d561bd3225f29d44c30cf4a6e96a8eef464b6b92e11a40f35203ae8cb8e40db", .want = .{ .pid = 2147483647, .time = 1795543200, .argv = &.{"nvim"} } },
        // A8: exactly 60 s old
        .{ .data = "7577;" ++ "pid=74877:time=1795543140:argv=bnZpbQ==" ++ ":mac=7d8ef014da2e6444538a4864c5db1764e027a0b93b445e866d5a983cd7c533f6", .want = .{ .pid = 74877, .time = 1795543140, .argv = &.{"nvim"} } },
        // C1: clear with a valid cwd
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:clear=1:cwd=L3RtcA==" ++ ":mac=0396fe20540271164cdbb4a946648c2adb9fddc9624b08ec0992bbb2127f8079", .want = .{ .pid = 74877, .time = 1795543200 }, .clear = true },
        // I1: 61 s old (ignored: time outside window)
        .{ .data = "7577;" ++ "pid=74877:time=1795543139:argv=bnZpbQ==" ++ ":mac=4f247edca0d9ce4914fe5dc4ffd991132533233a1970859498ca3be2eb9be89b" },
        // I2: 61 s ahead (ignored: time outside window)
        .{ .data = "7577;" ++ "pid=74877:time=1795543261:argv=bnZpbQ==" ++ ":mac=8b52b8a87a6b3be3e26879fd13111dc3bafc6e96daafce8b89969331d03f0c8a" },
        // I3: no time (ignored: no time)
        .{ .data = "7577;" ++ "pid=74877:argv=bnZpbQ==" ++ ":mac=8179cbb493d7f04212e86552ac9dc21f83a4672a223ad103f010ee48b8a63db8" },
        // I4: time does not fit u64 (ignored: unusable time)
        .{ .data = "7577;" ++ "pid=74877:time=99999999999999999999:argv=bnZpbQ==" ++ ":mac=f095bc616623281cd6c9bc15a4e65ab2c618fbe97f3a43207af0222322f6d8a3" },
        // I5: parseInt would accept this + (ignored: unusable time)
        .{ .data = "7577;" ++ "pid=74877:time=+1795543200:argv=bnZpbQ==" ++ ":mac=312ae5f041ce666ed186acccf194fbc37d2f225b18673e473efedeeec46ca34c" },
        // I6: parseInt would accept these _ (ignored: unusable time)
        .{ .data = "7577;" ++ "pid=74877:time=1_795_543_200:argv=bnZpbQ==" ++ ":mac=ec39896798552148c71277c30e2755008a1e0c531abf0795c10de692c0ea83a4" },
        // I7: repeated time, one stale (ignored: time outside window)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:time=1000000000:argv=bnZpbQ==" ++ ":mac=7fe25a3b6963620840eb5b3cfd8c8d1847d8b4832207328c6aadef3162cc93cf" },
        // I8: empty body before the mac, so no time (ignored: no time)
        .{ .data = "7577;" ++ "" ++ ":mac=f5d840761bbc291ab098bf22ac6c1f32505d7839387d82b597d99531824f03e1" },
        // I9: last accepted time for 74877 is 1795543201; order check beats rejection (ignored: older than last accepted)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:clear=2" ++ ":mac=4b430718c7610be297b42abb46f8d7b0de8b4ec139ca377e3baffd04b45d8f09", .last = 1795543201 },
        // R1: repeated time, both in the window (rejected: repeated key)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:time=1795543200:argv=bnZpbQ==" ++ ":mac=db903eee261ac80ca74a06548499308295578fb2c2caa5283350cc5981a9074e", .want = .{ .pid = 74877, .time = 1795543200 }, .reject = error.RepeatedKey },
        // R2: : before :mac=, an empty pair (rejected: malformed pair)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==:" ++ ":mac=61c8f23aa4cde414923ee43c216fc40f7267752ed207de5a415d914c47152f13", .want = .{ .pid = 74877, .time = 1795543200 }, .reject = error.InvalidPair },
        // R3: doubled : (rejected: malformed pair)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200::argv=bnZpbQ==" ++ ":mac=2a97c76f6afffe12a88839cd81418da9033a9899c1224d7589eb942dc0ac1e5d", .want = .{ .pid = 74877, .time = 1795543200 }, .reject = error.InvalidPair },
        // R4: key is not [a-z]+ (rejected: malformed pair)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==:Foo=1" ++ ":mac=e6edae1bc7d9e3c45da08b82483dfe722ed37c6915389424b9eaadcce26f77b7", .want = .{ .pid = 74877, .time = 1795543200 }, .reject = error.InvalidPair },
        // R5: pair has no = (rejected: malformed pair)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==:foo" ++ ":mac=4fcbbcaecf49bd4805b41d8faff212a5d912f38de87b047b7f77a2bc3bc04ad9", .want = .{ .pid = 74877, .time = 1795543200 }, .reject = error.InvalidPair },
        // R6: malformed pair BEFORE pid; the owner still counts (rejected: malformed pair)
        .{ .data = "7577;" ++ "foo;:pid=74877:time=1795543200:argv=bnZpbQ==" ++ ":mac=3252aa9e2751c37e97e184b7c812e20020dfbf9e534d4e267ced35f455c36198", .want = .{ .pid = 74877, .time = 1795543200 }, .reject = error.InvalidPair },
        // R7: repeated unknown key (rejected: repeated key)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==:foo=1:foo=2" ++ ":mac=d6d77b1a17f5cf042ddc8fd7cfb37c3935394eaed0186054afdc4239f4d81330", .want = .{ .pid = 74877, .time = 1795543200 }, .reject = error.RepeatedKey },
        // R8: mac key repeats, final mac is right (rejected: repeated key)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==:mac=0" ++ ":mac=cf0c1986c979c672a38f30a7a9eec1af0dd7b9217c00476bee51fca5ef7d8981", .want = .{ .pid = 74877, .time = 1795543200 }, .reject = error.RepeatedKey },
        // R9: unknown need (rejected: need not met)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==:need=later" ++ ":mac=11e8578dae45909d493bbcba36849c5c0d3ba45008d08fa8511caa648ef1bd61", .want = .{ .pid = 74877, .time = 1795543200 }, .reject = error.UnsupportedNeed },
        // R10: empty name in need (rejected: need not met)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==:need=cwd," ++ ":mac=855fb70516d1875bc2030d3ddf5ec6a8dc820efa3d92dd7c8b3523641edab9a5", .want = .{ .pid = 74877, .time = 1795543200 }, .reject = error.UnsupportedNeed },
        // R11: neither argv nor clear (rejected: needs exactly one of argv and clear)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:cwd=Lw==" ++ ":mac=e29d35f8fcfe0f0c275267d15f9e60ed559566c1fdb2b3925914e8ade115b0c5", .want = .{ .pid = 74877, .time = 1795543200 }, .reject = error.InvalidArgv },
        // R12: empty argv (rejected: bad first element)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=" ++ ":mac=b925f004d4d542fff261e5696df30b6d44feedef319d296ff7b0349ae2d69bf5", .want = .{ .pid = 74877, .time = 1795543200 }, .reject = error.InvalidArgv },
        // R13: first element empty (rejected: bad first element)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=,bnZpbQ==" ++ ":mac=50f8aaf2517a9f67cfe18ada86b0044ff394f7c3bc80644535b60d40c3e9d46b", .want = .{ .pid = 74877, .time = 1795543200 }, .reject = error.InvalidArgv },
        // R14: first element -S (rejected: bad first element)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=LVM=" ++ ":mac=2a5256b1e853aabfc0d9879bb4b41cb56b6688474b8890abb7273a0dc8bf4b72", .want = .{ .pid = 74877, .time = 1795543200 }, .reject = error.InvalidArgv },
        // R15: first element bin/x (rejected: bad first element)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=YmluL3g=" ++ ":mac=00a30b19398d9ec36a1fd522ac8d54694384742d635b2e3561f6140cf61b2950", .want = .{ .pid = 74877, .time = 1795543200 }, .reject = error.InvalidArgv },
        // R16: wrong padding amount (rejected: bad element)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ=" ++ ":mac=ba45c0dbe9d290db0ff2aa1d1cebf1efce6ecd7cdb657384a5f97a89c0ebae56", .want = .{ .pid = 74877, .time = 1795543200 }, .reject = error.InvalidText },
        // R17: non-canonical trailing bits (rejected: bad element)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbR==" ++ ":mac=af76d7659ab7746f11cfb470cf085fd99d575491a9a32335a17199f7dadfa188", .want = .{ .pid = 74877, .time = 1795543200 }, .reject = error.InvalidText },
        // R18: invalid UTF-8 (0xFF) (rejected: bad element)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==,/w==" ++ ":mac=99810c8e0ce826c233340a6b3c74a65c1a49909e8cf93ce4fa25ed70be210898", .want = .{ .pid = 74877, .time = 1795543200 }, .reject = error.InvalidText },
        // R19: C0: a\nb (rejected: bad element)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==,YQpi" ++ ":mac=098e0e047b7ef8bf44f45d9ac77f12b5f2ae0276f8cc174a55ce9f2942dac10c", .want = .{ .pid = 74877, .time = 1795543200 }, .reject = error.InvalidText },
        // R20: DEL (rejected: bad element)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==,fw==" ++ ":mac=334c0ff064d35041d58993ea6220940973ec757a70c7f08c1b45ca910167fb20", .want = .{ .pid = 74877, .time = 1795543200 }, .reject = error.InvalidText },
        // R21: C1: U+009B (rejected: bad element)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==,wps=" ++ ":mac=685bb75c972bd451709e95f6f5198b4c3dacabae619b05f309e206e3f958fdb2", .want = .{ .pid = 74877, .time = 1795543200 }, .reject = error.InvalidText },
        // R22: URL-safe alphabet: fits value, is not standard base64 (rejected: bad element)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==,-_8" ++ ":mac=ee9578248dd694de4a4532dc15b1640446e3f3ce18f53759fb9225787906ba71", .want = .{ .pid = 74877, .time = 1795543200 }, .reject = error.InvalidText },
        // R23: empty cwd is not absolute (rejected: bad cwd)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==:cwd=" ++ ":mac=05a5f33566b31ef95e6b4334f3d5e9e45c1422ceebeaa6485c59bca12a42b626", .want = .{ .pid = 74877, .time = 1795543200 }, .reject = error.InvalidCwd },
        // R24: relative cwd src (rejected: bad cwd)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==:cwd=c3Jj" ++ ":mac=bba95f514c3876a6b568a0e9af46724b618bef88646bf16a5f924286fa2cb242", .want = .{ .pid = 74877, .time = 1795543200 }, .reject = error.InvalidCwd },
        // R25: clear is not 1; same removal as a clear (rejected: bad clear)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:clear=0" ++ ":mac=a7ac2ade238eef2a1ff90cecb4d463c1e794d2172b607f4bda3af824eb28752c", .want = .{ .pid = 74877, .time = 1795543200 }, .reject = error.InvalidPair },
        // R26: argv and clear together (rejected: needs exactly one of argv and clear)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:clear=1:argv=bnZpbQ==" ++ ":mac=1442f0267c57538119e18701354b895ddc3aec44224ffe0f2f256250f0a0b177", .want = .{ .pid = 74877, .time = 1795543200 }, .reject = error.InvalidArgv },
        // N1: no pid, so no owner: no effect (rejected: no usable pid)
        .{ .data = "7577;" ++ "time=1795543200:argv=bnZpbQ==" ++ ":mac=4c5609123e3fa48f8eb56c2dfa03e185a07f8d05bb3ad39cacd6ee63e43911a0" },
        // N2: pid does not fit its key (rejected: no usable pid)
        .{ .data = "7577;" ++ "pid=0:time=1795543200:clear=1" ++ ":mac=e798caa4d73fd3f72782a1f8b7fdfeaed4562fe026500644a747df1fed7fe912" },
        // N3: pid over 2^31-1 (recommended limit) (rejected: no usable pid)
        .{ .data = "7577;" ++ "pid=2147483648:time=1795543200:clear=1" ++ ":mac=a03d4970f8c1e6e698a45357cb69a94b2293300cbb9877fa8b80d77609f48928" },
        // N4: repeated pid naming the same owner (rejected: repeated key; owner's old command is removed)
        .{ .data = "7577;" ++ "pid=74877:pid=74877:time=1795543200:clear=1" ++ ":mac=8362f682cc4fc737f92de747bd7cfa53ed5b9863629989fa6ba4821873a06425", .want = .{ .pid = 74877, .time = 1795543200 }, .reject = error.RepeatedKey },
        // N5: repeated pid naming two owners: no single owner, ignored
        .{ .data = "7577;" ++ "pid=74877:pid=1:time=1795543200:clear=1" ++ ":mac=1eb7f93f77ca02bd376bc214145f3220a9ebac52cc639cbb1ebb1601aa90d7ea" },
        // W1: C:\x\nvim.exe, Windows rule
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=QzpceFxudmltLmV4ZQ==" ++ ":mac=09f0dfcc673204331bd942582ea292f070c104f7058589f8721319d563a433a6", .path_type = .windows, .want = .{ .pid = 74877, .time = 1795543200, .argv = &.{"C:\\x\\nvim.exe"} } },
        // W2: UNC path, Windows rule
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=XFxzcnZcc2hhcmVceC5leGU=" ++ ":mac=68ad52f612847a367644ef45ed43f347a8204bc32da4a438e297b8161aba9898", .path_type = .windows, .want = .{ .pid = 74877, .time = 1795543200, .argv = &.{"\\\\srv\\share\\x.exe"} } },
        // W3: cwd \code, Windows rule (Zig says absolute) (rejected: bad cwd)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==:cwd=XGNvZGU=" ++ ":mac=17a254dce8b35c8ce6cb595f60b323f13b0e09a7e8a94a91bd86b6a7b3874056", .path_type = .windows, .want = .{ .pid = 74877, .time = 1795543200 } },
        // W4: cwd /C:/Users/me, Windows rule (Zig says absolute) (rejected: bad cwd)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==:cwd=L0M6L1VzZXJzL21l" ++ ":mac=308727dfd4720254895e28d0240b8c252d39c8be0c7a6bf252a5b56e141b71b2", .path_type = .windows, .want = .{ .pid = 74877, .time = 1795543200 } },
        // W5: C:x, Windows rule (rejected: bad first element)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=Qzp4" ++ ":mac=03456a1503d075718654cea76e9968288eb89fa09dda58b0e18a2e140058c7ec", .path_type = .windows, .want = .{ .pid = 74877, .time = 1795543200 } },
        // W7: W1 again under the POSIX rule: not absolute, and \ is not allowed in a bare name (rejected: bad first element)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=QzpceFxudmltLmV4ZQ==" ++ ":mac=09f0dfcc673204331bd942582ea292f070c104f7058589f8721319d563a433a6", .want = .{ .pid = 74877, .time = 1795543200 } },
        // W6: POSIX path, Windows rule; accepted under POSIX (rejected: bad first element)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=L3Vzci9iaW4vbnZpbQ==" ++ ":mac=59c707b3970de38b7e9fe51a2aaff9fc4dea72fcef0807564ff8eff3ee89ee11", .path_type = .windows, .want = .{ .pid = 74877, .time = 1795543200 } },
        // S1: exactly 2048 bytes with ESC \
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==," ++ &yyy ++ "YQ" ++ ":mac=25b8bfeb3f97e2eaf724104de29e1b6b6163aa5d645eaa565dc08c0c441f749e", .want = .{ .pid = 74877, .time = 1795543200, .argv = &.{ "nvim", &a1447 } } },
        // S2: exactly 2048 bytes with BEL
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==," ++ &yyy ++ "YWE" ++ ":mac=f77c75e599a1c7553ca41cef5e3fe098c1eeac8774021c895ef1f2c96ec5a0ac", .want = .{ .pid = 74877, .time = 1795543200, .argv = &.{ "nvim", &a1448 } } },
        // S3: 64 elements, 63 empty
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==" ++ commas[0..63] ++ ":mac=2108be09a7f360cab1a1203089c548a35c0d2c27b90ae821e29d938722a9154b", .want = .{ .pid = 74877, .time = 1795543200, .argv = &([_][]const u8{"nvim"} ++ empty) } },
        // E1: 65 elements (rejected: too many elements)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==" ++ &commas ++ ":mac=626b117b6024b9bfbb451619d6110f920fcbe4c05dc9c7719c2b35e8ba3606f1", .want = .{ .pid = 74877, .time = 1795543200 }, .reject = error.TooManyArguments },
        // E2: an hour old with a broken argv (ignored: time outside window)
        .{ .data = "7577;" ++ "pid=74877:time=1795539600:argv=YmluL3g=" ++ ":mac=6357fd980367379ec2684df3769de8aacdfaed81839cc6c9cce2e87cbaab9a25" },
        // E3: need with an empty name (rejected: need not met)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==:need=" ++ ":mac=527f05fd0f513b7689394841a7ce883dd200845b2437387abbb5e26294dc4af2", .want = .{ .pid = 74877, .time = 1795543200 }, .reject = error.UnsupportedNeed },
        // E5: a bare pid with no "=" (rejected: malformed pair)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:pid:argv=bnZpbQ==" ++ ":mac=37200f34d03b1cf7db80fc445d03aef5323de57933261962cd7545a4a36348b9", .want = .{ .pid = 74877, .time = 1795543200 }, .reject = error.InvalidPair },
        // E6: a bare time with no "=" (rejected: malformed pair)
        .{ .data = "7577;" ++ "time:pid=74877:time=1795543200:argv=bnZpbQ==" ++ ":mac=75f777aafe26dcaa852a76e5ba3b9616be5b41699a461409c4450899ae337ab2", .want = .{ .pid = 74877, .time = 1795543200 }, .reject = error.InvalidPair },
        // E7: an unknown key whose value leaves the value alphabet (rejected: malformed pair)
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==:future=a;b" ++ ":mac=c1b7e16a2ba92f109daed8bae81c6f889fb0e528db1debf4c7f26557f8cc8254", .want = .{ .pid = 74877, .time = 1795543200 }, .reject = error.InvalidPair },
        // E8: a time ahead of the clock by one second (ignored: future time)
        .{ .data = "7577;" ++ "pid=74877:time=1795543201:argv=bnZpbQ==" ++ ":mac=85f3e6a326d52f28d1a0d319cc43d72e8932c844c6d18b57a20e0ae931ae5bb5" },
        // E9: exactly 60 s ahead, which the revision 0.6 window would
        // otherwise admit as A9. Ignored here: a future-dated report could
        // raise the floor other processes are measured against, so this
        // terminal accepts only times at or before its clock.
        .{ .data = "7577;" ++ "pid=74877:time=1795543260:argv=bnZpbQ==" ++ ":mac=4ba8c9301a0baabc4ce1fece9607b926cace4dd816b44de6f3eac9de180b72f2" },
        // E4: no ";" (ignored: no trailing mac)
        .{ .data = "7577" },
        // X1: no trailing mac
        .{ .data = "7577;" ++ "?" },
        // X2: no trailing mac
        .{ .data = "7577;" ++ "" },
        // X3: no trailing mac
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==" },
        // X4: no trailing mac
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==:mac=c651a1c22fd8e73bc900e543977dd189651f39909532c348d515ed541b8bc9db:" },
        // X5: no trailing mac
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==:mac=C651A1C22FD8E73BC900E543977DD189651F39909532C348D515ED541B8BC9DB", .path_type = .native },
        // X6: no trailing mac
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==:mac=c651a1c22fd8e73bc900e543977dd189651f39909532c348d515ed541b8bc9d" },
        // X7: mac mismatch
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==:mac=6e5c020f2d049b1744a2e9633aa40ef2218a041de97f80dcf5827328f2a25599", .path_type = .native },
        // X8: mac mismatch
        .{ .data = "7577;" ++ "pid=74877:time=1795543200:argv=bnZpbQ==:mac=ebf05a35171efe961a793cfcc9f8b7456a99b68882b985d07cc7970d7b3c1028", .path_type = .native },
    };

    var p: Parser = .init(null);
    defer p.deinit();
    for (vectors, 0..) |v, i| {
        errdefer std.debug.print("vector {d}: {s}\n", .{ i, v.data[0..@min(v.data.len, 80)] });

        var state: State = try .init("dummy-token-replace-me");
        if (v.last > 0) try testing.expect(state.history.advance(74877, v.last, @splat(0), now, false));

        p.reset();
        p.nextSlice(v.data);
        var got: ?Want = null;
        vector: {
            // A sequence with no trailing mac is not a command at all.
            const cmd = (p.end('\x1b') orelse break :vector).program_resume;

            // Every vector goes through the full check under its path rule.
            // The wrong-mac vectors name the native rule so the comparison
            // is not decided by the rule the host happens to run.
            const report = cmd.verify(&state, now, v.path_type) orelse break :vector;

            // Every report that came back is either a clear the program
            // asked for or a rejection. The two carry the same empty argv,
            // so `clear` is what tells them apart, on the report `verify`
            // returned rather than on a fresh one.
            try testing.expectEqual(v.clear, report.clear);
            if (v.reject) |want_err| {
                var rejected: Report = .{ .pid = report.pid, .time = report.time };
                try testing.expectError(want_err, cmd.readCommand(v.path_type, &rejected));
                try testing.expect(!report.clear);
                try testing.expectEqualStrings("", report.argv);
            }

            // Decode everything to compare it.
            var text: [Parser.MAX_BUF]u8 = undefined;
            var w: std.Io.Writer = .fixed(&text);
            var argv: [max_argv][]const u8 = undefined;
            var len: usize = 0;
            var it = report.args();
            while (it.next()) |arg| : (len += 1) {
                const start = w.end;
                try Report.writeText(arg, &w);
                argv[len] = text[start..w.end];
            }
            const cwd = if (report.cwd) |cwd| cwd: {
                const start = w.end;
                try Report.writeText(cwd, &w);
                break :cwd text[start..w.end];
            } else null;
            got = .{ .pid = report.pid, .time = report.time, .argv = argv[0..len], .cwd = cwd };
        }
        try testing.expectEqualDeep(v.want, got);
    }
}

test "OSC 7577: same-second replay and clear" {
    const testing = std.testing;
    const token = "dummy-token-replace-me";
    const now = 1795543200;

    const S = struct {
        fn send(p: *Parser, body: []const u8, mac_buf: *[64]u8, sign_with: []const u8) Command {
            var sha: Sha256 = .init(.{});
            sha.update(body);
            sha.update(":");
            sha.update(sign_with);
            const mac = std.fmt.bytesToHex(sha.finalResult(), .lower);
            @memcpy(mac_buf, &mac);
            p.reset();
            p.nextSlice("7577;");
            p.nextSlice(body);
            p.nextSlice(":mac=");
            p.nextSlice(mac_buf);
            return p.end('\x1b').?.program_resume;
        }
    };

    var p: Parser = .init(null);
    defer p.deinit();
    var state: State = try .init(token);
    var mac: [64]u8 = undefined;

    const argv_body = "pid=42:time=1795543200:argv=bnZpbQ==";
    const clear_body = "pid=42:time=1795543200:clear=1";
    const new_body = "pid=42:time=1795543200:argv=Y2F0";

    // argv at T, clear at T, then a replay of the argv at T is ignored.
    {
        const cmd = S.send(&p, argv_body, &mac, token);
        const report = cmd.verify(&state, now, .posix).?;
        try testing.expectEqualStrings("bnZpbQ==", report.argv);
        try testing.expect(!report.clear);
    }
    {
        const cmd = S.send(&p, clear_body, &mac, token);
        const report = cmd.verify(&state, now, .posix).?;
        try testing.expectEqualStrings("", report.argv);
        try testing.expect(report.clear);
    }
    {
        // Exact replay of the first report: ignored, so the command stays
        // cleared instead of coming back.
        const cmd = S.send(&p, argv_body, &mac, token);
        try testing.expect(cmd.verify(&state, now, .posix) == null);
    }

    // A legitimate clear followed by a new command in the same second is
    // accepted because it is a different report.
    {
        const cmd = S.send(&p, new_body, &mac, token);
        const report = cmd.verify(&state, now, .posix).?;
        try testing.expectEqualStrings("Y2F0", report.argv);
    }
    // Repeating that exact report is ignored.
    {
        const cmd = S.send(&p, new_body, &mac, token);
        try testing.expect(cmd.verify(&state, now, .posix) == null);
    }
    // A later second accepts the same body again.
    {
        const cmd = S.send(&p, "pid=42:time=1795543201:argv=Y2F0", &mac, token);
        const report = cmd.verify(&state, now + 1, .posix).?;
        try testing.expectEqualStrings("Y2F0", report.argv);
    }

    // A state with history but no token, as a snapshot restore leaves it,
    // accepts nothing: not a report signed with the empty token, which
    // needs no secret at all, and not one signed with the real token. The
    // history it carries is for another process, so nothing about this
    // report's pid or time refuses it: only the missing token does. With
    // the token set, the same report signed with it is accepted, which
    // shows the history was never what stood in the way.
    var restored = State.fromHistory(.{});
    try testing.expect(restored.token.len == 0);
    const fresh_body = "pid=4242:time=1795543200:argv=bnZpbQ==";
    try testing.expect(S.send(&p, fresh_body, &mac, "").verify(&restored, now, .posix) == null);
    try testing.expect(S.send(&p, fresh_body, &mac, token).verify(&restored, now, .posix) == null);
    try testing.expect(restored.history.isEmpty());
    try restored.setToken(token);
    try testing.expect(S.send(&p, fresh_body, &mac, token).verify(&restored, now, .posix) != null);
    try testing.expect(!restored.history.isEmpty());
    // Replacing the token keeps the history: a report from before the one
    // just accepted is still refused as older, whatever signed it.
    try restored.setToken("another-dummy-token-replace-me");
    var older_buf: [64]u8 = undefined;
    const older = try std.fmt.bufPrint(&older_buf, "pid=4242:time={d}:argv=Y2F0", .{now - 1});
    try testing.expect(S.send(&p, older, &mac, "another-dummy-token-replace-me").verify(&restored, now, .posix) == null);
    try testing.expect(S.send(&p, older, &mac, token).verify(&restored, now, .posix) == null);

    // A hand-built command with a short mac is refused, not sliced out of
    // bounds.
    const short: Command = .{ .body = argv_body, .mac = "c651" };
    try testing.expect(short.verify(&state, now, .posix) == null);
}

test "OSC 7577: a clear is never dropped by the same-second digest cap" {
    const testing = std.testing;
    const now = 1795543200;

    const S = struct {
        fn send(p: *Parser, body: []const u8, mac_buf: *[64]u8) Command {
            var sha: Sha256 = .init(.{});
            sha.update(body);
            sha.update(":dummy-token-replace-me");
            const mac = std.fmt.bytesToHex(sha.finalResult(), .lower);
            @memcpy(mac_buf, &mac);
            p.reset();
            p.nextSlice("7577;");
            p.nextSlice(body);
            p.nextSlice(":mac=");
            p.nextSlice(mac_buf);
            return p.end('\x1b').?.program_resume;
        }
    };

    var p: Parser = .init(null);
    defer p.deinit();
    var state: State = try .init("dummy-token-replace-me");
    var mac: [64]u8 = undefined;
    var body_buf: [64]u8 = undefined;

    // Eight distinct reports from one process in one second fill its
    // digest set.
    for ([_][]const u8{ "Y2F0", "ZG9n", "YmlyZA==", "ZmlzaA==", "bGlvbg==", "dGlnZXI=", "d29sZg==", "YmVhcg==" }) |a| {
        const cmd = S.send(&p, try std.fmt.bufPrint(&body_buf, "pid=42:time={d}:argv={s}", .{ now, a }), &mac);
        try testing.expect(cmd.verify(&state, now, .posix) != null);
    }
    try testing.expectEqual(
        @as(u8, State.History.max_macs_per_second),
        state.history.entries[0].mac_count,
    );

    // A ninth distinct command is ignored: the eighth stays current.
    const ninth = S.send(&p, "pid=42:time=1795543200:argv=emVicmE=", &mac);
    try testing.expect(ninth.verify(&state, now, .posix) == null);
    try testing.expectEqual(@as(u8, State.History.max_macs_per_second), state.history.entries[0].mac_count);

    // The clear that follows in the same second still lands, and reaches
    // the embedder as a clear rather than as a rejected report.
    const clear = S.send(&p, "pid=42:time=1795543200:clear=1", &mac).verify(&state, now, .posix);
    try testing.expect(clear != null);
    try testing.expectEqualStrings("", clear.?.argv);
    try testing.expect(clear.?.clear);

    // Replaying that clear is harmless and so is ignored like any repeat.
    const replay = S.send(&p, "pid=42:time=1795543200:clear=1", &mac);
    try testing.expect(replay.verify(&state, now, .posix) == null);
}

test "OSC 7577: eviction does not reopen a same-second cleared command" {
    const testing = std.testing;
    const now = 1795543200;

    const S = struct {
        fn send(p: *Parser, body: []const u8, mac_buf: *[64]u8) Command {
            var sha: Sha256 = .init(.{});
            sha.update(body);
            sha.update(":dummy-token-replace-me");
            const mac = std.fmt.bytesToHex(sha.finalResult(), .lower);
            @memcpy(mac_buf, &mac);
            p.reset();
            p.nextSlice("7577;");
            p.nextSlice(body);
            p.nextSlice(":mac=");
            p.nextSlice(mac_buf);
            return p.end('\x1b').?.program_resume;
        }
    };

    var p: Parser = .init(null);
    defer p.deinit();
    var state: State = try .init("dummy-token-replace-me");
    var mac: [64]u8 = undefined;
    var body_buf: [64]u8 = undefined;

    const argv_body = "pid=42:time=1795543200:argv=bnZpbQ==";
    _ = S.send(&p, argv_body, &mac).verify(&state, now, .posix).?;
    _ = S.send(&p, "pid=42:time=1795543200:clear=1", &mac).verify(&state, now, .posix).?;
    try testing.expect(S.send(&p, argv_body, &mac).verify(&state, now, .posix) == null);

    // Fifteen other processes report in the same second, which fills the
    // table with pid 42. None of them is from a later second, so none
    // displaces pid 42's digest set.
    for (100..115) |pid| {
        const cmd = S.send(&p, try std.fmt.bufPrint(&body_buf, "pid={d}:time=1795543200:argv=bnZpbQ==", .{pid}), &mac);
        try testing.expect(cmd.verify(&state, now, .posix) != null);
    }
    // A sixteenth other process in the same second is ignored rather than
    // evicting an entry whose second can still be replayed.
    const seventeenth = S.send(&p, "pid=116:time=1795543200:argv=bnZpbQ==", &mac);
    try testing.expect(seventeenth.verify(&state, now, .posix) == null);
    try testing.expect(!state.history.isEmpty());

    // The cleared command still cannot come back.
    try testing.expect(S.send(&p, argv_body, &mac).verify(&state, now, .posix) == null);

    // From a later second a new process is admitted again, and its own
    // same-second repeat is refused.
    const later = S.send(&p, "pid=116:time=1795543201:argv=bnZpbQ==", &mac);
    try testing.expect(later.verify(&state, now + 1, .posix) != null);
    try testing.expect(S.send(&p, "pid=116:time=1795543201:argv=bnZpbQ==", &mac).verify(&state, now + 1, .posix) == null);
}

test "OSC 7577: future-dated reports cannot lock other processes out" {
    const testing = std.testing;
    const now = 1795543200;

    const S = struct {
        fn send(p: *Parser, body: []const u8, mac_buf: *[64]u8) Command {
            var sha: Sha256 = .init(.{});
            sha.update(body);
            sha.update(":dummy-token-replace-me");
            const mac = std.fmt.bytesToHex(sha.finalResult(), .lower);
            @memcpy(mac_buf, &mac);
            p.reset();
            p.nextSlice("7577;");
            p.nextSlice(body);
            p.nextSlice(":mac=");
            p.nextSlice(mac_buf);
            return p.end('\x1b').?.program_resume;
        }
    };

    var p: Parser = .init(null);
    defer p.deinit();
    var state: State = try .init("dummy-token-replace-me");
    var mac: [64]u8 = undefined;
    var body_buf: [64]u8 = undefined;

    // A report dated ahead of the clock is ignored, however slightly, so
    // it can never become the floor for other processes.
    for (200..216) |pid| {
        const cmd = S.send(&p, try std.fmt.bufPrint(&body_buf, "pid={d}:time={d}:argv=bnZpbQ==", .{ pid, now + 60 }), &mac);
        try testing.expect(cmd.verify(&state, now, .posix) == null);
    }
    try testing.expect(state.history.isEmpty());

    // An honest report at the clock is accepted, and so is one from the
    // last second inside the window.
    const honest = S.send(&p, "pid=999:time=1795543200:argv=bnZpbQ==", &mac);
    try testing.expect(honest.verify(&state, now, .posix) != null);
    const old = S.send(&p, "pid=998:time=1795543140:argv=bnZpbQ==", &mac);
    try testing.expect(old.verify(&state, now, .posix) != null);
}

test "OSC 7577: paths" {
    const testing = std.testing;

    // A report's paths follow the system the program runs on, so both
    // rules are tested everywhere. A first argument is accepted if it is a
    // command name or an absolute path.
    const cases = [_]struct {
        path: []const u8,
        posix: bool,
        windows: bool,
        name: bool = false,
    }{
        .{ .path = "", .posix = false, .windows = false },
        .{ .path = "nvim", .posix = false, .windows = false, .name = true },
        .{ .path = "nvim.exe", .posix = false, .windows = false, .name = true },
        .{ .path = ".", .posix = false, .windows = false, .name = true },
        .{ .path = "-S", .posix = false, .windows = false },
        .{ .path = "bin/x", .posix = false, .windows = false },
        .{ .path = "bin\\x", .posix = false, .windows = false },
        .{ .path = "/", .posix = true, .windows = false },
        .{ .path = "/usr/bin/nvim", .posix = true, .windows = false },
        .{ .path = "/C:/Users/me", .posix = true, .windows = false },
        .{ .path = "\\code", .posix = false, .windows = false },
        .{ .path = "C:", .posix = false, .windows = false },
        .{ .path = "C:x", .posix = false, .windows = false },
        .{ .path = "C:\\", .posix = false, .windows = true },
        .{ .path = "C:/x", .posix = false, .windows = true },
        .{ .path = "c:\\x\\nvim.exe", .posix = false, .windows = true },
        .{ .path = "\\\\srv\\share", .posix = false, .windows = true },
        .{ .path = "\\\\srv\\\\share", .posix = false, .windows = true },
        .{ .path = "//srv/share/x", .posix = true, .windows = true },
        .{ .path = "\\\\srv", .posix = false, .windows = false },
        .{ .path = "\\\\srv\\", .posix = false, .windows = false },
        .{ .path = "\\\\\\srv\\share", .posix = false, .windows = false },
        .{ .path = "\\\\?\\C:\\x", .posix = false, .windows = false },
        .{ .path = "\\\\.\\pipe\\x", .posix = false, .windows = false },
    };
    for (cases) |case| {
        errdefer std.debug.print("path: {s}\n", .{case.path});
        try testing.expectEqual(case.posix, PathType.posix.isAbsolute(case.path));
        try testing.expectEqual(case.windows, PathType.windows.isAbsolute(case.path));
        try testing.expectEqual(case.name, PathType.isCommandName(case.path));
    }
}

test "OSC 7577: history" {
    const testing = std.testing;
    const mac = [Sha256.digest_length]u8;

    var history: State.History = .{};
    const m1: mac = @splat(1);
    const m2: mac = @splat(2);
    const m3: mac = @splat(3);
    const now: u64 = 1000;

    // A replay of an older report is refused. The same second is allowed
    // for a different report, and other processes are not affected.
    try testing.expect(history.advance(1, 100, m1, now, false));
    try testing.expect(!history.advance(1, 100, m1, now, false));
    try testing.expect(history.advance(1, 100, m2, now, false));
    try testing.expect(history.advance(1, 105, m1, now, false));
    try testing.expect(!history.advance(1, 100, m1, now, false));
    try testing.expect(!history.advance(1, 105, m1, now, false));
    try testing.expect(history.advance(1, 105, m2, now, false));
    try testing.expect(history.advance(2, 90, m1, now, false));

    // Fill the table, then report again without taking a new entry.
    for (3..State.History.max_entries + 1) |pid| {
        try testing.expect(history.advance(@intCast(pid), 200 + pid, m1, now, false));
    }
    try testing.expect(!history.advance(3, 203, m1, now, false));
    try testing.expect(history.advance(3, 203, m2, now, false));
    try testing.expect(!history.advance(3, 202, m3, now, false));

    // One more process replaces pid 2, the oldest, because it reports
    // from a later second.
    try testing.expect(history.advance(100, 300, m1, now, false));
    try testing.expect(!history.advance(100, 299, m2, now, false));

    // pid 2 is forgotten. Its reports are refused until they are from a
    // later second than the oldest one still remembered, pid 1 at 105.
    // So are a new process's.
    try testing.expect(!history.advance(2, 91, m1, now, false));
    try testing.expect(!history.advance(2, 105, m1, now, false));
    try testing.expect(!history.advance(101, 104, m1, now, false));
    try testing.expect(!history.advance(101, 105, m1, now, false));

    // From 106 pid 2 comes back, and replaces pid 1.
    try testing.expect(history.advance(2, 106, m3, now, false));
    try testing.expect(!history.advance(1, 104, m1, now, false));
    try testing.expect(!history.advance(1, 106, m1, now, false));
    try testing.expect(history.advance(16, 216, m2, now, false));
    try testing.expect(!history.advance(16, 216, m2, now, false));
    try testing.expect(!history.advance(100, 299, m2, now, false));
}

test "OSC 7577: history keeps same-second digest sets under pressure" {
    const testing = std.testing;
    const m1: State.History.Mac = @splat(1);
    const m2: State.History.Mac = @splat(2);
    const m3: State.History.Mac = @splat(3);
    const now: u64 = 100;

    // Every entry is from the incoming report's second: nothing may be
    // evicted for a seventeenth process.
    var history: State.History = .{};
    for (1..State.History.max_entries + 1) |pid| {
        try testing.expect(history.advance(@intCast(pid), 100, m1, now, false));
    }
    try testing.expect(!history.advance(State.History.max_entries + 1, 100, m1, now, false));
    try testing.expectEqual(@as(u32, 1), history.entries[0].pid);

    // The exploit in one go: pid 1 reports and is cleared; the table is
    // full of the same second; a new process reports; pid 1 reports a new
    // command; the pre-clear argv report is replayed. The replay must be
    // refused, which it is because pid 1 was never evicted.
    var state_history: State.History = .{};
    try testing.expect(state_history.advance(1, 100, m1, now, false));
    for (2..State.History.max_entries + 1) |pid| {
        try testing.expect(state_history.advance(@intCast(pid), 100, m1, now, false));
    }
    try testing.expect(!state_history.advance(50, 100, m1, now, false));
    try testing.expect(state_history.advance(1, 100, m2, now, false));
    try testing.expect(!state_history.advance(1, 100, m1, now, false));

    // A later second does evict, strictly oldest first.
    try testing.expect(state_history.advance(50, 101, m1, now, false));
    try testing.expectEqual(@as(u32, 50), state_history.entries[0].pid);

    // The cap: eight distinct reports are remembered; a ninth command is
    // ignored and leaves the count at eight; a clear is still admitted and
    // takes the slot of the oldest digest, so its repeat is refused. The
    // digest it replaced is forgotten: that is the trade the cap makes.
    var capped: State.History = .{};
    var first: State.History.Mac = @splat(0);
    first[0] = 1;
    for (0..State.History.max_macs_per_second) |i| {
        var digest: State.History.Mac = @splat(0);
        digest[0] = @intCast(i + 1);
        try testing.expect(capped.advance(7, 100, digest, now, false));
    }
    try testing.expectEqual(@as(u8, State.History.max_macs_per_second), capped.entries[0].mac_count);
    try testing.expectEqual(@as(u8, 0), capped.entries[0].mac_next);
    try testing.expect(!capped.advance(7, 100, m3, now, false));
    try testing.expectEqual(@as(u8, State.History.max_macs_per_second), capped.entries[0].mac_count);
    try testing.expect(capped.advance(7, 100, m3, now, true));
    try testing.expectEqual(@as(u8, State.History.max_macs_per_second), capped.entries[0].mac_count);
    try testing.expectEqual(@as(u8, 1), capped.entries[0].mac_next);
    try testing.expect(!capped.advance(7, 100, m3, now, true));
    // The report whose digest the clear replaced is no longer recognised,
    // so as a command past the cap it is simply ignored, as any ninth
    // distinct command is.
    try testing.expect(!capped.advance(7, 100, first, now, false));
}

test "OSC 7577: history snapshot codec" {
    const testing = std.testing;

    const m3: State.History.Mac = @splat(3);
    const m7: State.History.Mac = @splat(7);
    const m8: State.History.Mac = @splat(8);
    const m9: State.History.Mac = @splat(9);
    const m10: State.History.Mac = @splat(10);
    const m11: State.History.Mac = @splat(11);
    const now: u64 = 2000;

    var history: State.History = .{};
    try testing.expect(history.isEmpty());
    try testing.expect(history.advance(42, 1000, m7, now, false));
    try testing.expect(history.advance(42, 1000, m8, now, false));
    try testing.expect(history.advance(7, 2000, m9, now, false));
    try testing.expect(!history.isEmpty());

    var buf: std.Io.Writer.Allocating = .init(testing.allocator);
    defer buf.deinit();
    try history.encode(&buf.writer);
    // Two entries: the count, then each with its header and digests.
    try testing.expectEqual(
        @as(usize, 2 + 2 * State.History.entry_header_len + 3 * Sha256.digest_length),
        buf.written().len,
    );

    var restored = try State.History.decode(buf.written());
    try testing.expect(!restored.isEmpty());
    try testing.expectEqualDeep(history, restored);
    try testing.expect(!restored.advance(42, 1000, m7, now, false));
    try testing.expect(!restored.advance(42, 1000, m8, now, false));
    try testing.expect(restored.advance(42, 1000, m10, now, false));
    try testing.expect(!restored.advance(42, 999, m11, now, false));

    // A restored state has no token and accepts nothing until one is set.
    const state = State.fromHistory(restored);
    try testing.expect(state.token.len == 0);

    // The next slot survives the round trip too: a full set whose clear
    // replaced one digest refuses that clear's repeat after a snapshot.
    var full: State.History = .{};
    for (0..State.History.max_macs_per_second) |n| {
        var digest: State.History.Mac = @splat(0);
        digest[0] = @intCast(n + 1);
        try testing.expect(full.advance(7, 100, digest, now, false));
    }
    try testing.expect(full.advance(7, 100, m3, now, true));
    var full_buf: std.Io.Writer.Allocating = .init(testing.allocator);
    defer full_buf.deinit();
    try full.encode(&full_buf.writer);
    var full_restored = try State.History.decode(full_buf.written());
    try testing.expectEqualDeep(full, full_restored);
    try testing.expect(!full_restored.advance(7, 100, m3, now, true));

    // One entry, little-endian: count, pid, time, mac count, next slot,
    // digest.
    const entry = struct {
        const len = 2 + State.History.entry_header_len + Sha256.digest_length;

        fn build(pid: u32, time: u64, digest: u8, mac_count: u8, mac_next: u8) [len]u8 {
            var bytes: [len]u8 = @splat(0);
            std.mem.writeInt(u16, bytes[0..2], 1, .little);
            std.mem.writeInt(u32, bytes[2..6], pid, .little);
            std.mem.writeInt(u64, bytes[6..14], time, .little);
            bytes[14] = mac_count;
            bytes[15] = mac_next;
            @memset(bytes[16..], digest);
            return bytes;
        }
    };

    // Malformed payloads are refused: empty, short, a free entry (zero
    // pid or time), a time no clock will reach, a digest count out of
    // range, a next slot out of range, a digest list shorter than its
    // count, trailing bytes, and a repeated pid.
    try testing.expectError(error.InvalidHistory, State.History.decode(&.{}));
    try testing.expectError(error.InvalidHistory, State.History.decode(&.{ 0, 0, 0 }));
    try testing.expectError(error.InvalidHistory, State.History.decode(&entry.build(0, 1000, 1, 1, 0)));
    try testing.expectError(error.InvalidHistory, State.History.decode(&entry.build(42, 0, 1, 1, 0)));
    try testing.expectError(
        error.InvalidHistory,
        State.History.decode(&entry.build(42, State.History.max_decoded_time + 1, 1, 1, 0)),
    );
    try testing.expectError(
        error.InvalidHistory,
        State.History.decode(&entry.build(42, std.math.maxInt(u64), 1, 1, 0)),
    );
    try testing.expectError(error.InvalidHistory, State.History.decode(&entry.build(42, 1000, 1, 0, 0)));
    try testing.expectError(
        error.InvalidHistory,
        State.History.decode(&entry.build(42, 1000, 1, State.History.max_macs_per_second + 1, 0)),
    );
    try testing.expectError(
        error.InvalidHistory,
        State.History.decode(&entry.build(42, 1000, 1, 1, State.History.max_macs_per_second)),
    );
    try testing.expectError(error.InvalidHistory, State.History.decode(&entry.build(42, 1000, 1, 2, 0)));
    {
        var truncated = entry.build(42, 1000, 1, 1, 0);
        try testing.expectError(error.InvalidHistory, State.History.decode(truncated[0 .. truncated.len - 1]));
        truncated[0] = 2;
        var trailing = truncated ++ [_]u8{0};
        trailing[0] = 1;
        try testing.expectError(error.InvalidHistory, State.History.decode(&trailing));
    }
    {
        // Two entries for the same pid.
        var two: [2 * entry.len - 2]u8 = undefined;
        @memcpy(two[0..entry.len], &entry.build(42, 1000, 1, 1, 0));
        @memcpy(two[entry.len..], entry.build(42, 1001, 2, 1, 0)[2..]);
        std.mem.writeInt(u16, two[0..2], 2, .little);
        try testing.expectError(error.InvalidHistory, State.History.decode(&two));
        // Two distinct pids are fine, and the latest time decodes.
        std.mem.writeInt(u32, two[entry.len..][0..4], 43, .little);
        const ok = try State.History.decode(&two);
        try testing.expectEqual(@as(u32, 43), ok.entries[1].pid);
        try testing.expectEqual(@as(u64, 1001), ok.entries[1].time);
    }
    {
        // An entry at the latest allowed time is accepted.
        const latest = try State.History.decode(&entry.build(42, State.History.max_decoded_time, 1, 1, 0));
        try testing.expectEqual(State.History.max_decoded_time, latest.entries[0].time);
    }
}

test "OSC 7577: token" {
    const testing = std.testing;

    const long: [65]u8 = @splat('a');
    for ([_]usize{ 22, 64 }) |len| _ = try State.Token.init(long[0..len]);
    for ([_]usize{ 0, 21, 65 }) |len| {
        try testing.expectError(error.InvalidToken, State.Token.init(long[0..len]));
    }
    for (0..256) |c| {
        var buf: [22]u8 = @splat('a');
        buf[10] = @intCast(c);
        const valid = std.ascii.isAlphanumeric(buf[10]) or c == '_' or c == '-';
        if (valid) _ = try State.Token.init(&buf) else try testing.expectError(
            error.InvalidToken,
            State.Token.init(&buf),
        );
    }
}

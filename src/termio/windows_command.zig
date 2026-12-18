//! Windows command-line shaping for the exec backend.
//!
//! This module owns how a configured command becomes the argv Windows
//! receives: when a shell command needs cmd.exe metacharacter wrapping,
//! how a configured shell is tokenized, which shells receive a UTF-8
//! console preamble, and how that preamble is injected into plain argv,
//! cmd `/C`/`/K` scripts, pwsh `-Command` scripts, pwsh
//! `-EncodedCommand` values, and manually configured Git Bash (winpty).

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const global = @import("../global.zig");
const configpkg = @import("../config.zig");
const internal_os = @import("../os/main.zig");
const Command = @import("../Command.zig");

const log = std.log.scoped(.io_exec);
const log_validate = std.log.scoped(.validate_transport);

/// Prepare direct argv on Windows: apply the UTF-8 console preamble and
/// wrap a manually configured Git Bash with winpty.
pub fn prepareDirect(
    alloc: Allocator,
    args: []const [:0]const u8,
    utf8_console: configpkg.Config.Utf8Console,
) Allocator.Error![]const [:0]const u8 {
    if (comptime builtin.target.os.tag != .windows) return args;
    const with_preamble = try maybeInjectUtf8Preamble(alloc, args, utf8_console);
    return maybeWrapGitBashWithWinpty(alloc, with_preamble);
}

/// Build the Windows argv for a configured shell command. Metachar-free
/// commands are tokenized and spawned directly (resolving bare cmd.exe via
/// `%COMSPEC%`); commands needing cmd.exe are wrapped in
/// `<WINDIR>\System32\cmd.exe /C`. Both routes then apply the UTF-8 console
/// preamble and winpty wrapping.
pub fn prepareShell(
    alloc: Allocator,
    v: []const u8,
    utf8_console: configpkg.Config.Utf8Console,
) (Allocator.Error || error{SystemError})![]const [:0]const u8 {
    // On Windows we only fall back to `cmd.exe /C <cmd>` when
    // the command actually needs cmd.exe features (pipes,
    // redirects, chaining, env expansion). Otherwise we parse
    // the string into argv and spawn directly.
    //
    // Why: `cmd.exe /C <cmd>` does NOT exec-replace itself
    // with <cmd>, unlike `/bin/sh -c <cmd>` on POSIX where
    // sh often optimizes into an exec of the final command.
    // Wrapping therefore makes cmd.exe the spawned process
    // and the parent of the user's shell. That means
    // `command = pwsh.exe` ends up with args[0] = cmd.exe,
    // ConPTY attaches to cmd.exe, and any process
    // classification that looks at args[0] (e.g. the shell
    // identity used to pick a UTF-8 preamble) sees the wrapper
    // instead of the configured shell. Spawning directly
    // fixes all three.
    if (!windowsShellNeedsCmdWrapping(v)) windows_direct: {
        var args: std.ArrayList([:0]const u8) = .empty;
        errdefer args.deinit(alloc);

        var iter = try std.process.Args.IteratorGeneral(.{}).init(
            alloc,
            v,
        );
        defer iter.deinit();

        while (iter.next()) |arg| {
            const copy = try alloc.dupeSentinel(u8, arg, 0);
            try args.append(alloc, copy);
        }

        // Parser produced nothing usable (empty or
        // whitespace-only command): fall through to cmd.exe
        // wrapping so the error surfaces from cmd.exe rather
        // than from an empty argv here.
        if (args.items.len == 0) {
            args.deinit(alloc);
            break :windows_direct;
        }

        // If the user explicitly configured shell = "cmd.exe"
        // (the default) with no further args, resolve via
        // %COMSPEC% which is the documented path to the
        // current command processor. Other values are
        // passed as-is and resolved by Command.startWindows.
        if (args.items.len == 1 and
            std.ascii.eqlIgnoreCase(args.items[0], "cmd.exe"))
        {
            if (global.environ().getAlloc(alloc, "COMSPEC")) |comspec| {
                args.items[0] = try alloc.dupeSentinel(u8, comspec, 0);
            } else |_| {}
        }

        const direct_args = try args.toOwnedSlice(alloc);
        const with_preamble = try maybeInjectUtf8Preamble(
            alloc,
            direct_args,
            utf8_console,
        );
        return maybeWrapGitBashWithWinpty(alloc, with_preamble);
    }

    // Command contains cmd.exe metacharacters (or parsing
    // produced no tokens). Let cmd.exe handle it.
    var args: std.ArrayList([:0]const u8) = try .initCapacity(alloc, 4);
    defer args.deinit(alloc);

    // Note we don't free any of the memory below since it is
    // allocated in the arena.
    const windir = global.environ().getAlloc(
        alloc,
        "WINDIR",
    ) catch |err| {
        log.warn("failed to get WINDIR, cannot run shell command err={}", .{err});
        return error.SystemError;
    };
    const cmd = try std.fs.path.joinZ(alloc, &[_][]const u8{
        windir,
        "System32",
        "cmd.exe",
    });

    // Gate on the encoding policy directly. The chcp
    // prepend runs the cmd under ConPTY; utf8-console = never
    // is a real kill switch, and `auto` (resolved to
    // `.always` on non-CJK Windows) still forces UTF-8
    // across the whole pipeline.
    const script: [:0]const u8 = if (resolveUtf8Console(utf8_console) == .always)
        try alloc.printSentinel(
            "chcp 65001 >nul && {s}",
            .{v},
            0,
        )
    else
        try alloc.dupeSentinel(u8, v, 0);

    try args.append(alloc, cmd);
    try args.append(alloc, "/C");
    try args.append(alloc, script);
    return args.toOwnedSlice(alloc);
}

/// Returns true if `s` contains any cmd.exe metacharacter that would
/// actually need cmd.exe to interpret (pipes, redirects, chaining,
/// grouping, escape, env expansion, delayed expansion). If it returns
/// false we can safely tokenize `s` ourselves and spawn the first
/// token directly. Quotes are intentionally not in the list: they're
/// handled by the argv tokenizer.
fn windowsShellNeedsCmdWrapping(s: []const u8) bool {
    for (s) |c| switch (c) {
        '&', '|', '<', '>', '(', ')', '^', '%', '!' => return true,
        else => {},
    };
    return false;
}

/// Prepend winpty to a manually-configured Git-for-Windows / MSYS2
/// `bash.exe` so its job-control init sees a MinTTY-compatible PTY under
/// ConPTY instead of emitting "cannot set terminal process group (-1):
/// Inappropriate ioctl for device" + "no job control in this shell".
///
/// This gives a manual `command = "C:\Program Files\Git\bin\bash.exe"`
/// the same winpty/ConPTY job-control bridge that the profile-discovery
/// probes (GitBashProbe, Msys2Probe) build into their command strings.
/// (The probes additionally append `--login -i`; here the user owns
/// their own flags, so we only prepend winpty.)
///
/// Gated narrowly so we never wrap the wrong bash:
///   - args[0] must identify as bash (basename `bash`/`bash.exe`).
///   - args[0] must be an absolute path. Bare `bash` is left alone: on a
///     normal PATH it resolves to C:\Windows\System32\bash.exe (the WSL
///     launcher, which must NOT be winpty-wrapped), and PATH-resolving
///     here would duplicate Command.startWindows. A relative path is also
///     left alone: it can't be validated by accessAbsolute below (which
///     requires an absolute path). Both degrade gracefully to the
///     pre-existing behavior.
///   - a winpty.exe must exist adjacent to the bash (see
///     windows_shell.winptyCandidatePaths). System32 has none, so WSL is
///     excluded; a discovered profile's args[0] is winpty (not bash), so
///     there is no double-wrap.
///
/// When no wrap applies the input `args` slice is returned unchanged.
/// Both input and output are owned by the caller's arena.
fn maybeWrapGitBashWithWinpty(
    alloc: Allocator,
    args: []const [:0]const u8,
) Allocator.Error![]const [:0]const u8 {
    if (comptime builtin.target.os.tag != .windows) return args;
    if (args.len == 0) return args;
    if (internal_os.windows_shell.identify(args[0]) != .bash) return args;

    // Absolute path only (see doc comment): bare/relative bash is skipped,
    // and an absolute path satisfies accessAbsolute's precondition below.
    if (!std.fs.path.isAbsoluteWindows(std.mem.trim(u8, args[0], "\"' \t\r\n")))
        return args;

    // Best effort: an allocation failure here just skips the wrap rather
    // than failing the spawn.
    const candidates = internal_os.windows_shell.winptyCandidatePaths(alloc, args[0]) catch return args;

    const winpty: []const u8 = found: {
        for (candidates) |c| {
            std.Io.Dir.accessAbsolute(global.io(), c, .{}) catch continue;
            break :found c;
        }
        return args;
    };

    const out = try alloc.alloc([:0]const u8, args.len + 1);
    out[0] = try alloc.dupeSentinel(u8, winpty, 0);
    @memcpy(out[1..], args);
    return out;
}

/// Inject a shell-specific UTF-8 codepage setup into argv when the
/// resolved utf8-console policy is `always`. Skips when the user
/// configured `never` or when `auto` resolved to `never` (CJK ACP).
///
/// Why pwsh needs this under ConPTY (the sole Windows transport):
/// CreatePseudoConsole spawns conhost at the system OEM CP regardless
/// of parent state, so the child needs an explicit
/// `[Console]::OutputEncoding = ...` to talk UTF-8.
///
/// Other VT-aware shells (bash, wsl, ssh, nu, fish, zsh, elvish,
/// xonsh) short-circuit on the Preamble.none guard.
///
/// Callers own both the input `args` and the returned slice; when no
/// injection is needed the returned slice aliases `args` (no copy).
fn maybeInjectUtf8Preamble(
    alloc: Allocator,
    args: []const [:0]const u8,
    utf8_console: configpkg.Config.Utf8Console,
) Allocator.Error![]const [:0]const u8 {
    if (comptime builtin.target.os.tag != .windows) return args;
    if (args.len == 0) return args;

    // Honor the user kill switch first. `.auto` resolves against the
    // system ACP and collapses to `.always` on Western Windows (the
    // common case) or `.never` on default-locale CJK Windows where
    // forcing UTF-8 would mojibake legacy double-byte .bat scripts.
    if (resolveUtf8Console(utf8_console) == .never) return args;

    const preamble = internal_os.windows_shell.utf8Preamble(args[0]);
    if (preamble == .none) return args;

    // If the user passed a flag that already consumes "the rest of the
    // command line" (cmd `/C`/`/K`, pwsh `-Command`), we can still get
    // UTF-8 by *wrapping* their script instead of appending to argv.
    // `-EncodedCommand` is handled similarly by decoding the base64
    // UTF-16LE, prepending the setup, and re-encoding (see
    // `wrapEncodedCommand`). `-File` is the one case we still bail on:
    // its script lives in a file we must not modify. For pwsh scripts
    // whose first non-whitespace token must stay first-statement
    // (`param(...)`, `#requires`, `{ ... }`) we also bail, because
    // prepending demotes those constructs silently.
    switch (findPreambleConflict(args, preamble)) {
        .none => return appendSuffix(alloc, args, preamble),
        // cmd re-parses its `/C`/`/K` command line. A single-element tail
        // is the script itself and is written verbatim (the builder wraps
        // it in the one pair cmd needs); a multi-element tail is
        // re-serialized with MS-C-runtime argv quoting to round-trip.
        .cmd_script => |idx| return wrapScript(alloc, args, idx, preamble.prefix(), true),
        .pwsh_command => |idx| {
            if (pwshTailRequiresFirstStatement(args[idx + 1 ..])) |reason| {
                log.debug(
                    "UTF-8 preamble skipped: pwsh -Command script starts with {s} " ++
                        "which must remain the first statement",
                    .{reason},
                );
                return args;
            }
            // pwsh `-Command` takes a SCRIPT string, not an argv array.
            // Re-quoting the tail with argv rules would turn a dot-source
            // like `. 'C:/x/ghostty.ps1'` into the string literal
            // `". 'C:/x/ghostty.ps1'"`, which pwsh prints instead of
            // executing (the integration script then never loads). Join
            // the tail verbatim, matching how pwsh itself concatenates
            // post-`-Command` args into the script.
            return wrapScript(alloc, args, idx, preamble.prefix(), false);
        },
        .pwsh_encoded_command => |idx| {
            if (try wrapEncodedCommand(alloc, args, idx, preamble)) |new_args|
                return new_args;
            // wrapEncodedCommand logs the specific skip reason.
            return args;
        },
        .pwsh_file => |idx| {
            log.debug(
                "UTF-8 preamble skipped: arg[{d}]=\"{s}\" is a -File path we must not modify",
                .{ idx, args[idx] },
            );
            return args;
        },
    }
}

/// `firstStatementReason` applied to the first `-Command` tail arg.
/// Returns null when the tail is empty or prepending our setup is safe.
fn pwshTailRequiresFirstStatement(tail: []const [:0]const u8) ?[]const u8 {
    if (tail.len == 0) return null;
    return firstStatementReason(tail[0]);
}

/// If `script`'s leading token is a pwsh construct that must sit at the
/// top of the script (`param(...)`, `#requires`, or a bare `{ ... }`
/// scriptblock literal), return a short description for the skip log.
/// Returns null when prepending our setup is safe. Shared by the
/// `-Command` (tail) and `-EncodedCommand` (decoded script) paths.
///
/// Rationale:
/// - `param(...)` must be the first statement in a script; moving it
///   lower causes `The param statement can only be used as the first
///   statement in the body of a script`.
/// - `#requires -Version X` directives only take effect when they sit
///   on the first non-comment line; otherwise they are parsed as
///   comments and silently no-op.
/// - A leading `{ ... }` at the top of a `-Command` script is
///   interpreted as a scriptblock *literal* expression (its value is
///   produced and discarded). Our prepend would not change the meaning
///   here but would suppress whatever the user was hoping to observe;
///   the safer choice is to leave their argv as-is.
fn firstStatementReason(script: []const u8) ?[]const u8 {
    const first = std.mem.trimStart(u8, script, " \t\r\n");
    if (first.len == 0) return null;
    if (first[0] == '{') return "a scriptblock literal";
    if (asciiStartsWithIgnoreCase(first, "#requires")) return "a #requires directive";
    if (asciiStartsWithIgnoreCase(first, "param(") or
        asciiStartsWithIgnoreCase(first, "param ("))
        return "a param() block";
    return null;
}

fn asciiStartsWithIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (haystack.len < needle.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[0..needle.len], needle);
}

/// Append the preamble's argv suffix to `args`. Caller owns the result.
fn appendSuffix(
    alloc: Allocator,
    args: []const [:0]const u8,
    preamble: internal_os.windows_shell.Preamble,
) Allocator.Error![]const [:0]const u8 {
    const suffix = preamble.suffix();
    const out = try alloc.alloc([:0]const u8, args.len + suffix.len);
    @memcpy(out[0..args.len], args);
    // The suffix elements are `.rodata` string literals; they outlive
    // any arena and spawning reads them during CreateProcess. No dupe
    // needed, matching how `"/C"` is appended inline elsewhere here.
    @memcpy(out[args.len..], suffix);
    return out;
}

/// Wrap the user-supplied script that sits at `args[flag_idx+1..]` by
/// prepending `prefix_text` and collapsing the tail into a single argv
/// element. Produces `args[0..flag_idx+1] ++ [prefix_text ++ tail]`.
///
/// `quote_tail` selects how the tail is serialized (see
/// `buildWrappedScript` for the full rationale): `true` re-quotes each
/// arg with MS-C-runtime rules for cmd `/C`/`/K`; `false` writes the
/// tail verbatim for pwsh `-Command` (whose value is script text, not
/// an argv array). The cmd `/C` interaction described below applies
/// only to the quoted (`true`) path.
///
/// Quoted path: a single-element tail is the script itself and is
/// written verbatim (see `buildWrappedScript` for why re-quoting it
/// composes a line cmd.exe cannot run). A multi-element tail is
/// re-serialized with MS-C-runtime quoting rules, so a token that
/// contains whitespace is re-wrapped in quotes when joined back and
/// `C:\Program Files` survives the round trip. A token containing a
/// literal double quote does not: see the limits on `writeQuotedArg`.
/// Whatever we write, cmd.exe re-tokenizes the script itself, so it has
/// to reach cmd byte for byte; that is why
/// `windowsCreateCommandLine` in Command.zig writes the script verbatim
/// inside a single quote pair instead of escaping it again.
///
/// When `flag_idx+1 == args.len` (flag is the last arg, so there is
/// nothing to wrap) we leave argv alone rather than fabricate a bare
/// preamble that would change how the shell interprets the flag.
fn wrapScript(
    alloc: Allocator,
    args: []const [:0]const u8,
    flag_idx: usize,
    prefix_text: []const u8,
    quote_tail: bool,
) Allocator.Error![]const [:0]const u8 {
    const head = args[0 .. flag_idx + 1];
    const tail = args[flag_idx + 1 ..];
    if (tail.len == 0) return args;

    // `std.Io.Writer.Allocating`'s drain can only fail with
    // `error.WriteFailed`, and the backing is our own allocator, so
    // the only realistic cause is OOM. Fold the single inner function
    // into one `catch` to keep the hot path readable.
    const wrapped = buildWrappedScript(alloc, prefix_text, tail, quote_tail) catch
        return error.OutOfMemory;

    const out = try alloc.alloc([:0]const u8, head.len + 1);
    @memcpy(out[0..head.len], head);
    out[head.len] = wrapped;
    return out;
}

/// Inject the pwsh UTF-8 preamble into a `-EncodedCommand` value
/// (`args[idx+1]`), which is base64 of a UTF-16LE script. Returns a
/// fresh argv whose value is re-encoded as `prefix ++ original`, or
/// `null` to fall back to the original argv (each path logs its reason)
/// when the value is missing, not padded/valid base64, not even-length
/// UTF-16LE, not valid UTF-16, or begins with a construct that must
/// remain the first statement (`param(`, `#requires`, `{`).
///
/// A leading UTF-16 BOM (U+FEFF) is preserved at the very front of the
/// re-encoded script (ahead of the preamble) and skipped when locating
/// the first statement, so a BOM-prefixed script is neither corrupted
/// nor able to hide a `param(`/`#requires`/`{` from the guard.
///
/// The base64 must be canonically padded (as produced by PowerShell's
/// `[Convert]::ToBase64String(...)`). Unpadded values that PowerShell
/// would still accept fall back rather than risk a mis-decode.
///
/// SECURITY: the prepended text is `preamble.prefix()`, a compile-time
/// constant. The user's decoded script bytes are preserved verbatim
/// after it (same model as `wrapScript`); no user input is interpolated
/// into a new shell string.
fn wrapEncodedCommand(
    alloc: Allocator,
    args: []const [:0]const u8,
    idx: usize,
    preamble: internal_os.windows_shell.Preamble,
) Allocator.Error!?[]const [:0]const u8 {
    if (idx + 1 >= args.len) return null;
    const encoded = args[idx + 1];

    const dec = std.base64.standard.Decoder;
    const decoded_len = dec.calcSizeForSlice(encoded) catch {
        log.debug("UTF-8 preamble skipped: -EncodedCommand value is not valid base64", .{});
        return null;
    };
    const raw = try alloc.alloc(u8, decoded_len);
    defer alloc.free(raw);
    dec.decode(raw, encoded) catch {
        log.debug("UTF-8 preamble skipped: -EncodedCommand value failed base64 decode", .{});
        return null;
    };
    if (raw.len % 2 != 0) {
        log.debug("UTF-8 preamble skipped: -EncodedCommand decoded to odd byte length (not UTF-16LE)", .{});
        return null;
    }

    const u16s = try alloc.alloc(u16, raw.len / 2);
    defer alloc.free(u16s);
    for (u16s, 0..) |*u, i| u.* = std.mem.readInt(u16, raw[i * 2 ..][0..2], .little);

    // A leading UTF-16 BOM (U+FEFF) is kept verbatim at the front of the
    // output (ahead of the preamble) and excluded from the first-statement
    // scan, so it neither lands mid-script nor masks a leading `param(`.
    const has_bom = u16s.len > 0 and u16s[0] == 0xFEFF;
    const script_units = if (has_bom) u16s[1..] else u16s;

    const script_utf8 = std.unicode.utf16LeToUtf8Alloc(alloc, script_units) catch {
        log.debug("UTF-8 preamble skipped: -EncodedCommand is not valid UTF-16LE", .{});
        return null;
    };
    defer alloc.free(script_utf8);

    if (firstStatementReason(script_utf8)) |reason| {
        log.debug(
            "UTF-8 preamble skipped: -EncodedCommand script starts with {s} " ++
                "which must remain the first statement",
            .{reason},
        );
        return null;
    }

    // Build [BOM?] ++ prefix ++ script as UTF-16LE bytes, then
    // base64-encode. preamble.prefix() is ASCII, so each byte maps to
    // exactly one UTF-16 code unit; the user's script units are appended
    // verbatim. Building UTF-16 directly avoids a UTF-8 round-trip (and
    // its InvalidUtf8 error) on text we already hold as UTF-16.
    const prefix = preamble.prefix();
    const bom_len: usize = @intFromBool(has_bom);
    const new_bytes = try alloc.alloc(u8, (bom_len + prefix.len + script_units.len) * 2);
    defer alloc.free(new_bytes);
    if (has_bom) std.mem.writeInt(u16, new_bytes[0..2], 0xFEFF, .little);
    for (prefix, 0..) |c, i|
        std.mem.writeInt(u16, new_bytes[(bom_len + i) * 2 ..][0..2], c, .little);
    for (script_units, 0..) |u, i|
        std.mem.writeInt(u16, new_bytes[(bom_len + prefix.len + i) * 2 ..][0..2], u, .little);

    const enc = std.base64.standard.Encoder;
    const new_b64 = try alloc.allocSentinel(u8, enc.calcSize(new_bytes.len), 0);
    _ = enc.encode(new_b64, new_bytes);

    const out = try alloc.alloc([:0]const u8, args.len);
    @memcpy(out, args);
    out[idx + 1] = new_b64;
    return out;
}

/// Join `tail` after `prefix_text` into a single script element.
///
/// `quote_tail` selects how the tail is serialized:
/// - `true` (cmd `/C`/`/K`): a single-element tail is the script itself
///   and is written verbatim (the builder's cmd branch supplies the one
///   quote pair around it); a multi-element tail is re-quoted per arg
///   with MS-C-runtime rules so cmd, which re-parses its command line,
///   sees the same tokens.
/// - `false` (pwsh `-Command`): write each arg verbatim, space-joined.
///   A pwsh `-Command` value is SCRIPT text, not an argv array; quoting
///   a token that contains spaces (e.g. `. 'C:/x/ghostty.ps1'`) would
///   turn it into a string literal that pwsh prints instead of running.
///   Verbatim space-join matches how pwsh concatenates post-`-Command`
///   args into the script.
fn buildWrappedScript(
    alloc: Allocator,
    prefix_text: []const u8,
    tail: []const [:0]const u8,
    quote_tail: bool,
) ![:0]u8 {
    var buf: std.Io.Writer.Allocating = .init(alloc);
    errdefer buf.deinit();
    const writer = &buf.writer;

    try writer.writeAll(prefix_text);

    // A single-element tail IS the script, not one token of it, so the
    // cmd path writes it verbatim. `windowsCreateCommandLine`'s cmd
    // branch wraps the whole prefix+script in the one quote pair cmd.exe
    // needs; re-quoting the element here would nest a second pair inside
    // it, and after cmd strips the outer pair the script's own quote
    // would sit at the START of the `&&`-right segment, where it makes
    // cmd treat every redirection operator after it as literal text. A
    // `cmd.exe /c <script>` target then exits 1 without running
    // anything (#1184).
    //
    // The one shape the old re-quote served is a single element that is
    // nothing but a space-bearing program path: the re-quote accidentally
    // restored the grouping the caller's shell stripped, and verbatim
    // loses it (cmd fails with `'C:\Program' is not recognized`). Such a
    // path needs its own quotes inside the script; see the test named
    // "bare spaced program path" below.
    if (quote_tail and tail.len == 1) {
        try writer.writeAll(tail[0]);
        return try buf.toOwnedSliceSentinel(0);
    }

    for (tail, 0..) |arg, i| {
        if (i > 0) try writer.writeByte(' ');
        if (quote_tail) try writeQuotedArg(writer, arg) else try writer.writeAll(arg);
    }
    return try buf.toOwnedSliceSentinel(0);
}

/// Serialize `arg` into `writer` using the MS C runtime quoting rules
/// (CommandLineToArgvW inverse). Matches `windowsQuoteArg` in
/// Command.zig byte-for-byte; we duplicate here rather than cross-
/// module to avoid leaking an internal helper, and the per-arg surface
/// area is small enough that drift is easy to audit.
///
/// Note cmd.exe uses its OWN parser for `/C` tokenization (special
/// chars `& | < > ^ ( )`, not CRT-style backslash escaping), so only
/// part of this survives a trip through cmd. A whitespace-bearing token
/// does: the quotes we add are the ones cmd wants, our output has no
/// unescaped cmd metacharacters, and cmd does not consume backslashes.
/// A token containing a literal double quote does NOT: we escape it as
/// `\"`, cmd has no backslash escape and toggles quoting on the quote
/// itself, so the token is mangled and the quote state is inverted for
/// everything after it, which can flip whether a later `&` or `|`
/// separates commands. Fixing that means a second serializer using
/// cmd's own rules (a doubled `""`) for the cmd path only. Do not
/// extend this to emit cmd-specific escape sequences without adding
/// tests.
fn writeQuotedArg(writer: *std.Io.Writer, arg: []const u8) !void {
    if (std.mem.indexOfAny(u8, arg, " \t\n\"") == null) {
        try writer.writeAll(arg);
        return;
    }
    try writer.writeByte('"');
    var backslash_count: usize = 0;
    for (arg) |byte| switch (byte) {
        '\\' => backslash_count += 1,
        '"' => {
            try writer.splatByteAll('\\', backslash_count * 2 + 1);
            try writer.writeByte('"');
            backslash_count = 0;
        },
        else => {
            try writer.splatByteAll('\\', backslash_count);
            try writer.writeByte(byte);
            backslash_count = 0;
        },
    };
    try writer.splatByteAll('\\', backslash_count * 2);
    try writer.writeByte('"');
}

/// Which preamble-conflicting flag the user supplied, and where it
/// sits in argv. The payload index points at the flag itself; the
/// script argument (if any) sits at `idx + 1`.
const PreambleConflict = union(enum) {
    none,
    /// cmd.exe `/C` or `/K`: everything after is a command string we
    /// can safely prepend `chcp 65001 >nul && ` to.
    cmd_script: usize,
    /// pwsh `-Command`: the tail is a script we can prepend the
    /// `[Console]::*Encoding = ...` setup to.
    pwsh_command: usize,
    /// pwsh `-File`: the tail is a path to a script we must not
    /// modify. Skip and log.
    pwsh_file: usize,
    /// pwsh `-EncodedCommand`: the value is base64-encoded UTF-16LE.
    /// We decode it, prepend the UTF-8 setup, and re-encode (see
    /// `wrapEncodedCommand`), falling back to a skip on decode failure
    /// or a leading first-statement construct.
    pwsh_encoded_command: usize,
};

fn findPreambleConflict(
    args: []const [:0]const u8,
    preamble: internal_os.windows_shell.Preamble,
) PreambleConflict {
    if (args.len <= 1) return .none;
    return switch (preamble) {
        .none => .none,
        .cmd => blk: {
            for (args[1..], 1..) |arg, i| {
                // Only `/C` and `/K` consume "the rest of the command
                // line" and would swallow our preamble. Single-dash
                // `-c` is not recognized by cmd.exe.
                if (arg.len != 2 or arg[0] != '/') continue;
                const c = std.ascii.toLower(arg[1]);
                if (c == 'c' or c == 'k') break :blk .{ .cmd_script = i };
            }
            break :blk .none;
        },
        .pwsh => blk: {
            for (args[1..], 1..) |arg, i| switch (pwshConflictKind(arg)) {
                .none => {},
                .command => break :blk .{ .pwsh_command = i },
                .file => break :blk .{ .pwsh_file = i },
                .encoded_command => break :blk .{ .pwsh_encoded_command = i },
            };
            break :blk .none;
        },
    };
}

const PwshConflictKind = enum {
    none,
    /// `-Command`, `-c`, or any unambiguous prefix like `-Com`.
    command,
    /// `-File`, `-f`, or any unambiguous prefix like `-Fi`.
    file,
    /// `-EncodedCommand`, `-ec`, `-enc`, or any unambiguous prefix.
    encoded_command,
};

/// Classify a single pwsh/powershell argv element as a preamble
/// conflict. We match by unambiguous prefix because PowerShell accepts
/// any prefix of a flag name (e.g. `-Com` resolves to `-Command`).
fn pwshConflictKind(arg: []const u8) PwshConflictKind {
    if (arg.len < 2 or arg[0] != '-') return .none;

    var buf: [32]u8 = undefined;
    const tail_len = arg.len - 1;
    // Anything longer than a real PS flag name cannot be a conflict.
    if (tail_len > buf.len) return .none;
    const lower = std.ascii.lowerString(buf[0..tail_len], arg[1..]);

    // Exact matches for short forms and unambiguous 2-letter
    // abbreviations. These take precedence over prefix matches.
    if (std.mem.eql(u8, lower, "c")) return .command;
    if (std.mem.eql(u8, lower, "f")) return .file;
    if (std.mem.eql(u8, lower, "ec")) return .encoded_command;
    if (std.mem.eql(u8, lower, "enc")) return .encoded_command;

    // Prefix matches. We require length >= 3 for command/file to avoid
    // colliding with `-ConfigurationName` (starts with -C) or
    // `-Format*` (starts with -F). `encodedcommand` has `ec` covered
    // above, so the prefix path starts at length 4 (`-enco`).
    if (lower.len >= 3 and std.mem.startsWith(u8, "command", lower)) return .command;
    if (lower.len >= 3 and std.mem.startsWith(u8, "file", lower)) return .file;
    if (lower.len >= 4 and std.mem.startsWith(u8, "encodedcommand", lower)) return .encoded_command;

    return .none;
}

/// Binary resolution of `Config.Utf8Console`. `auto` collapses to
/// `.never` on default-locale CJK Windows (Shift-JIS, GB2312, EUC-KR,
/// Big5, Johab) and to `.always` everywhere else. The runtime never
/// sees `.auto`; only its resolved form.
const ResolvedUtf8Console = enum { always, never };

fn resolveUtf8Console(cfg: configpkg.Config.Utf8Console) ResolvedUtf8Console {
    const resolved: ResolvedUtf8Console = switch (cfg) {
        .always => .always,
        .never => .never,
        .auto => if (internal_os.windows_shell.isCjkAnsiCodePage())
            .never
        else
            .always,
    };
    log_validate.info(
        "utf8-console resolved: config={s} resolved={s}",
        .{ @tagName(cfg), @tagName(resolved) },
    );
    return resolved;
}

test "windowsShellNeedsCmdWrapping" {
    const testing = std.testing;

    // Simple commands don't need cmd.exe.
    try testing.expect(!windowsShellNeedsCmdWrapping("pwsh.exe"));
    try testing.expect(!windowsShellNeedsCmdWrapping("pwsh.exe -NoLogo"));
    try testing.expect(!windowsShellNeedsCmdWrapping("cmd.exe"));
    try testing.expect(!windowsShellNeedsCmdWrapping(
        "\"C:\\Program Files\\PowerShell\\7\\pwsh.exe\"",
    ));
    try testing.expect(!windowsShellNeedsCmdWrapping(""));

    // Metachars trigger the wrapper.
    try testing.expect(windowsShellNeedsCmdWrapping("a | b"));
    try testing.expect(windowsShellNeedsCmdWrapping("a && b"));
    try testing.expect(windowsShellNeedsCmdWrapping("a > b"));
    try testing.expect(windowsShellNeedsCmdWrapping("a < b"));
    try testing.expect(windowsShellNeedsCmdWrapping("(a) & (b)"));
    try testing.expect(windowsShellNeedsCmdWrapping("echo %USERNAME%"));
    try testing.expect(windowsShellNeedsCmdWrapping("echo !var!"));
    try testing.expect(windowsShellNeedsCmdWrapping("a^b"));
}

test "resolveUtf8Console: always returns always" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    try std.testing.expectEqual(
        @as(ResolvedUtf8Console, .always),
        resolveUtf8Console(.always),
    );
}

test "resolveUtf8Console: never returns never" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    try std.testing.expectEqual(
        @as(ResolvedUtf8Console, .never),
        resolveUtf8Console(.never),
    );
}

test "resolveUtf8Console: auto agrees with isCjkAnsiCodePage" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const expected: ResolvedUtf8Console = if (internal_os.windows_shell.isCjkAnsiCodePage())
        .never
    else
        .always;
    try std.testing.expectEqual(expected, resolveUtf8Console(.auto));
}

test "writeQuotedArg: MS C runtime quoting edge cases" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const Case = struct { in: []const u8, out: []const u8 };
    const cases: []const Case = &.{
        // No whitespace or quotes: pass through untouched.
        .{ .in = "hello", .out = "hello" },
        // Embedded space: wrap whole arg in quotes.
        .{ .in = "C:\\Program Files", .out = "\"C:\\Program Files\"" },
        // Embedded tab/newline: still quotes.
        .{ .in = "a\tb", .out = "\"a\tb\"" },
        // Embedded quote: escape as \", no outer backslash needed. This
        // is correct for CommandLineToArgvW and wrong for cmd.exe, which
        // has no backslash escape; see the limits on writeQuotedArg.
        .{ .in = "a\"b", .out = "\"a\\\"b\"" },
        // Trailing backslash in a quoted arg: double the backslash run
        // so the closing quote isn't escaped.
        .{ .in = "foo bar\\", .out = "\"foo bar\\\\\"" },
        // Backslash-quote sequence: 2n+1 backslashes before the quote.
        .{ .in = "a\\\"b c", .out = "\"a\\\\\\\"b c\"" },
    };

    for (cases) |c| {
        var buf: std.Io.Writer.Allocating = .init(alloc);
        defer buf.deinit();
        try writeQuotedArg(&buf.writer, c.in);
        try testing.expectEqualStrings(c.out, buf.writer.buffered());
    }
}

test "prepareDirect passes a non-shell executable through unchanged" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const args: []const [:0]const u8 = &.{ "C:\\tools\\foo.exe", "arg with spaces" };
    const out = try prepareDirect(alloc, args, .never);
    try testing.expectEqual(args.ptr, out.ptr);
}

test "prepareShell keeps a metachar-free command as direct argv" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try prepareShell(alloc, "pwsh.exe -NoLogo", .never);
    try testing.expectEqual(@as(usize, 2), result.len);
    try testing.expectEqualStrings("pwsh.exe", result[0]);
    try testing.expectEqualStrings("-NoLogo", result[1]);
}

// --- test helpers: UTF-16LE <-> base64, mirroring PowerShell's
// [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes(...)) ---

fn utf16LeBase64FromUtf8(alloc: Allocator, s: []const u8) ![:0]u8 {
    const u16s = try std.unicode.utf8ToUtf16LeAlloc(alloc, s);
    defer alloc.free(u16s);
    const bytes = try alloc.alloc(u8, u16s.len * 2);
    defer alloc.free(bytes);
    for (u16s, 0..) |u, i| std.mem.writeInt(u16, bytes[i * 2 ..][0..2], u, .little);
    const enc = std.base64.standard.Encoder;
    const out = try alloc.allocSentinel(u8, enc.calcSize(bytes.len), 0);
    _ = enc.encode(out, bytes);
    return out;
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

test "maybeInjectUtf8Preamble windows: -EncodedCommand gets preamble injected" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const script_utf8 = "Write-Output 'hi'";
    const b64 = try utf16LeBase64FromUtf8(alloc, script_utf8);
    const args: []const [:0]const u8 = &.{ "pwsh", "-EncodedCommand", b64 };
    const out = try maybeInjectUtf8Preamble(alloc, args, .always);

    try testing.expectEqual(@as(usize, 3), out.len);
    try testing.expectEqualStrings("-EncodedCommand", out[1]);

    // The re-encoded value must decode to prefix ++ original script.
    const decoded = try utf8FromUtf16LeBase64(alloc, out[2]);
    const prefix = internal_os.windows_shell.Preamble.pwsh.prefix();
    try testing.expect(std.mem.startsWith(u8, decoded, prefix));
    try testing.expect(std.mem.endsWith(u8, decoded, script_utf8));
}

test "maybeInjectUtf8Preamble windows: -EncodedCommand with param() is skipped" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const b64 = try utf16LeBase64FromUtf8(alloc, "param($x)\nWrite-Output $x");
    const args: []const [:0]const u8 = &.{ "pwsh", "-EncodedCommand", b64 };
    const out = try maybeInjectUtf8Preamble(alloc, args, .always);

    // First-statement construct: skipped, value unchanged.
    try testing.expectEqualStrings(b64, out[2]);
}

test "maybeInjectUtf8Preamble windows: invalid base64 -EncodedCommand is skipped" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const args: []const [:0]const u8 = &.{ "pwsh", "-EncodedCommand", "not valid base64!!!" };
    const out = try maybeInjectUtf8Preamble(alloc, args, .always);
    try testing.expectEqualStrings("not valid base64!!!", out[2]);
}

test "maybeInjectUtf8Preamble windows: -EncodedCommand skipped when policy never" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const b64 = try utf16LeBase64FromUtf8(alloc, "Write-Output 'hi'");
    const args: []const [:0]const u8 = &.{ "pwsh", "-EncodedCommand", b64 };
    const out = try maybeInjectUtf8Preamble(alloc, args, .never);
    try testing.expectEqualStrings(b64, out[2]);
}

// --- cmd /c wrap: a single-element tail is the script itself and must
// carry no quotes of its own; the cmd branch of the command-line builder
// supplies the one pair around it. A second pair here puts the script's
// own quote at the start of the `&&`-right segment after cmd's
// outer-pair strip, which makes cmd treat the script's redirections as
// literal text (#1184). ---

test "maybeInjectUtf8Preamble windows: single-token cmd /c script is not re-quoted" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // The exact -e shape from #1184: CommandLineToArgvW strips the
    // grouping quotes, so the script (spaces and redirection included)
    // arrives as one argv element.
    const args: []const [:0]const u8 = &.{
        "cmd.exe", "/c", "echo done>C:\\Users\\u\\done.txt",
    };
    const out = try maybeInjectUtf8Preamble(alloc, args, .always);

    try testing.expectEqual(@as(usize, 3), out.len);
    try testing.expectEqualStrings("cmd.exe", out[0]);
    try testing.expectEqualStrings("/c", out[1]);
    try testing.expectEqualStrings(
        "chcp 65001 >nul && echo done>C:\\Users\\u\\done.txt",
        out[2],
    );
}

test "maybeInjectUtf8Preamble windows: single-token cmd /k script is not re-quoted" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const args: []const [:0]const u8 = &.{
        "cmd.exe", "/K", "title my session & echo hi",
    };
    const out = try maybeInjectUtf8Preamble(alloc, args, .always);

    try testing.expectEqual(@as(usize, 3), out.len);
    try testing.expectEqualStrings("/K", out[1]);
    try testing.expectEqualStrings(
        "chcp 65001 >nul && title my session & echo hi",
        out[2],
    );
}

test "maybeInjectUtf8Preamble windows: single-token cmd /c script keeps its own quotes verbatim" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // A script whose quotes sit mid-segment must keep them exactly where
    // the user wrote them; C-runtime re-quoting would also escape them
    // as `\"`, which cmd cannot parse.
    const args: []const [:0]const u8 = &.{
        "cmd.exe",
        "/c",
        "dir \"C:\\Program Files\" && echo done>C:\\Users\\u\\done.txt",
    };
    const out = try maybeInjectUtf8Preamble(alloc, args, .always);

    try testing.expectEqual(@as(usize, 3), out.len);
    try testing.expectEqualStrings(
        "chcp 65001 >nul && dir \"C:\\Program Files\" && echo done>C:\\Users\\u\\done.txt",
        out[2],
    );
}

test "maybeInjectUtf8Preamble windows: multi-token cmd /c tail still re-quotes per arg" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // The boundary of the fix: per-token quoting stays for a tail of
    // separate argv elements, because the tokenizer already stripped the
    // quotes that grouped them (`dir "C:\Program Files"` split into two
    // elements must regain its quotes mid-segment to survive cmd's
    // re-tokenization).
    const args: []const [:0]const u8 = &.{
        "cmd.exe", "/c", "dir", "C:\\Program Files",
    };
    const out = try maybeInjectUtf8Preamble(alloc, args, .always);

    try testing.expectEqual(@as(usize, 3), out.len);
    try testing.expectEqualStrings(
        "chcp 65001 >nul && dir \"C:\\Program Files\"",
        out[2],
    );
}

test "maybeInjectUtf8Preamble windows: composed cmd /c line carries exactly one quote pair" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // The seam where #1184 lived: each half was individually green while
    // the composed lpCommandLine held four quotes. Feed the wrap's actual
    // output through the builder that serializes it for CreateProcessW.
    const args: []const [:0]const u8 = &.{
        "cmd.exe", "/c", "echo done>C:\\Users\\u\\done.txt",
    };
    const out = try maybeInjectUtf8Preamble(alloc, args, .always);
    const line = try Command.windowsCreateCommandLine(alloc, out);

    try testing.expectEqualStrings(
        "cmd.exe /c \"chcp 65001 >nul && echo done>C:\\Users\\u\\done.txt\"",
        line,
    );
    // The builder's pair is the only quote pair on the line.
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, line, "\""));
}

test "maybeInjectUtf8Preamble windows: quote-initial single-token script passes through verbatim" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // Documented residual, pre-existing on both sides of the fix: an
    // element that begins with a quote keeps that quote at the start of
    // the `&&`-right segment once cmd strips the outer pair, and cmd then
    // parses the script's redirections as literal text, so the script
    // does not run. The old CRT re-quote fared no better (it escaped the
    // quote as `\"`, which cmd cannot parse). The working spelling is to
    // pass the script unquoted. Pinned here so the boundary is recorded
    // where the next person will look.
    const args: []const [:0]const u8 = &.{
        "cmd.exe", "/c", "\"echo done>C:\\t\\done.txt\"",
    };
    const out = try maybeInjectUtf8Preamble(alloc, args, .always);
    const line = try Command.windowsCreateCommandLine(alloc, out);

    try testing.expectEqualStrings(
        "cmd.exe /c \"chcp 65001 >nul && \"echo done>C:\\t\\done.txt\"\"",
        line,
    );
}

test "maybeInjectUtf8Preamble windows: bare spaced program path loses its accidental quoting" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // The one traded-away shape (#1184): a single element that is
    // nothing but a space-bearing program path. CommandLineToArgvW strips
    // the grouping quotes, the verbatim wrap keeps it unquoted, and cmd
    // fails with `'C:\Program' is not recognized`. The old CRT re-quote
    // accidentally restored the grouping for exactly this shape (and
    // broke every script-shaped element to do it). A spaced path that
    // must run needs its own quotes inside the script:
    // `-e cmd.exe /c "\"C:\Program Files\My App\app.exe\""`, which the
    // verbatim wrap now passes through intact.
    const args: []const [:0]const u8 = &.{
        "cmd.exe", "/c", "C:\\Program Files\\My App\\app.exe",
    };
    const out = try maybeInjectUtf8Preamble(alloc, args, .always);

    try testing.expectEqual(@as(usize, 3), out.len);
    try testing.expectEqualStrings(
        "chcp 65001 >nul && C:\\Program Files\\My App\\app.exe",
        out[2],
    );
}

test "maybeInjectUtf8Preamble windows: cmd /c script under never policy is untouched" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // The third route to a cmd script: no preamble wrap at all, so the
    // builder's own pair is the only quoting. cmd strips it (the `>`
    // between the quotes fails its preserve test) and the script runs.
    const args: []const [:0]const u8 = &.{
        "cmd.exe", "/c", "echo done>C:\\t\\done.txt",
    };
    const out = try maybeInjectUtf8Preamble(alloc, args, .never);
    try testing.expectEqual(@as(usize, 3), out.len);
    try testing.expectEqualStrings("echo done>C:\\t\\done.txt", out[2]);

    const line = try Command.windowsCreateCommandLine(alloc, out);
    try testing.expectEqualStrings(
        "cmd.exe /c \"echo done>C:\\t\\done.txt\"",
        line,
    );
}

test "maybeInjectUtf8Preamble windows: caller-supplied /s keeps its place in the wrap" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // /S before /C: the conflict scan skips /s, the wrap collapses the
    // script after /c, and the builder (which treats /s as a plain
    // switch) composes `cmd.exe /s /c "chcp ... && script"`. /S only
    // makes the outer-pair strip unconditional, which the shape already
    // relies on.
    const args: []const [:0]const u8 = &.{
        "cmd.exe", "/s", "/c", "echo done>C:\\t\\done.txt",
    };
    const out = try maybeInjectUtf8Preamble(alloc, args, .always);

    try testing.expectEqual(@as(usize, 4), out.len);
    try testing.expectEqualStrings("/s", out[1]);
    try testing.expectEqualStrings("/c", out[2]);
    try testing.expectEqualStrings(
        "chcp 65001 >nul && echo done>C:\\t\\done.txt",
        out[3],
    );
}

/// Like `utf16LeBase64FromUtf8` but emits a leading UTF-16 BOM (U+FEFF),
/// matching encoders that prepend one to `-EncodedCommand` scripts.
fn utf16LeBase64FromUtf8WithBom(alloc: Allocator, s: []const u8) ![:0]u8 {
    const u16s = try std.unicode.utf8ToUtf16LeAlloc(alloc, s);
    defer alloc.free(u16s);
    const bytes = try alloc.alloc(u8, (1 + u16s.len) * 2);
    defer alloc.free(bytes);
    std.mem.writeInt(u16, bytes[0..2], 0xFEFF, .little);
    for (u16s, 0..) |u, i| std.mem.writeInt(u16, bytes[(1 + i) * 2 ..][0..2], u, .little);
    const enc = std.base64.standard.Encoder;
    const out = try alloc.allocSentinel(u8, enc.calcSize(bytes.len), 0);
    _ = enc.encode(out, bytes);
    return out;
}

test "maybeInjectUtf8Preamble windows: -EncodedCommand with leading BOM preserves BOM and injects" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const b64 = try utf16LeBase64FromUtf8WithBom(alloc, "Write-Output 'hi'");
    const args: []const [:0]const u8 = &.{ "pwsh", "-EncodedCommand", b64 };
    const out = try maybeInjectUtf8Preamble(alloc, args, .always);

    // Result keeps exactly one leading BOM, then the preamble, then the
    // original script (the script's own BOM is not duplicated mid-stream).
    const decoded = try utf8FromUtf16LeBase64(alloc, out[2]);
    const prefix = internal_os.windows_shell.Preamble.pwsh.prefix();
    const expected_head = try alloc.print("\u{FEFF}{s}", .{prefix});
    try testing.expect(std.mem.startsWith(u8, decoded, expected_head));
    try testing.expect(std.mem.endsWith(u8, decoded, "Write-Output 'hi'"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, decoded, "\u{FEFF}"));
}

test "maybeInjectUtf8Preamble windows: -EncodedCommand with BOM + param() is skipped" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // The BOM must not hide the leading param() from the first-statement
    // guard, so this is skipped (value unchanged) rather than demoted.
    const b64 = try utf16LeBase64FromUtf8WithBom(alloc, "param($x)\nWrite-Output $x");
    const args: []const [:0]const u8 = &.{ "pwsh", "-EncodedCommand", b64 };
    const out = try maybeInjectUtf8Preamble(alloc, args, .always);
    try testing.expectEqualStrings(b64, out[2]);
}

test "maybeWrapGitBashWithWinpty windows: non-bash is left untouched" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const args: []const [:0]const u8 = &.{"C:\\Windows\\System32\\cmd.exe"};
    const out = try maybeWrapGitBashWithWinpty(alloc, args);
    try testing.expectEqual(args.ptr, out.ptr); // unchanged slice
}

test "maybeWrapGitBashWithWinpty windows: relative bash is skipped (no accessAbsolute panic)" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // A relative path-qualified bash passes the basename check but is not
    // absolute; it must short-circuit BEFORE accessAbsolute (which asserts
    // an absolute path) and return the args unchanged.
    for ([_][:0]const u8{ "bin\\bash.exe", ".\\bash.exe", "bash.exe" }) |arg| {
        const args: []const [:0]const u8 = &.{arg};
        const out = try maybeWrapGitBashWithWinpty(alloc, args);
        try testing.expectEqual(args.ptr, out.ptr);
    }
}

test "maybeWrapGitBashWithWinpty windows: absolute bash with adjacent winpty is wrapped" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // Build a real bash.exe + adjacent winpty.exe under a tmp dir so the
    // accessAbsolute existence check passes, then assert winpty is prepended.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "bash.exe", .data = "" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "winpty.exe", .data = "" });
    const real = try tmp.dir.realPathFileAlloc(testing.io, ".", alloc);
    const bash = try alloc.printSentinel("{s}\\bash.exe", .{real}, 0);
    const winpty = try alloc.print("{s}\\winpty.exe", .{real});

    const args: []const [:0]const u8 = &.{ bash, "--login" };
    const out = try maybeWrapGitBashWithWinpty(alloc, args);
    try testing.expectEqual(@as(usize, 3), out.len);
    try testing.expectEqualStrings(winpty, out[0]);
    try testing.expectEqualStrings(bash, out[1]);
    try testing.expectEqualStrings("--login", out[2]);
}

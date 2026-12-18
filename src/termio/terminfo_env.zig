//! The terminal-identification environment a child is spawned with, and the
//! WSL terminfo provisioning that runs before one.
//!
//! Two concerns that both belong to "what TERM means for a child":
//!
//!   - `setupTermEnv` decides TERM, COLORTERM and the terminfo pointer from
//!     facts it can see: whether there is a terminfo directory beside the
//!     resources dir, whether a child's terminfo reader could open that path,
//!     and whether a compiled entry for the configured name is really in it.
//!   - `maybeProvisionWslTerminfo` installs the terminfo into a WSL distro
//!     before the first shell there needs it.
//!
//! Pure: the caller owns the environment map and the argv.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const global = @import("../global.zig");
const internal_os = @import("../os/main.zig");
const EnvMap = std.process.Environ.Map;
const terminfo_install = @import("../terminfo/install.zig");
const terminfo_paths = @import("../terminfo/paths.zig");
const terminfopkg = @import("../terminfo/main.zig");
const DiskCache = @import("../cli/ssh-cache/DiskCache.zig");

const log = std.log.scoped(.io_exec);

/// The TERM handed to a child when `term` has no terminfo it could read.
///
/// Not a guess: this is the entry every terminfo database carries, so it is
/// the floor a session can always be driven from. What we lose by naming it,
/// we lose in capabilities the child negotiates anyway, not in a session that
/// fails to start. See `terminfoHasEntry` for when it is chosen.
const fallback_term = "xterm-256color";

/// Whether the "no compiled terminfo entry" warning has already been emitted
/// in this process. See the use site for why it is once per process.
var terminfo_warned: std.atomic.Value(bool) = .init(false);

/// Derive the TERMINFO directory from the resources directory, which we
/// assume sits beside the terminfo database.
///
/// Returns null when there is no resources directory, or when it has no
/// parent directory to look beside. The latter happens when
/// GHOSTTY_RESOURCES_DIR is a bare name, so the caller falls back to a
/// TERM that needs none of our terminfo.
///
/// Note this walks OUT of the resources directory, into a sibling. On Windows
/// that sibling is the one place the tree is evidenced from: both routes to a
/// resources directory require the sentinel to be exactly here (detection
/// climbs to it, and validResourcesDir demands it of the environment value),
/// so the directory handed to the child is not a fresh unchecked path. It is
/// still a directory whose contents we do not own the way we own the scripts:
/// whoever can write there can put a compiled entry in it, which both opens
/// `terminfoHasEntry` and hands ncurses a file to parse. That is the same
/// principal who can already rewrite the scripts beside it.
fn terminfoDir(buf: []u8, resources_dir: ?[]const u8) ?[]const u8 {
    const base = resources_dir orelse return null;
    const parent = std.fs.path.dirname(base) orelse return null;
    return std.mem.print(buf, "{s}/" ++ terminfo_paths.db_dir, .{parent}) catch null;
}

/// Compose the terminal-identification environment a child is spawned with:
/// TERM, COLORTERM and TERMINFO.
///
/// Split out of `Subprocess.init` so the decision itself is testable. It was
/// inline, and a test suite that covered `terminfoHasEntry` thoroughly still
/// went green with the whole gate reverted to `TERM = term`, because nothing
/// joined the predicate to the choice.
///
/// Windows is the only place the gate applies. A resources directory there is
/// NOT evidence that the child can resolve `term`: the tree is detected by the
/// uncompiled `terminfo/ghostty.terminfo` source, which no terminfo reader can
/// use, and no compiled database ships beside it. Handing a child a TERM it
/// cannot resolve is worse than the generic one we ship today, because ncurses
/// does not degrade, it fails (`tput: unknown terminal "xterm-ghostty"`) and
/// takes `clear`, `tput` and every curses program in that session with it.
///
/// The check runs only on Windows because it can see our directory and never
/// the child's own database. On a POSIX system the name usually resolves out
/// of /usr/share/terminfo, so running it there would downgrade working
/// sessions. (Note that is not the same as saying detection proves the entry
/// exists elsewhere: a release build takes GHOSTTY_RESOURCES_DIR before any
/// detection runs.)
///
/// On Windows the gate is shut and shipping a compiled database beside the app
/// would not open it, which is the correction to what this comment used to
/// claim. Two conditions have to hold and the second one cannot: the child has
/// to be able to OPEN the directory we name, and every terminfo reader that
/// exists on Windows is the MSYS2/Cygwin ncurses, which cannot open a path
/// carrying a drive letter. See `terminfoPathIsChildReadable` for the
/// measurements. An install on a UNC path is the one shape that satisfies it,
/// so the two halves are asked separately rather than folded into a constant.
///
/// What that leaves for a drive-lettered install, which is every ordinary one,
/// is that `xterm-ghostty` can only be made to work by putting a compiled
/// entry in the database the child already reads without being told to, such
/// as the MSYS2 `/usr/share/terminfo` or the `~/.terminfo` ncurses checks by
/// itself. Nothing this function composes can substitute for that.
///
/// This is also not the only place TERM is decided for a Windows child;
/// `cli/ssh.zig` sets it for a remote host it has provisioned. And
/// `env-override` is applied after this, so a user can force any value.
pub fn setupTermEnv(
    env: *EnvMap,
    resources_dir: ?[]const u8,
    term: []const u8,
) !void {
    return setupTermEnvBy(env, resources_dir, term, terminfoPathIsChildReadable, terminfoHasEntry);
}

/// Same composition with the two fact predicates injected. The open direction
/// is not reachable end to end on Windows without a UNC install, because no
/// temp directory on this platform spells a path without a drive letter; the
/// seam supplies exactly that one fact and lets a test join the real
/// `terminfoDir`, the real `termDecision` and the real `applyTermEnv` on the
/// platform the gate exists for.
fn setupTermEnvBy(
    env: *EnvMap,
    resources_dir: ?[]const u8,
    term: []const u8,
    comptime pathReadable: fn ([]const u8) bool,
    comptime hasEntry: fn ([]const u8, []const u8) bool,
) !void {
    var terminfo_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = terminfoDir(&terminfo_buf, resources_dir);

    if (dir == null) {
        if (resources_dir) |base| {
            log.warn("no terminfo dir beside the resources dir base={s}", .{base});
            log.warn("using {s}, check GHOSTTY_RESOURCES_DIR", .{fallback_term});
        } else if (comptime builtin.target.os.tag.isDarwin()) {
            log.warn("ghostty terminfo not found, using {s}", .{fallback_term});
            log.warn("the terminfo SHOULD exist on macos, please ensure", .{});
            log.warn("you're using a valid app bundle.", .{});
        }
    }

    // The facts the decision is made from. Both are true off Windows, where
    // the gate does not apply: the name usually resolves from a database this
    // code cannot see, so asking would downgrade a working session. Windows
    // asks them separately so the log can say which one said no, and
    // `has_entry` is only consulted when the path is readable, since a
    // database we cannot point at is not worth a stat.
    const gate = comptime builtin.target.os.tag == .windows;
    const readable = if (gate) dir != null and
        pathReadable(dir.?) else true;
    const has_entry = if (gate) readable and
        hasEntry(dir.?, term) else true;

    const decision = termDecision(term, dir != null, readable, has_entry);
    try applyTermEnv(env, dir, decision);

    if (decision.refusal) |why| {
        // Once per process, not once per spawn. The resources directory
        // cannot change within a session, so this answer is the same for
        // every pane, tab and split, and warning per spawn would bury the log
        // in a line that never changes. Silent too when the configured term
        // already is the fallback, where there is nothing to report, and when
        // there is no directory at all, which the block above already covered.
        if (why != .no_dir and
            !std.mem.eql(u8, term, fallback_term) and
            !terminfo_warned.swap(true, .monotonic))
        {
            log.warn(
                "not using TERM={s} with terminfo dir {s}: {s}; using {s}",
                .{ term, dir.?, why.explain(), fallback_term },
            );
        }
    }
}

/// Which environment variable carries the terminfo directory to a child.
///
/// Not style. `$TERMINFO` is also where ncurses `tic` WRITES when given no
/// `-o`. Measured in Git Bash: with TERMINFO naming the install's terminfo
/// directory, `tic -x ghostty.terminfo` created `78/xterm-ghostty` inside the
/// install. That is the wrong place on every count. An update erases it, a
/// machine-wide install refuses the write outright, and it would silently
/// change what we hand every child from then on, including `wsl.exe` and
/// `ssh`, where the entry does not exist on the other side. `TERMINFO_DIRS`
/// reads a database the same way and is not a write target.
///
/// They do NOT read in the same ORDER, which this comment used to claim. The
/// two are at different places in the search path, either side of the user's
/// own database. Measured with a decoy `xterm-ghostty` at `colors#8` compiled
/// into `~/.terminfo` and ours at `colors#256`, with `tput -T xterm-ghostty
/// colors`:
///
///   TERMINFO=ours        256   (consulted BEFORE $HOME/.terminfo)
///   TERMINFO_DIRS=ours     8   (consulted AFTER it, so the decoy wins)
///   neither                8
///
/// `infocmp -D` prints the two orders and agrees. So a user's own entry
/// outranks our pointer, which is the right way round: compiling the entry
/// into the database the child already reads is the one fix this platform is
/// left with, and it should not need us to get out of the way first.
///
/// Elsewhere TERMINFO stays as it was, since that is the established
/// behaviour on those platforms and their resources directory is not one an
/// update rewrites.
const terminfo_var = if (builtin.target.os.tag == .windows) "TERMINFO_DIRS" else "TERMINFO";

/// What a child is told about its terminal, decided from facts alone.
const TermDecision = struct {
    /// The value TERM gets.
    term: []const u8,
    /// Whether the terminfo directory is handed over at all.
    point_at_dir: bool,
    /// Why `term` is not the configured value, or null when it is.
    refusal: ?Refusal,

    const Refusal = enum {
        no_dir,
        unreadable_path,
        no_entry,

        fn explain(self: Refusal) []const u8 {
            return switch (self) {
                .no_dir => "there is no terminfo directory",
                .unreadable_path => "no terminfo reader on Windows can open a " ++
                    "path under a drive letter",
                .no_entry => "there is no compiled entry for it there",
            };
        }
    };
};

/// Decide TERM and whether to point the child at our terminfo directory.
///
/// Pure over the facts, and split out for one reason: the suite could not die
/// in the OPEN direction. Hard-wiring the Windows branch to `fallback_term`
/// and deleting the pointer left everything green, because `TERMINFO_DIRS` was
/// only ever asserted to be ABSENT and the one assertion that TERM keeps the
/// configured value sat inside a test that skips on Windows. That is the same
/// defect the gate was written to fix, one level up: the tests covered the
/// predicates and nothing joined them to the choice. Both directions are
/// asserted here now, on every platform, and `setupTermEnv` is left with no
/// choice of its own to make.
fn termDecision(
    configured: []const u8,
    have_dir: bool,
    readable: bool,
    has_entry: bool,
) TermDecision {
    if (!have_dir) return .{
        .term = fallback_term,
        .point_at_dir = false,
        .refusal = .no_dir,
    };

    if (!readable) return .{
        .term = fallback_term,
        // Withheld rather than set to something that resolves by accident of
        // the child's working drive, which reads as configuration that works.
        .point_at_dir = false,
        .refusal = .unreadable_path,
    };

    if (!has_entry) return .{
        .term = fallback_term,
        // Still handed over. A readable directory with no database in it is
        // harmless: ncurses falls through to its own, measured, and
        // `xterm-256color` still resolves.
        .point_at_dir = true,
        .refusal = .no_entry,
    };

    return .{ .term = configured, .point_at_dir = true, .refusal = null };
}

/// Write a decision into a child's environment. Separate from `termDecision`
/// so that hard-wiring either half is a test failure rather than a silent
/// change: a test at the decision level alone cannot catch the put being
/// rewritten, and on Windows the end-to-end open case is not reachable
/// without a UNC install, which is what `setupTermEnvBy` injects.
fn applyTermEnv(
    env: *EnvMap,
    dir: ?[]const u8,
    decision: TermDecision,
) !void {
    try env.put("TERM", decision.term);
    try env.put("COLORTERM", "truecolor");
    if (decision.point_at_dir) try env.put(terminfo_var, dir.?);
}

/// The feature string iTerm2's feature-reporting spec defines for
/// `TERM_FEATURES`: one code per advertised feature, concatenated with no
/// separator. A boolean feature is its code, present iff advertised; an
/// integer feature is its code followed by the value. Each line names what
/// backs the claim, so a code can be re-verified against the parser rather
/// than trusted. A feature this build does not implement is absent, which is
/// how the spec says "not advertised".
///
///   T3   24-bit colour, both forms (sgr.fg/bg.truecolor measured; COLORTERM
///        is already truecolor)
///   Lr   DECSLRM left and right margins (modes.left-right-margin measured)
///   M    mouse reporting 1000/1002/1003 with SGR 1006 (the seam run's rows)
///   Sc7  DECSCUSR: modes 1-6 and the 0 reset (cursor.shape measured)
///   U    UTF-8 and basic wide/combining cells (charsets.utf8, text.wide.cjk,
///        unicode.grapheme-cursor measured)
///   Uw18 the width tables' Unicode version: uucode generates them from UCD
///        18.0.0 (the version header of every file in its ucd/)
///   Ts3  title setting (osc2-title measured) and title stacks (CSI 22/23 t,
///        device.xtwinops-22/23 measured): 1 for stacks, 2 for setting
///   B    bracketed paste, mode 2004
///   F    focus reporting, mode 1004
///   Gs   strikethrough (sgr.strikethrough measured)
///   Go   overline (sgr.overline measured)
///   Sy   synchronized output (modes.synchronized-output measured)
///   H    OSC 8 hyperlinks (hyperlink_start/hyperlink_end in the OSC parser)
///   No   desktop notifications (extensions.osc99-kitty-notify measured)
///   Sx   sixel images (extensions.sixel measured)
///
/// Deliberately absent: `Aw` (ambiguous-width is a setting, not a fixed
/// capability), `Cw` (OSC 52 writes answer a clipboard-paste confirmation, so
/// the spec's "should not advertise if conditional" applies), and `P`, whose
/// effect row this build has not had measured as supported.
pub const term_features: []const u8 = "T3LrMSc7UUw18Ts3BFGsGoSyHNoSx";

/// Write `TERM_FEATURES` into a child's environment. Separate from the
/// constant for the same reason as `applyTermEnv`: a test that the put was
/// dropped is a failure on this line, not a silent change elsewhere.
pub fn applyTermFeaturesEnv(env: *EnvMap) !void {
    try env.put("TERM_FEATURES", term_features);
}

/// Whether a terminfo directory spelled like `dir` is one the terminfo library
/// inside a child process could open at all, before asking what is in it.
///
/// This is a Windows question and the answer is almost always no. Every
/// terminfo reader that can run on Windows is the MSYS2/Cygwin ncurses, which
/// is a POSIX program: it splits `TERMINFO_DIRS` on ':' with no idea that a
/// drive designator exists, and it does not translate one in `TERMINFO`
/// either. Measured on this machine against a real `tic` entry at
/// `78/xterm-ghostty`, with `tput -T xterm-ghostty colors`:
///
///   TERMINFO_DIRS=C:/dir   cwd on C:  unknown terminal   (`infocmp -D` lists
///                                                         only the system
///                                                         database: the whole
///                                                         value is dropped)
///   TERMINFO_DIRS=C:\dir   cwd on C:  256
///   TERMINFO_DIRS=C:\dir   cwd on Z:  unknown terminal
///   TERMINFO=C:\dir        cwd on Z:  unknown terminal
///   TERMINFO_DIRS=/c/dir   cwd on Z:  256
///   TERMINFO_DIRS=\\host\share\dir    256, from either cwd
///
/// The UNC row holds for every separator spelling, including the mixed
/// `\\host\share\dir/sub` form this code composes for a UNC install, and for
/// both ways the value can reach the child: set by the Win32 parent in its
/// environment block before the spawn (how this app sets it), and exported
/// inside an already-running MSYS shell. Re-measured twice over against a
/// local administrative share and a real SMB share, from cwd on two drives,
/// through `bash -c`, `bash -lc` and both Git Bash entry points. A value that
/// arrives byte-exact always resolves; the one way to make these rows read
/// "unknown terminal" is a quoting layer between experimenter and child that
/// eats one backslash level (double quotes, a nested `-Command`, an agent
/// shell transport), which produces exactly the dropped-element signature and
/// is worth knowing before re-measuring.
///
/// Read the table before the sentence, because the sentence is the easy thing
/// to get wrong and the first version of it was. `C:\dir` DOES resolve, and
/// row two says so. What it does not do is resolve independently of the
/// CHILD: the drive letter is eaten and the remainder resolved against
/// whatever drive the child started on, which rows two and three show by
/// differing only in the cwd. So there is no drive-lettered spelling that
/// survives a change of working drive, which is a weaker claim than "none
/// works" and the only one this data supports. A form that resolves by
/// accident of the child's working directory is worse than a refusal, because
/// it reads as configuration that works.
///
/// The POSIX form that does survive is not ours to compose: Git Bash and MSYS2
/// mount `C:` at `/c` while Cygwin mounts it at `/cygdrive/c`, and
/// `/cygdrive/c/...` is measured above to fail under Git Bash. A UNC path
/// carries no drive designator and no ':' to split on, so it is the one
/// install shape whose terminfo directory a child can be pointed at.
///
/// Absence of ':' is the test rather than the shape of a drive designator,
/// because ':' is also what turns one path into two list elements.
fn terminfoPathIsChildReadable(dir: []const u8) bool {
    if (dir.len == 0) return false;
    return std.mem.indexOfScalar(u8, dir, ':') == null;
}

/// The two compiled-terminfo formats, by the magic number a file starts with
/// and the width of one entry in its numeric section: 0432 octal with 16-bit
/// numbers, and 01036 with 32-bit ones, both little endian on disk.
///
/// Which one `tic` writes is decided by the values and not by its flags. An
/// earlier note here said `-x` emits the 32-bit format; measured, it does not.
/// `tic -x` on an entry with `colors#256` wrote 0432, and the same entry with
/// `colors#65536` wrote 01036, so the 16-bit format is the common case and the
/// other appears only when a numeric capability does not fit in a short.
/// Believing otherwise would have made the ordinary file look like the
/// suspicious one.
const terminfo_formats = [_]struct {
    magic: [2]u8,
    number_bytes: usize,
}{
    .{ .magic = .{ 0x1a, 0x01 }, .number_bytes = 2 },
    .{ .magic = .{ 0x1e, 0x02 }, .number_bytes = 4 },
};

/// Six little-endian 16-bit fields: the magic, the size of the names section,
/// and the counts of booleans, numbers and strings plus the size of the string
/// table. ncurses reads all of it before it can use an entry.
const terminfo_header_len = 12;

/// The extended-capability header, present only in an entry that has any:
/// counts of extended booleans, numbers and strings, then the number of
/// offsets that follow, then the size of the extended table. Verified against
/// real `tic -x` output in both shapes, a strings-only entry of 406 bytes and
/// a mixed one of 179, whose totals the arithmetic below reproduces exactly.
const terminfo_ext_header_len = 10;

/// Whether `term` resolves to a compiled terminfo entry under `dir`, for a
/// child running on Windows.
///
/// Only the hex layout counts. ncurses keeps a compiled entry at
/// `<dir>/<subdir>/<name>`, where `subdir` is the first byte of the name: its
/// literal character where the library was built with MIXED_CASE_FILENAMES,
/// and its two-digit lowercase hex where it was not. Every terminfo reader
/// that can exist on Windows is the MSYS2/Cygwin ncurses, which is built
/// without it, so a letter directory holds a database no child here can read.
/// Measured on Git Bash with the same bytes in both places:
/// `78/xterm-hexcase` gives 256 colours, `x/xterm-lettercase` gives
/// `tput: unknown terminal`. Accepting the letter layout could therefore only
/// ever open this gate onto a database that does not work, which is the exact
/// failure the gate exists to prevent. That is not hypothetical: the obvious
/// way to produce the entry later is a `tic` run on a Linux host, and the
/// letter layout is what that writes.
///
/// The name existing is not enough either. What this build installs into that
/// tree is uncompiled terminfo source, so copying it to the entry path is a
/// plausible first attempt at shipping one, and a directory of that name is
/// just as easy to create. Both are readable paths that ncurses refuses, so
/// the header decides rather than the path.
///
/// The magic number alone is not enough in turn. It is two bytes, so a file
/// truncated anywhere after them passed while ncurses refused it, which is the
/// wrong way round for a gate whose whole job is to be more conservative than
/// the reader it speaks for. The header is therefore read whole, and the file
/// has to be exactly the size its own header accounts for, extended
/// capabilities included.
///
/// This says nothing about the child's own database, which is why the caller
/// consults it only on Windows. Elsewhere a child that would have resolved
/// the name from /usr/share/terminfo would be downgraded here for no reason.
fn terminfoHasEntry(dir: []const u8, term: []const u8) bool {
    if (term.len == 0) return false;

    // openFileAbsolute asserts that its argument is absolute, and that assert
    // is a panic rather than an error. Everything that reaches here is
    // absolute (the resources directory is either climbed from the executable
    // path or passed through validResourcesDir), so this guard should never
    // fire; it is here so a future caller cannot turn a relative path into a
    // crash. Same reason maybeWrapGitBashWithWinpty checks before its own
    // accessAbsolute.
    if (!std.fs.path.isAbsolute(dir)) return false;

    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = std.mem.print(
        &buf,
        "{s}/" ++ terminfo_paths.hashed_leaf_format,
        .{ dir, term[0], term },
    ) catch return false;

    const stat = std.Io.Dir.cwd().statFile(global.io(), path, .{}) catch return false;
    if (stat.kind != .file) return false;

    var file = std.Io.Dir.openFileAbsolute(
        global.io(),
        path,
        .{ .mode = .read_only },
    ) catch return false;
    defer file.close(global.io());

    var header: [terminfo_header_len]u8 = undefined;
    const n = file.readPositionalAll(global.io(), &header, 0) catch return false;
    if (n < header.len) return false;

    const number_bytes = for (terminfo_formats) |format| {
        if (std.mem.eql(u8, header[0..2], format.magic[0..])) break format.number_bytes;
    } else return false;

    const names_size = readSection(header[2..4]) orelse return false;
    const bool_count = readSection(header[4..6]) orelse return false;
    const num_count = readSection(header[6..8]) orelse return false;
    const str_count = readSection(header[8..10]) orelse return false;
    const str_size = readSection(header[10..12]) orelse return false;

    // The names section is what the entry is looked up by, so it is never
    // empty in a file `tic` wrote.
    if (names_size == 0) return false;

    var end: usize = header.len + names_size + bool_count;
    // The numeric section starts on an even boundary; a padding byte is
    // written when the names and booleans do not leave it there.
    if (end % 2 != 0) end += 1;
    end += num_count * number_bytes;
    end += str_count * 2;
    end += str_size;

    // An entry with extended capabilities carries a whole second set of
    // sections after those, and leaving them out of the arithmetic left the
    // hole this check was written to close still open: with the size only
    // required to REACH `end`, every truncation past that point was accepted
    // while ncurses refused a good number of them. It is the shipped shape
    // that makes this matter rather than an exotic one, because `src/terminfo`
    // defines `Smulx`, `Setulc` and `setrgbf`. Measured on a real 406-byte
    // `tic -x` entry with those three, the base sections end at 227.
    //
    // So the size is required to be EXACTLY what the file's own header
    // accounts for. That is stricter than ncurses, which tolerates some
    // truncations of the extended part, and stricter is the right direction
    // here: refusing a damaged file costs a fallback TERM, accepting one costs
    // a session where `clear` and `tput` do not work.
    if (stat.size == end) return true;
    if (stat.size < end) return false;

    // The extended header starts on an even boundary after the base sections.
    var ext = end;
    if (ext % 2 != 0) ext += 1;

    var ext_header: [terminfo_ext_header_len]u8 = undefined;
    const ext_n = file.readPositionalAll(global.io(), &ext_header, ext) catch return false;
    if (ext_n < ext_header.len) return false;

    const ext_bool_count = readSection(ext_header[0..2]) orelse return false;
    const ext_num_count = readSection(ext_header[2..4]) orelse return false;
    _ = readSection(ext_header[4..6]) orelse return false; // extended string count
    // The fourth field counts OFFSETS, for the extended strings and for the
    // names of every extended capability, which is why it is used here rather
    // than the string count beside it. Confirmed against two real entries: a
    // strings-only one where it is 3 strings plus 3 names, and a mixed one
    // where it is 2 strings plus 4 names, both reporting 6.
    const ext_offsets = readSection(ext_header[6..8]) orelse return false;
    const ext_table_size = readSection(ext_header[8..10]) orelse return false;

    var ext_end: usize = ext + ext_header.len + ext_bool_count;
    if (ext_end % 2 != 0) ext_end += 1;
    ext_end += ext_num_count * number_bytes;
    ext_end += ext_offsets * 2;
    ext_end += ext_table_size;

    return stat.size == ext_end;
}

/// One section size from a terminfo header, or null when it is not one.
///
/// The fields are signed shorts on disk and ncurses refuses an entry with a
/// negative in any of them rather than treating it as a large positive.
fn readSection(bytes: *const [2]u8) ?u16 {
    const v = std.mem.readInt(u16, bytes, .little);
    return if (v > std.math.maxInt(i16)) null else v;
}

/// Build the WSL launcher prefix that runs the terminfo-install script in the
/// target distro: `wsl.exe [-d <distro>] -- sh -c`. terminfo_install.install
/// appends the script as the final arg.
fn wslTerminfoLauncherPrefix(
    alloc: Allocator,
    distro: []const u8,
) Allocator.Error![]const []const u8 {
    if (distro.len == 0) {
        return try alloc.dupe([]const u8, &.{ "wsl.exe", "--", "sh", "-c" });
    }
    return try alloc.dupe([]const u8, &.{ "wsl.exe", "-d", distro, "--", "sh", "-c" });
}

/// Turn a WSL distro name into a single hostname label that always passes
/// `DiskCache.isValidCacheKey` (which validates keys as RFC-1123 hostnames).
/// Keeps `[A-Za-z0-9]`, collapses every other run to a single `-`, never
/// produces a leading/trailing `-`, caps the label at 63 bytes, and falls back
/// to `"wsl"` if nothing valid remains. A non-readable but bulletproof hash
/// would also work; a readable slug keeps the cache file inspectable.
fn wslDistroSlug(buf: []u8, name: []const u8) []const u8 {
    const max_label = 63;
    var n: usize = 0;
    var prev_dash = false;
    for (name) |c| {
        if (n >= buf.len or n >= max_label) break;
        switch (c) {
            'A'...'Z', 'a'...'z', '0'...'9' => {
                buf[n] = c;
                n += 1;
                prev_dash = false;
            },
            // Collapse runs of non-alnum to one `-`, and never lead with one.
            else => if (!prev_dash and n > 0) {
                buf[n] = '-';
                n += 1;
                prev_dash = true;
            },
        }
    }
    // Strip a trailing `-` (a label may not end with one).
    while (n > 0 and buf[n - 1] == '-') n -= 1;
    if (n == 0) {
        const fallback = "wsl";
        @memcpy(buf[0..fallback.len], fallback);
        return buf[0..fallback.len];
    }
    return buf[0..n];
}

/// Windows-only: if `argv` launches WSL, ensure Ghostty's `xterm-ghostty`
/// terminfo is installed in the target distro before the shell spawns, so the
/// first session resolves it. Installs the real terminfo the same way the
/// `ssh-terminfo` feature provisions remote hosts (pipe the encoded source to
/// `tic` over the launcher). Cached per distro (keyed by the embedded
/// terminfo version) so steady-state launches skip the extra `wsl` spawn.
/// Side-effecting and entirely best-effort: any failure degrades to a
/// warning, and the install script bails without `tic`. Never affects the
/// spawned argv.
pub fn maybeProvisionWslTerminfo(
    alloc: Allocator,
    argv: []const [:0]const u8,
) void {
    if (comptime builtin.target.os.tag != .windows) return;

    // Cheap gate first: most spawns are not WSL, so avoid the view alloc below.
    if (argv.len == 0 or !internal_os.windows_shell.isWslExe(argv[0])) return;

    // wslDistro takes []const []const u8; build a thin non-sentinel view.
    const view = alloc.alloc([]const u8, argv.len) catch return;
    defer alloc.free(view);
    for (argv, 0..) |a, i| view[i] = a;

    const distro = internal_os.windows_shell.wslDistro(view) orelse return;

    // The default distro (empty) is keyed "default". A real distro literally
    // named "default" would share that marker, which is harmless (both want
    // the same terminfo).
    var slug_buf: [256]u8 = undefined;
    const key = wslDistroSlug(&slug_buf, if (distro.len == 0) "default" else distro);

    // Per-distro cache (reuses the ssh terminfo DiskCache mechanism, separate
    // file). Optional: any lookup failure just means we run the (idempotent)
    // install script.
    const cache: ?DiskCache = cache: {
        var environ_map = global.environMap() catch break :cache null;
        defer environ_map.deinit();
        const state_dir = internal_os.xdg.state(
            global.io(),
            alloc,
            &environ_map,
            .{ .subdir = "wintty" },
        ) catch break :cache null;
        defer alloc.free(state_dir);
        const path = std.fs.path.join(
            alloc,
            &.{ state_dir, "wsl_terminfo_cache" },
        ) catch break :cache null;
        break :cache .{ .path = path };
    };
    defer if (cache) |c| alloc.free(c.path);

    if (cache) |c| {
        if (c.contains(alloc, key, terminfopkg.version) catch false) return;
    }

    const prefix = wslTerminfoLauncherPrefix(alloc, distro) catch return;
    defer alloc.free(prefix);
    terminfo_install.install(alloc, prefix, false, .verbose_only) catch |err| {
        log.warn("wsl terminfo install failed (distro={s}): {}", .{ key, err });
        return;
    };

    // Best-effort record; a write failure just re-runs the install next
    // launch.
    if (cache) |c| c.add(
        alloc,
        key,
        terminfopkg.version,
        std.Io.Timestamp.now(global.io(), .real).toSeconds(),
    ) catch {};
}

test "terminfoDir derives the directory beside the resources dir" {
    const testing = std.testing;

    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try testing.expectEqualStrings(
        "/usr/share/terminfo",
        terminfoDir(&buf, "/usr/share/ghostty").?,
    );
}

test "terminfoDir has nothing to derive from a bare resources dir" {
    const testing = std.testing;

    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try testing.expect(terminfoDir(&buf, null) == null);
    try testing.expect(terminfoDir(&buf, "ghostty") == null);
}

/// A whole compiled terminfo entry, byte for byte as `tic -x` wrote it on this
/// machine from a small `xterm-ghostty` source, and verified readable there
/// with `tput -T xterm-ghostty colors` reporting 256.
///
/// Whole rather than a prefix, because the check is no longer only the magic:
/// a header claims section sizes and they have to be backed by bytes that
/// exist. The eight-byte stub that used to stand in here passed the old check
/// and is exactly the shape ncurses refuses.
///
/// 0432 magic, i.e. the 16-bit numeric format. `-x` does not select the other
/// one; see `terminfo_formats`.
const compiled_entry_bytes =
    "\x1a\x01\x1a\x00\x00\x00\x0e\x00\x0b\x00\x25\x00\x78\x74\x65\x72\x6d\x2d\x67\x68" ++
    "\x6f\x73\x74\x74\x79\x7c\x70\x72\x6f\x62\x65\x20\x65\x6e\x74\x72\x79\x00\x50\x00" ++
    "\x08\x00\x18\x00\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff" ++
    "\xff\xff\xff\xff\x00\x01\xff\xff\x00\x00\x02\x00\xff\xff\xff\xff\x04\x00\x0c\x00" ++
    "\x10\x00\xff\xff\xff\xff\x14\x00\x07\x00\x0d\x00\x1b\x5b\x48\x1b\x5b\x32\x4a\x00" ++
    "\x1b\x5b\x4b\x00\x1b\x5b\x4a\x00\x1b\x5b\x25\x69\x25\x70\x31\x25\x64\x3b\x25\x70" ++
    "\x32\x25\x64\x48\x00";

/// A whole `tic -x` entry WITH extended capabilities, defining Smulx, Setulc
/// and setrgbf, which is what `src/terminfo` compiles to and therefore the
/// shape that matters. 406 bytes, of which the base sections account for 227:
/// the two fixtures beside it have no extended section at all, so neither can
/// catch arithmetic that stops at the base.
const compiled_entry_bytes_ext =
    "\x1a\x01\x27\x00\x00\x00\x0e\x00\x2d\x00\x39\x00\x78\x74\x65\x72\x6d\x2d\x67\x68" ++
    "\x6f\x73\x74\x74\x79\x7c\x70\x72\x6f\x62\x65\x20\x77\x69\x74\x68\x20\x65\x78\x74" ++
    "\x65\x6e\x64\x65\x64\x20\x63\x61\x70\x73\x00\x00\x50\x00\x08\x00\x18\x00\xff\xff" ++
    "\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\x00\x01" ++
    "\xff\xff\x00\x00\x02\x00\xff\xff\xff\xff\x04\x00\x0c\x00\x10\x00\xff\xff\xff\xff" ++
    "\x14\x00\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff" ++
    "\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\x25\x00\xff\xff\xff\xff" ++
    "\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\x2a\x00\xff\xff\xff\xff\x2f\x00" ++
    "\xff\xff\xff\xff\xff\xff\xff\xff\x33\x00\x07\x00\x0d\x00\x1b\x5b\x48\x1b\x5b\x32" ++
    "\x4a\x00\x1b\x5b\x4b\x00\x1b\x5b\x4a\x00\x1b\x5b\x25\x69\x25\x70\x31\x25\x64\x3b" ++
    "\x25\x70\x32\x25\x64\x48\x00\x1b\x5b\x31\x6d\x00\x1b\x5b\x34\x6d\x00\x1b\x5b\x6d" ++
    "\x00\x1b\x5b\x32\x34\x6d\x00\x00\x00\x00\x00\x00\x03\x00\x06\x00\x9c\x00\x00\x00" ++
    "\x3f\x00\x4a\x00\x00\x00\x07\x00\x0d\x00\x1b\x5b\x35\x38\x3a\x32\x3a\x25\x70\x31" ++
    "\x25\x7b\x36\x35\x35\x33\x36\x7d\x25\x2f\x25\x64\x25\x3b\x25\x70\x31\x25\x7b\x32" ++
    "\x35\x36\x7d\x25\x2f\x25\x7b\x32\x35\x35\x7d\x25\x26\x25\x64\x25\x3b\x25\x70\x31" ++
    "\x25\x7b\x32\x35\x35\x7d\x25\x26\x25\x64\x25\x6d\x00\x1b\x5b\x34\x3a\x25\x70\x31" ++
    "\x25\x64\x6d\x00\x1b\x5b\x33\x38\x3a\x32\x3a\x25\x70\x31\x25\x7b\x36\x35\x35\x33" ++
    "\x36\x7d\x25\x2f\x25\x64\x3a\x25\x70\x31\x25\x7b\x32\x35\x36\x7d\x25\x2f\x25\x7b" ++
    "\x32\x35\x35\x7d\x25\x26\x25\x64\x3a\x25\x70\x31\x25\x7b\x32\x35\x35\x7d\x25\x26" ++
    "\x25\x64\x25\x6d\x00\x53\x65\x74\x75\x6c\x63\x00\x53\x6d\x75\x6c\x78\x00\x73\x65" ++
    "\x74\x72\x67\x62\x66\x00";

/// Where the base sections of `compiled_entry_bytes_ext` end, computed by hand
/// from its header. Named so the truncation test can assert on the window that
/// used to be open: every length from here to 405 was accepted.
const compiled_entry_ext_base_end = 227;

/// The same source as `compiled_entry_bytes` with `colors#65536`, which is
/// what makes `tic` switch to the 01036 magic and 32-bit numbers. Kept so
/// both formats are exercised by a file a reader actually accepts rather
/// than by a handcrafted header.
const compiled_entry_bytes_32 =
    "\x1e\x02\x14\x00\x00\x00\x0e\x00\x06\x00\x0c\x00\x78\x74\x65\x72\x6d\x2d\x62\x69" ++
    "\x67\x7c\x70\x72\x6f\x62\x65\x20\x62\x69\x67\x00\x50\x00\x00\x00\xff\xff\xff\xff" ++
    "\x18\x00\x00\x00\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff" ++
    "\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff" ++
    "\xff\xff\xff\xff\x00\x00\x01\x00\xff\xff\x00\x00\x02\x00\xff\xff\xff\xff\x04\x00" ++
    "\x07\x00\x0d\x00\x1b\x5b\x48\x1b\x5b\x32\x4a\x00";

test "terminfoHasEntry finds a compiled entry in a hex subdirectory" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // The only layout that counts on Windows: MSYS2/Cygwin ncurses is built
    // without MIXED_CASE_FILENAMES and reads the two-digit hex of the name's
    // first byte ('x' == 0x78).
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "78");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "78/xterm-ghostty",
        .data = compiled_entry_bytes,
    });
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", alloc);

    try testing.expect(terminfoHasEntry(dir, "xterm-ghostty"));
}

test "terminfoHasEntry accepts the 32-bit numeric format as well as the 16-bit one" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // Both are real `tic` output. The section arithmetic differs between them
    // (numbers are four bytes wide rather than two), so accepting one is no
    // evidence about the other.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "78");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "78/xterm-ghostty",
        .data = compiled_entry_bytes_32,
    });
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", alloc);

    try testing.expect(terminfoHasEntry(dir, "xterm-ghostty"));
}

test "terminfoHasEntry rejects an entry truncated anywhere after the magic" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // The magic alone said yes to every one of these while ncurses said no.
    // 2 and 6 bytes do not even carry a whole header; the rest carry one that
    // promises sections the file does not contain.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "78");
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", alloc);

    for ([_]usize{ 2, 6, 12, 13, 64, compiled_entry_bytes.len - 1 }) |len| {
        errdefer std.log.err("truncation to {d} bytes was accepted", .{len});
        try tmp.dir.writeFile(testing.io, .{
            .sub_path = "78/xterm-ghostty",
            .data = compiled_entry_bytes[0..len],
        });
        try testing.expect(!terminfoHasEntry(dir, "xterm-ghostty"));
    }

    // And the whole file is still accepted, so the test above is not passing
    // because the check now refuses everything.
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "78/xterm-ghostty",
        .data = compiled_entry_bytes,
    });
    try testing.expect(terminfoHasEntry(dir, "xterm-ghostty"));
}

test "terminfoHasEntry accepts an entry with extended capabilities" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "78");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "78/xterm-ghostty",
        .data = compiled_entry_bytes_ext,
    });
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", alloc);

    try testing.expect(terminfoHasEntry(dir, "xterm-ghostty"));
}

test "terminfoHasEntry rejects a truncated extended section" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // The window that was open. The arithmetic stopped at the base sections,
    // so every length from the end of those to one byte short of the whole
    // file was accepted while ncurses refused a good number of them, and
    // neither fixture without an extended section could show it. The shipped
    // entry has extended capabilities, so this is the shape that matters.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "78");
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", alloc);

    // Sanity first: the base sections really do end where the window starts.
    try testing.expect(compiled_entry_ext_base_end < compiled_entry_bytes_ext.len);

    for ([_]usize{
        compiled_entry_ext_base_end + 1,
        compiled_entry_ext_base_end + 2,
        compiled_entry_ext_base_end + 11,
        300,
        compiled_entry_bytes_ext.len - 1,
    }) |len| {
        errdefer std.log.err("extended truncation to {d} bytes was accepted", .{len});
        try tmp.dir.writeFile(testing.io, .{
            .sub_path = "78/xterm-ghostty",
            .data = compiled_entry_bytes_ext[0..len],
        });
        try testing.expect(!terminfoHasEntry(dir, "xterm-ghostty"));
    }

    // Cut exactly at the end of the base sections it IS accepted, and that is
    // not a gap: the result is a valid entry that simply has no extended
    // capabilities, which is what ncurses makes of it too. Refusing it would
    // be stricter than the reader for no gain.
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "78/xterm-ghostty",
        .data = compiled_entry_bytes_ext[0..compiled_entry_ext_base_end],
    });
    try testing.expect(terminfoHasEntry(dir, "xterm-ghostty"));

    // Trailing bytes are refused too. The size has to be exactly what the
    // header accounts for, which is stricter than ncurses on purpose.
    const padded = try alloc.print(
        "{s}\x00\x00",
        .{compiled_entry_bytes_ext},
    );
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "78/xterm-ghostty", .data = padded });
    try testing.expect(!terminfoHasEntry(dir, "xterm-ghostty"));

    // And the whole file is accepted, so none of the above passes because the
    // check refuses everything with an extended section.
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "78/xterm-ghostty",
        .data = compiled_entry_bytes_ext,
    });
    try testing.expect(terminfoHasEntry(dir, "xterm-ghostty"));
}

test "terminfoHasEntry rejects a header with a negative section size" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // The sizes are signed shorts. Read as unsigned, a negative one becomes a
    // huge section that the file happens to be too small for, so the length
    // check would refuse it anyway; ncurses refuses it on sign alone and so
    // does this, because a file large enough to satisfy the arithmetic must
    // not be the thing that decides.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "78");
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", alloc);

    var bytes: [compiled_entry_bytes.len]u8 = undefined;
    @memcpy(bytes[0..], compiled_entry_bytes[0..bytes.len]);
    std.mem.writeInt(u16, bytes[2..4], 0xffff, .little); // names_size = -1
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "78/xterm-ghostty",
        .data = &bytes,
    });

    try testing.expect(!terminfoHasEntry(dir, "xterm-ghostty"));
}

test "terminfoHasEntry rejects a letter subdirectory no reader here can use" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // A real compiled entry, in the layout `tic` writes on a Linux host.
    // MSYS2/Cygwin ncurses cannot read it, so it must not open the gate.
    // Measured on Git Bash with identical bytes in both layouts:
    //
    //   78/xterm-hexcase    -> tput -T xterm-hexcase colors    -> 256
    //   x/xterm-lettercase  -> tput -T xterm-lettercase colors
    //                          -> tput: unknown terminal "xterm-lettercase"
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "x");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "x/xterm-ghostty",
        .data = compiled_entry_bytes,
    });
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", alloc);

    try testing.expect(!terminfoHasEntry(dir, "xterm-ghostty"));
}

test "terminfoHasEntry rejects uncompiled source sitting at the entry path" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // The file this build installs into that tree is uncompiled source, so
    // copying it to the entry path is the plausible first attempt at shipping
    // a compiled one. ncurses refuses it, and so must we: the path is
    // readable, only the magic number tells them apart.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "78");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "78/xterm-ghostty",
        .data = "#\tReconstructed via infocmp\nxterm-ghostty|stub,\n\tcolors#256,\n",
    });
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", alloc);

    try testing.expect(!terminfoHasEntry(dir, "xterm-ghostty"));
}

test "terminfoHasEntry rejects a directory at the entry path" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // A name existing is not an entry. A directory is the cheapest way to
    // make the path resolve while holding nothing ncurses can read.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "78/xterm-ghostty");
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", alloc);

    try testing.expect(!terminfoHasEntry(dir, "xterm-ghostty"));
}

test "terminfoHasEntry rejects a directory holding only the shipped source" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // Exactly what a Windows build ships: the uncompiled source under its own
    // name, which is also the sentinel resourcesDir detects the tree by.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "ghostty.terminfo",
        .data = "xterm-ghostty|stub,\n\tcolors#256,\n",
    });
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", alloc);

    try testing.expect(!terminfoHasEntry(dir, "xterm-ghostty"));
}

test "terminfoHasEntry rejects a missing directory, an empty term and a short file" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "78");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "78/xterm-short", .data = "\x1e" });
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", alloc);

    try testing.expect(!terminfoHasEntry(dir, ""));
    try testing.expect(!terminfoHasEntry(dir, "xterm-short"));

    const missing = try alloc.print("{s}/nope", .{dir});
    try testing.expect(!terminfoHasEntry(missing, "xterm-ghostty"));
}

/// Build a shipped-shape resources tree under `tmp` and return its resources
/// directory, i.e. `<root>/share/ghostty`, with the terminfo directory beside
/// it at `<root>/share/terminfo`. When `entry` is given it is written as the
/// compiled entry for that terminal name, in the hex layout.
fn testResourcesTree(
    alloc: Allocator,
    tmp: *std.testing.TmpDir,
    entry: ?[]const u8,
) ![]const u8 {
    const io = std.testing.io;

    try tmp.dir.createDirPath(io, "share/ghostty");
    try tmp.dir.createDirPath(io, "share/terminfo");
    try tmp.dir.writeFile(io, .{
        .sub_path = "share/terminfo/ghostty.terminfo",
        .data = "xterm-ghostty|stub,\n\tcolors#256,\n",
    });

    if (entry) |name| {
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const sub_dir = try std.mem.print(
            &buf,
            "share/terminfo/{x:0>2}",
            .{name[0]},
        );
        try tmp.dir.createDirPath(io, sub_dir);

        var file_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const sub_path = try std.mem.print(
            &file_buf,
            "share/terminfo/{x:0>2}/{s}",
            .{ name[0], name },
        );
        try tmp.dir.writeFile(io, .{
            .sub_path = sub_path,
            .data = compiled_entry_bytes,
        });
    }

    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    return try alloc.print("{s}/share/ghostty", .{root});
}

test "termDecision opens the gate when both facts are true" {
    const testing = std.testing;

    // The assertion the suite did not have. Hard-wiring the Windows side to
    // the fallback and deleting the pointer used to leave everything green,
    // because TERMINFO_DIRS was only ever asserted absent and the one
    // configured-term assertion sat in a test that skips on Windows. This one
    // runs everywhere and dies on exactly that mutation.
    const open = termDecision("xterm-ghostty", true, true, true);
    try testing.expectEqualStrings("xterm-ghostty", open.term);
    try testing.expect(open.point_at_dir);
    try testing.expect(open.refusal == null);
}

test "termDecision refuses for the right reason and says which" {
    const testing = std.testing;

    // No directory: nothing to point at and nothing to resolve from.
    const none = termDecision("xterm-ghostty", false, false, false);
    try testing.expectEqualStrings(fallback_term, none.term);
    try testing.expect(!none.point_at_dir);
    try testing.expectEqual(TermDecision.Refusal.no_dir, none.refusal.?);

    // A directory the child cannot open. Withheld rather than handed over,
    // because a path that resolves by accident of the child's working drive
    // reads as configuration that works.
    const unreadable = termDecision("xterm-ghostty", true, false, false);
    try testing.expectEqualStrings(fallback_term, unreadable.term);
    try testing.expect(!unreadable.point_at_dir);
    try testing.expectEqual(TermDecision.Refusal.unreadable_path, unreadable.refusal.?);

    // Readable, no entry for this name. Still handed over: a directory with no
    // database in it is harmless and xterm-256color resolves elsewhere.
    const no_entry = termDecision("xterm-ghostty", true, true, false);
    try testing.expectEqualStrings(fallback_term, no_entry.term);
    try testing.expect(no_entry.point_at_dir);
    try testing.expectEqual(TermDecision.Refusal.no_entry, no_entry.refusal.?);

    // Every reason has its own sentence, so the log line can be acted on. A
    // new variant with no sentence, or one copied from its neighbour, fails
    // here rather than shipping an unactionable warning.
    inline for (@typeInfo(TermDecision.Refusal).@"enum".field_values) |a_value| {
        const ra: TermDecision.Refusal = @fromBackingInt(a_value);
        try testing.expect(ra.explain().len > 0);

        inline for (@typeInfo(TermDecision.Refusal).@"enum".field_values) |b_value| {
            if (a_value == b_value) continue;
            const rb: TermDecision.Refusal = @fromBackingInt(b_value);
            try testing.expect(!std.mem.eql(u8, ra.explain(), rb.explain()));
        }
    }
}

test "applyTermEnv writes the configured term and the pointer when told to" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // The other half of the open direction, and the half that runs on Windows:
    // a test at the decision level alone cannot catch the put being hard-wired
    // to the fallback, or the pointer line being deleted. This can, without
    // needing a UNC install to reach the open case end to end.
    var env = EnvMap.init(alloc);
    defer env.deinit();
    try applyTermEnv(&env, "/opt/wintty/share/terminfo", .{
        .term = "xterm-ghostty",
        .point_at_dir = true,
        .refusal = null,
    });

    try testing.expectEqualStrings("xterm-ghostty", env.get("TERM").?);
    try testing.expectEqualStrings("truecolor", env.get("COLORTERM").?);
    // Both names spelled out, not terminfo_var: the const follows its own
    // flip, so an assertion through it cannot tell TERMINFO from
    // TERMINFO_DIRS. Naming both makes the flip a failure on every platform.
    const expected_var = if (comptime builtin.target.os.tag == .windows)
        "TERMINFO_DIRS"
    else
        "TERMINFO";
    const other_var = if (comptime builtin.target.os.tag == .windows)
        "TERMINFO"
    else
        "TERMINFO_DIRS";
    try testing.expectEqualStrings(
        "/opt/wintty/share/terminfo",
        env.get(expected_var).?,
    );
    try testing.expect(env.get(other_var) == null);
}

test "applyTermEnv withholds the pointer when told to" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var env = EnvMap.init(alloc);
    defer env.deinit();
    try applyTermEnv(&env, "C:\\Wintty/share/terminfo", .{
        .term = fallback_term,
        .point_at_dir = false,
        .refusal = .unreadable_path,
    });

    try testing.expectEqualStrings(fallback_term, env.get("TERM").?);
    try testing.expect(env.get("TERMINFO") == null);
    try testing.expect(env.get("TERMINFO_DIRS") == null);
}

test "TERM_FEATURES carries this build's feature string and replaces an inherited one" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var env = EnvMap.init(alloc);
    defer env.deinit();
    // A child of another terminal inherits that terminal's advertisement. The
    // spec warns an inherited value can be stale or come from another process,
    // so this build's value replaces it rather than joining it.
    try env.put("TERM_FEATURES", "T2M");
    try applyTermFeaturesEnv(&env);

    try testing.expectEqualStrings(term_features, env.get("TERM_FEATURES").?);
    try testing.expect(!std.mem.startsWith(u8, env.get("TERM_FEATURES").?, "T2M"));

    // The string is a sequence of the spec's codes, longest first so `Sx` is
    // never read as `S`, with every integer value inside its declared width.
    // A code that is not in the table, or a value that overflows it, fails here.
    const Table = struct { code: []const u8, bits: u8 };
    const table = [_]Table{
        .{ .code = "Cw", .bits = 0 }, .{ .code = "Lr", .bits = 0 }, .{ .code = "M", .bits = 0 },
        .{ .code = "Sc", .bits = 3 }, .{ .code = "U", .bits = 0 },  .{ .code = "Aw", .bits = 0 },
        .{ .code = "Uw", .bits = 6 }, .{ .code = "Ts", .bits = 2 }, .{ .code = "B", .bits = 0 },
        .{ .code = "F", .bits = 0 },  .{ .code = "Gs", .bits = 0 }, .{ .code = "Go", .bits = 0 },
        .{ .code = "Sy", .bits = 0 }, .{ .code = "H", .bits = 0 },  .{ .code = "No", .bits = 0 },
        .{ .code = "Sx", .bits = 0 }, .{ .code = "P", .bits = 0 },  .{ .code = "T", .bits = 2 },
    };
    var rest: []const u8 = term_features;
    var seen: usize = 0;
    while (rest.len > 0) {
        // The longest code that matches here wins, whatever order the table
        // is written in: `Uw18` must not be read as `U` followed by a stray
        // `w`, and `Sx` must not be read as `S`. The first version of this
        // walk took the first match in table order and failed on exactly
        // that, on a string that was correct.
        var best: ?usize = null;
        for (table, 0..) |entry, i| {
            if (!std.mem.startsWith(u8, rest, entry.code)) continue;
            if (best == null or entry.code.len > table[best.?].code.len) best = i;
        }
        // No code in the table matches here: an unknown code in the string.
        try testing.expect(best != null);
        const entry = table[best.?];
        rest = rest[entry.code.len..];
        if (entry.bits > 0) {
            const end = std.mem.indexOfNone(u8, rest, "0123456789") orelse rest.len;
            const value = try std.fmt.parseInt(u8, rest[0..end], 10);
            try testing.expect(value < (@as(u16, 1) << @intCast(entry.bits)));
            rest = rest[end..];
        } else {
            try testing.expect(rest.len == 0 or !std.ascii.isDigit(rest[0]));
        }
        seen += 1;
    }
    try testing.expect(seen > 0);
}

test "setupTermEnv windows: a source-only tree keeps the conservative TERM" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // Exactly what this build ships: the terminfo SOURCE and no compiled
    // database. This is the decision the whole change is named for, so it is
    // asserted on the composed environment and not only on the predicate.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const resources = try testResourcesTree(alloc, &tmp, null);

    var env = EnvMap.init(alloc);
    defer env.deinit();
    try setupTermEnv(&env, resources, "xterm-ghostty");

    try testing.expectEqualStrings(fallback_term, env.get("TERM").?);
    try testing.expectEqualStrings("truecolor", env.get("COLORTERM").?);
    // No pointer either. A temp directory is drive-lettered, like every
    // ordinary install, and a drive-lettered terminfo path is one no reader
    // on Windows can open; see terminfoPathIsChildReadable. Setting it anyway
    // is how this looked like it worked.
    try testing.expect(env.get("TERMINFO_DIRS") == null);
    try testing.expect(env.get("TERMINFO") == null);
}

test "setupTermEnv windows: a compiled entry does not open the gate under a drive letter" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // The same tree WITH a compiled entry in the hex layout beside it, which
    // is the state the gate was said to clear itself in. It does not, and
    // this is the assertion that says so: the entry is real and readable by
    // us, and the child still cannot be told where it is, because the only
    // spelling we have for the path carries a drive letter.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const resources = try testResourcesTree(alloc, &tmp, "xterm-ghostty");

    // Our own reader agrees the entry is there, so what follows is about the
    // path and not about the file.
    var terminfo_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = terminfoDir(&terminfo_buf, resources).?;
    try testing.expect(terminfoHasEntry(dir, "xterm-ghostty"));

    var env = EnvMap.init(alloc);
    defer env.deinit();
    try setupTermEnv(&env, resources, "xterm-ghostty");

    try testing.expectEqualStrings(fallback_term, env.get("TERM").?);
}

test "setupTermEnvBy windows: a readable path with a compiled entry opens the gate" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // The joined open case: a real compiled entry in a real tree, the real
    // entry reader, the real decision and the real apply, with the one fact
    // Windows cannot produce honestly (a terminfo path with no drive letter)
    // injected. Hard-wiring either fact to a refusal, or flipping
    // terminfo_var, fails here without anything depending on the machine.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const resources = try testResourcesTree(alloc, &tmp, "xterm-ghostty");

    var env = EnvMap.init(alloc);
    defer env.deinit();
    try setupTermEnvBy(
        &env,
        resources,
        "xterm-ghostty",
        terminfoPathAlwaysReadable,
        terminfoHasEntry,
    );

    try testing.expectEqualStrings("xterm-ghostty", env.get("TERM").?);
    try testing.expectEqualStrings("truecolor", env.get("COLORTERM").?);
    var terminfo_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = terminfoDir(&terminfo_buf, resources).?;
    try testing.expectEqualStrings(dir, env.get("TERMINFO_DIRS").?);
    // The other name spelled out: terminfo_var would follow its own flip.
    try testing.expect(env.get("TERMINFO") == null);
}

/// The one fact the seam test has to invent: a path with no drive letter.
fn terminfoPathAlwaysReadable(dir: []const u8) bool {
    _ = dir;
    return true;
}

test "terminfoPathIsChildReadable refuses every drive-lettered spelling" {
    const testing = std.testing;

    // Measured against a real `tic` entry on this machine, with
    // `tput -T xterm-ghostty colors` in Git Bash. None of these resolve
    // except by accident of which drive the child started on, and the value
    // the lookup composes is the third: maybeDir writes its half with '/' and
    // std.fs.path.join appends with the host separator.
    for ([_][]const u8{
        "C:/Program Files/Wintty/share/terminfo",
        "C:\\Program Files\\Wintty\\share\\terminfo",
        "C:\\Program Files\\Wintty/share/terminfo",
        "Z:\\Wintty\\share\\terminfo",
        "",
    }) |dir| {
        errdefer std.log.err("accepted an unreadable terminfo path: {s}", .{dir});
        try testing.expect(!terminfoPathIsChildReadable(dir));
    }

    // And the shapes that do resolve, so this is a predicate and not a
    // constant. A UNC install has no drive designator and nothing to split
    // on; the POSIX form is what the same library uses for its own database.
    for ([_][]const u8{
        "\\\\fileserver\\apps\\Wintty\\share\\terminfo",
        "//fileserver/apps/Wintty/share/terminfo",
        "/usr/share/terminfo",
    }) |dir| {
        errdefer std.log.err("refused a readable terminfo path: {s}", .{dir});
        try testing.expect(terminfoPathIsChildReadable(dir));
    }
}

test "terminfoHasEntry is per name, not per database" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // Asserted on the predicate rather than through setupTermEnv, because on
    // Windows that would now answer the fallback for the path's sake and pass
    // whatever this returned.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const resources = try testResourcesTree(alloc, &tmp, "xterm-kitty");

    var terminfo_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = terminfoDir(&terminfo_buf, resources).?;

    try testing.expect(terminfoHasEntry(dir, "xterm-kitty"));
    try testing.expect(!terminfoHasEntry(dir, "xterm-ghostty"));
}

test "setupTermEnv: no resources directory means no terminfo pointer at all" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var env = EnvMap.init(alloc);
    defer env.deinit();
    try setupTermEnv(&env, null, "xterm-ghostty");

    try testing.expectEqualStrings(fallback_term, env.get("TERM").?);
    try testing.expectEqualStrings("truecolor", env.get("COLORTERM").?);
    try testing.expect(env.get("TERMINFO") == null);
    try testing.expect(env.get("TERMINFO_DIRS") == null);
}

test "setupTermEnv non-windows: the configured term is used as given" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // The gate is Windows-only on purpose: elsewhere the name usually
    // resolves from the system database, which this code cannot see, so
    // applying it would downgrade working sessions.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const resources = try testResourcesTree(alloc, &tmp, null);

    var env = EnvMap.init(alloc);
    defer env.deinit();
    try setupTermEnv(&env, resources, "xterm-ghostty");

    try testing.expectEqualStrings("xterm-ghostty", env.get("TERM").?);
    try testing.expect(env.get("TERMINFO") != null);
}

test "terminfoHasEntry rejects a relative dir without reaching openFileAbsolute" {
    const testing = std.testing;

    // openFileAbsolute asserts an absolute path, so a relative one has to be
    // turned away before it gets there rather than panic.
    for ([_][]const u8{ "share/terminfo", "terminfo", ".", "" }) |dir| {
        try testing.expect(!terminfoHasEntry(dir, "xterm-ghostty"));
    }
}

test "wslTerminfoLauncherPrefix builds wsl sh -c prefix" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const prefix = try wslTerminfoLauncherPrefix(alloc, "Ubuntu");
    try testing.expectEqual(@as(usize, 6), prefix.len);
    try testing.expectEqualStrings("wsl.exe", prefix[0]);
    try testing.expectEqualStrings("-d", prefix[1]);
    try testing.expectEqualStrings("Ubuntu", prefix[2]);
    try testing.expectEqualStrings("--", prefix[3]);
    try testing.expectEqualStrings("sh", prefix[4]);
    try testing.expectEqualStrings("-c", prefix[5]);

    // Default distro (empty) omits -d.
    const prefix_def = try wslTerminfoLauncherPrefix(alloc, "");
    try testing.expectEqual(@as(usize, 4), prefix_def.len);
    try testing.expectEqualStrings("wsl.exe", prefix_def[0]);
    try testing.expectEqualStrings("--", prefix_def[1]);
    try testing.expectEqualStrings("sh", prefix_def[2]);
    try testing.expectEqualStrings("-c", prefix_def[3]);
}

test "wslDistroSlug always yields a valid DiskCache key" {
    const testing = std.testing;
    var buf: [256]u8 = undefined;

    // Adversarial names that previously slugged to invalid hostname keys
    // (leading/trailing '-', empty labels, over-long) and silently disabled
    // the cache. All must now pass DiskCache.isValidCacheKey.
    const names = [_][]const u8{
        "Ubuntu",
        "Ubuntu-24.04",
        "Ubuntu 22.04 LTS",
        "default",
        "Ubuntu ", // trailing space -> would have been "Ubuntu-"
        " -weird- ", // leading/trailing junk
        "My_Distro_",
        "....", // all non-alnum
        &@as([100]u8, @splat('x')), // over-long label
        "",
    };
    inline for (names) |name| {
        const slug = wslDistroSlug(&buf, name);
        try testing.expect(DiskCache.isValidCacheKey(slug));
    }

    // Concrete spot-checks.
    try testing.expectEqualStrings("Ubuntu-24-04", wslDistroSlug(&buf, "Ubuntu-24.04"));
    try testing.expectEqualStrings("Ubuntu", wslDistroSlug(&buf, "Ubuntu "));
    try testing.expectEqualStrings("wsl", wslDistroSlug(&buf, "...."));
    try testing.expect(wslDistroSlug(&buf, &@as([100]u8, @splat('x'))).len == 63);
}

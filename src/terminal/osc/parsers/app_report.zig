const std = @import("std");

const osc = @import("../../osc.zig");
const Parser = osc.Parser;
const Command = osc.Command;
const AppReport = osc.AppReport;

const log = std.log.scoped(.terminal_osc);

/// Parse the app-level queries: OSC 776 (cell size), OSC 7770 (font
/// size) and OSC 702 (version).
///
/// Each is a query with no arguments. Two forms arrive in practice:
/// the bare key (`ESC ] 776 BEL`), which opens no capture, and the key
/// followed by `;` and either nothing or `?` (`ESC ] 7770 ; ? BEL`).
/// Both name the same fact. Anything after the `;` other than an empty
/// body or `?` is not a query, and is refused rather than answered: a
/// value there is a set (`ESC ] 7770 ; 12 BEL` changes the font size)
/// or a reply, and this build honours neither.
///
/// The font size is the one exception to the empty body. In mintty
/// (`ESC ] 7770 ;` with nothing after the semicolon) it is the
/// reset-to-default SET, not a query, so for that number only `?` is
/// answered. A mintty-aware program that restores the font on exit gets
/// no reply where it expected a reset, rather than a reply standing in
/// for one.
///
/// The parser only names which fact was asked for, and keeps the
/// request's terminator for the reply. Cell metrics, font size and the
/// version all belong to the app rather than the terminal, so the
/// surface answers, the way it answers a title report.
pub fn parse(
    parser: *Parser,
    comptime kind: AppReport.Kind,
    terminator_ch: ?u8,
) ?*Command {
    if (parser.capture) |*cap| {
        const data = cap.trailing();
        const set_not_query = kind == .font_size and data.len == 0;
        if (set_not_query or data.len > 1 or (data.len == 1 and data[0] != '?')) {
            log.info("OSC {d}: expected a query, ignoring body of {d} bytes", .{
                code(kind),
                data.len,
            });
            parser.state = .invalid;
            return null;
        }
    }

    parser.command = .{ .app_report = .{
        .kind = kind,
        .terminator = osc.Terminator.init(terminator_ch),
    } };
    return &parser.command;
}

fn code(comptime kind: AppReport.Kind) u16 {
    return switch (kind) {
        .version => 702,
        .cell_size => 776,
        .font_size => 7770,
    };
}

/// The facts a reply reports, as the surface holds them.
pub const Values = struct {
    /// Cell width and height in backing pixels.
    cell_width: u32,
    cell_height: u32,
    /// Font ascent in backing pixels: from the top of the cell to the
    /// text baseline.
    cell_ascent: u32,
    /// Font size in points.
    font_points: f32,
    /// The version this binary was built as. The 702 reply carries only
    /// its major and minor numbers, which is all the sequence reports.
    version: std.SemanticVersion,
    /// The program's name, as it publishes it in `TERM_PROGRAM`. The
    /// library does not know it, so the app passes it in, and checks its
    /// length against `max_name_bytes`: the reply is written through a
    /// fixed writer, which would cut a longer reply's end off and still
    /// send it.
    name: []const u8,
};

/// Largest reply, in bytes, for a program name of at most `max_name_bytes`.
/// No other field is a string, so the version a binary was built from
/// cannot grow a reply: every number is at most ten digits.
///
/// Each bound below is one whole frame, widest in every field, with a
/// name-sized placeholder where the name goes. Written as single literals
/// so no separator between fields has to be counted by hand. The tests
/// pin the widest reply of each kind against it.
pub const max_name_bytes = 64;
const widest_name: [max_name_bytes]u8 = @splat('n');
pub const max_reply_bytes = @max(
    ("\x1b]702;" ++ widest_name ++ ";" ++ widest_name ++ ";4294967295;4294967295\x1b\\").len,
    "\x1b]776;4294967295;4294967295;4294967295\x1b\\".len,
);

/// Whether a cell size reply has anything true to say. A cell of zero
/// width or height is no cell: the surface is still setting up its font,
/// or failed to. There are no metrics then, so the reply is silence. A
/// `0;0;0` frame is read as "no metrics" by a program that knows that
/// convention and as a real answer by one that does not, and the probe
/// itself takes it for a terminal without font metrics.
pub fn hasCellMetrics(cell_width: u32, cell_height: u32) bool {
    return cell_width != 0 and cell_height != 0;
}

/// Write the reply for `kind`, ended the way the request was. Every
/// field is a value the app really holds; nothing here is filled in to
/// satisfy a shape.
///
/// Field meanings are taken from the manuals that define the sequences,
/// not from the pattern a probe matches:
///
///   rxvt.7, `Ps = 702`: "returning rxvt-unicode, the resource name,
///   the major and minor version numbers", e.g. `rxvt-unicode;urxvt;7;4`.
///   The first field is the terminal's name and the second its X
///   resource name; the example's two are two spellings of one program.
///   Wintty has no second spelling, so it sends its one name twice
///   rather than invent another. The full version string is left out:
///   the sequence reports no such field, and XTVERSION (`CSI > 0 q`) is
///   where a program reads it.
///
///   rxvt.7, `Ps = 776`: "cell-width; cell-height; font-ascent".
///
///   mintty, "Font size": the size in points, rounded to the nearest
///   whole point.
///
/// The widest reply is bounded above with the string terminator, which
/// is the longer of the two, so a BEL-ended reply always fits.
pub fn encode(
    writer: *std.Io.Writer,
    kind: AppReport.Kind,
    values: Values,
    terminator: osc.Terminator,
) std.Io.Writer.Error!void {
    const end = terminator.string();
    switch (kind) {
        .version => try writer.print("\x1b]702;{s};{s};{d};{d}{s}", .{
            values.name,
            values.name,
            values.version.major,
            values.version.minor,
            end,
        }),

        .cell_size => try writer.print("\x1b]776;{d};{d};{d}{s}", .{
            values.cell_width,
            values.cell_height,
            values.cell_ascent,
            end,
        }),

        .font_size => try writer.print("\x1b]7770;{d}{s}", .{
            @as(u32, @intFromFloat(@round(values.font_points))),
            end,
        }),
    }
}

fn expectKind(sequence: []const u8, comptime kind: AppReport.Kind) !void {
    var p: Parser = .init(null);
    for (sequence) |ch| p.next(ch);
    const cmd = (p.end(null) orelse return error.ExpectedCommand).*;
    try std.testing.expect(cmd == .app_report);
    try std.testing.expectEqual(kind, cmd.app_report.kind);
}

fn expectRejected(sequence: []const u8) !void {
    var p: Parser = .init(null);
    for (sequence) |ch| p.next(ch);
    try std.testing.expect(p.end(null) == null);
}

fn expectEncoded(
    comptime kind: AppReport.Kind,
    values: Values,
    expected: []const u8,
) !void {
    try expectEncodedAs(kind, values, .st, expected);
}

fn expectEncodedAs(
    comptime kind: AppReport.Kind,
    values: Values,
    terminator: osc.Terminator,
    expected: []const u8,
) !void {
    var buf: [max_reply_bytes]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try encode(&writer, kind, values, terminator);
    try std.testing.expectEqualStrings(expected, writer.buffered());
}

test "app report: the reply ends the way the request did, from the parser through" {
    // Every other reply in this terminal ends the way its query did, and
    // these three did not: they always ended with ST, so a program that
    // asked with BEL and read until BEL never saw its reply. The probe's
    // pattern accepts either, so a row passed while the reply was wrong
    // for half its callers.
    //
    // Each query goes through the real parser, and the terminator it
    // kept is what its reply is written with. Both forms of each query,
    // the bare key and the `?`, under both terminators.
    const testing = std.testing;
    const Case = struct {
        body: []const u8,
        kind: AppReport.Kind,
        reply: []const u8,
    };
    const cases = [_]Case{
        .{ .body = "776", .kind = .cell_size, .reply = "776;9;18;14" },
        .{ .body = "776;?", .kind = .cell_size, .reply = "776;9;18;14" },
        .{ .body = "7770;?", .kind = .font_size, .reply = "7770;13" },
        .{ .body = "702", .kind = .version, .reply = "702;wintty;wintty;1;3" },
        .{ .body = "702;?", .kind = .version, .reply = "702;wintty;wintty;1;3" },
    };

    inline for (cases) |case| {
        // BEL: the byte the stream hands the parser at the end.
        var p: Parser = .init(null);
        for (case.body) |ch| p.next(ch);
        const cmd = (p.end(0x07) orelse return error.ExpectedCommand).*;
        try testing.expect(cmd == .app_report);
        try testing.expectEqual(case.kind, cmd.app_report.kind);
        try testing.expectEqual(.bel, cmd.app_report.terminator);
        try expectEncodedAs(
            case.kind,
            testValues(),
            cmd.app_report.terminator,
            "\x1b]" ++ case.reply ++ "\x07",
        );

        // ST: the stream ends the sequence without a terminator byte.
        var q: Parser = .init(null);
        for (case.body) |ch| q.next(ch);
        const cmd_st = (q.end(null) orelse return error.ExpectedCommand).*;
        try testing.expect(cmd_st == .app_report);
        try testing.expectEqual(case.kind, cmd_st.app_report.kind);
        try testing.expectEqual(.st, cmd_st.app_report.terminator);
        try expectEncodedAs(
            case.kind,
            testValues(),
            cmd_st.app_report.terminator,
            "\x1b]" ++ case.reply ++ "\x1b\\",
        );
    }
}

const test_name = "wintty";

fn testValues() Values {
    return .{
        .cell_width = 9,
        .cell_height = 18,
        .cell_ascent = 14,
        .font_points = 13.0,
        .version = .{ .major = 1, .minor = 3, .patch = 1 },
        .name = test_name,
    };
}

test "app report: the cell size reply is width, height, font ascent" {
    // OSC 776. rxvt.7: "cell-width; cell-height; font-ascent".
    try expectEncoded(.cell_size, testValues(), "\x1b]776;9;18;14\x1b\\");
}

test "app report: the cell size reply reports the cells it was given" {
    // The numbers are the surface's, not a constant: a resized or
    // rescaled surface answers with its own metrics, and the ascent is
    // neither the height nor a constant standing in for one.
    var values = testValues();
    values.cell_width = 12;
    values.cell_height = 25;
    values.cell_ascent = 19;
    try expectEncoded(.cell_size, values, "\x1b]776;12;25;19\x1b\\");
}

test "app report: a cell of no size has no metrics to report" {
    // A surface still setting up its font, or one whose font failed, has
    // a zero cell. There is nothing true to say about it, so the surface
    // sends nothing rather than a `0;0;0` frame that reads as an answer.
    const has = hasCellMetrics;
    try std.testing.expect(has(9, 18));
    try std.testing.expect(has(1, 1));
    try std.testing.expect(!has(0, 0));
    try std.testing.expect(!has(0, 18));
    try std.testing.expect(!has(9, 0));
}

test "app report: the font size reply is whole points" {
    // OSC 7770. terminfo.dev matches `7770;[0-9]+`.
    try expectEncoded(.font_size, testValues(), "\x1b]7770;13\x1b\\");
}

test "app report: a fractional font size is rounded to the nearest point" {
    // Zooming steps by fractions of a point; the protocol carries an
    // integer, so 12.6 is reported as 13 and 12.4 as 12.
    var values = testValues();
    values.font_points = 12.6;
    try expectEncoded(.font_size, values, "\x1b]7770;13\x1b\\");
    values.font_points = 12.4;
    try expectEncoded(.font_size, values, "\x1b]7770;12\x1b\\");
}

test "app report: the version reply is name, resource name, major, minor" {
    // OSC 702. rxvt.7: "the resource name, the major and minor version
    // numbers". The last two fields are this version's major and minor,
    // and the patch never appears: the sequence has no field for it.
    try expectEncoded(.version, testValues(), "\x1b]702;wintty;wintty;1;3\x1b\\");
}

test "app report: the version reply carries the name and the numbers it was given" {
    // A name the encoder could not know, and numbers distinct from the
    // patch and from each other: a reply that sent its own name, the
    // patch, a constant, or the two in the wrong order fails.
    var values = testValues();
    values.name = "other";
    values.version = .{ .major = 10, .minor = 20, .patch = 30 };
    try expectEncoded(.version, values, "\x1b]702;other;other;10;20\x1b\\");
}

test "app report: a pre-release and build metadata change no field" {
    // The reply reports major and minor only. A release candidate, an
    // untagged build's branch and its hash are all outside those two
    // numbers, so none of them can reach the reply: there is no string
    // in it for a `+` or a `-` to break.
    var values = testValues();
    values.version.pre = "master";
    values.version.build = "0d7b751";
    try expectEncoded(.version, values, "\x1b]702;wintty;wintty;1;3\x1b\\");
}

test "app report: the widest reply of each kind fits the reply buffer whole" {
    // The widest 702 reply has the longest admitted name in both name
    // fields and a ten-digit number in each of the others; 776 has three
    // such numbers. The reply is written through a fixed writer, so one
    // that overflows is cut short and still sent, and the end of its
    // frame is what a cut reply loses first.
    //
    // Each reply is compared with the frame it should be, byte for byte.
    // The expected frame is written out here and not taken from
    // `max_reply_bytes`, so a reply that agreed with a wrong bound could
    // not pass: the first version of that bound was one byte short, and
    // this test is what showed it.
    const m = std.math.maxInt(u32);
    var values = testValues();
    values.name = &widest_name;
    values.version = .{ .major = m, .minor = m, .patch = m };

    var buf: [max_reply_bytes]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try encode(&writer, .version, values, .st);
    try std.testing.expectEqualStrings(
        "\x1b]702;" ++ widest_name ++ ";" ++ widest_name ++ ";4294967295;4294967295\x1b\\",
        writer.buffered(),
    );
    try std.testing.expectEqual(max_reply_bytes, writer.buffered().len);

    values.cell_width = m;
    values.cell_height = m;
    values.cell_ascent = m;
    writer.end = 0;
    try encode(&writer, .cell_size, values, .st);
    try std.testing.expectEqualStrings(
        "\x1b]776;4294967295;4294967295;4294967295\x1b\\",
        writer.buffered(),
    );

    values.font_points = 255;
    writer.end = 0;
    try encode(&writer, .font_size, values, .st);
    try std.testing.expectEqualStrings("\x1b]7770;255\x1b\\", writer.buffered());
}

// Every test name here starts with "app report", so
// `-Dtest-filter="app report"` selects this file's tests and nothing
// else. The filter matches test names, not file names, and a filter that
// matches nothing exits 0.

test "app report: OSC 776 bare key is a cell size query" {
    // The form terminfo.dev sends: no semicolon, so no capture.
    try expectKind("776", .cell_size);
}

test "app report: OSC 776 semicolon is a cell size query" {
    try expectKind("776;", .cell_size);
}

test "app report: OSC 776 question mark is a cell size query" {
    try expectKind("776;?", .cell_size);
}

test "app report: OSC 7770 question mark is a font size query" {
    // The form terminfo.dev sends.
    try expectKind("7770;?", .font_size);
}

test "app report: OSC 7770 bare key is a font size query" {
    try expectKind("7770", .font_size);
}

test "app report: OSC 702 question mark is a version query" {
    // The form terminfo.dev sends.
    try expectKind("702;?", .version);
}

test "app report: OSC 702 bare key is a version query" {
    try expectKind("702", .version);
}

test "app report: OSC 7770 setting a size is refused" {
    // This is mintty's font size SET. Answering it would report a size
    // and silently not apply the one asked for.
    try expectRejected("7770;12");
}

test "app report: OSC 7770 set value then question mark is refused" {
    try expectRejected("7770;12?");
}

test "app report: OSC 7770 resetting to the default size is refused" {
    // In mintty `ESC ] 7770 ; BEL`, nothing after the semicolon, is the
    // reset-to-default SET. It is not a query, so it gets no reply: one
    // would report a size and stand in for a reset that never happened.
    // The two real query forms beside it are still answered, so this
    // is about the empty body and not the number.
    try expectRejected("7770;");
    try expectKind("7770;?", .font_size);
    try expectKind("7770", .font_size);
}

test "app report: OSC 702 reply-shaped body is refused" {
    try expectRejected("702;other;other;1;0");
}

test "app report: OSC 776 reply-shaped body is refused" {
    try expectRejected("776;9;18;14");
}

test "app report: OSC 70 is only a prefix, so it is never a query" {
    const testing = std.testing;

    // `ESC ] 70 BEL` is not one of this build's OSCs: 70 only leads to
    // 702. With unknown-OSC reporting off, the default, it is dropped.
    {
        var p: Parser = .init(null);
        for ("70") |ch| p.next(ch);
        try testing.expect(p.end(null) == null);
    }

    // With reporting on it is reported as an unknown OSC, like the other
    // prefix-only numbers (3, 300, 77), and still not answered as a
    // version query.
    {
        var p: Parser = .init(testing.allocator);
        defer p.deinit();
        p.unknown_max_bytes = 64;
        for ("70") |ch| p.next(ch);
        const cmd = (p.end(null) orelse return error.ExpectedUnknownReport).*;
        try testing.expect(cmd == .unknown);
        try testing.expectEqualStrings("70", cmd.unknown.content);
    }
}

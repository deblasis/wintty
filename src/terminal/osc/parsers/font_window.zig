//! OSC 7777: mintty's font and window size query.
//!
//! `ESC ] 7777 ; ? ST` asks for the font size; mintty's reply is
//! `ESC ] 7777 ; <points> ST`.
//!
//! The number is also this fork's private prompt report
//! (`7777;<kind>;<hex payload>`), so only the body `?` is read as
//! mintty's query: a prompt report's kind is a letter, never `?`.
//!
//! A set (`7777;<size>`) changes the font size and resizes the window
//! with it. This build has no live font-size setter, so a set is
//! dropped rather than half-applied.

const std = @import("std");
const osc = @import("../../osc.zig");

const Parser = osc.Parser;
const Command = osc.Command;

const log = std.log.scoped(.osc_font_window);

/// The query's reply: the font size in whole points, the same rule OSC
/// 7770 reports by (mintty's own sequence says points; the probe accepts
/// a whole number).
pub fn encode(
    writer: anytype,
    points: f32,
    terminator: osc.Terminator,
) !void {
    const whole: u32 = @intFromFloat(@round(points));
    try writer.print("\x1b]7777;{d}{s}", .{ whole, terminator.string() });
}

pub fn parse(parser: *Parser, terminator_ch: ?u8) ?*Command {
    const data = if (parser.capture) |*cap| cap.trailing() else "";
    if (!std.mem.eql(u8, data, "?")) {
        // A prompt report (a letter kind) or a set.
        log.info("OSC 7777: ignoring a font/window set of {d} bytes", .{data.len});
        return null;
    }

    parser.command = .{ .font_window_size = .{
        .terminator = osc.Terminator.init(terminator_ch),
    } };
    return &parser.command;
}

test "OSC 7777: a question mark is the font/window query" {
    const testing = std.testing;

    var p: Parser = .init(null);
    defer p.deinit();

    // The parser starts at the OSC body; the stream consumed `ESC ]`.
    p.nextSlice("7777;?");
    const command = p.end(0x07) orelse return testing.expect(false);
    try testing.expectEqual(osc.Command{ .font_window_size = .{
        .terminator = .bel,
    } }, command.*);
}

test "OSC 7777: a prompt report is not this query" {
    const testing = std.testing;

    var p: Parser = .init(null);
    defer p.deinit();

    // A prompt report's body is `<kind>;<hex>`, never `?`. This body is
    // not a valid report either, and must not be read as the query.
    p.nextSlice("7777;zz");
    try testing.expect(p.end(0x07) == null);
}

test "OSC 7777: the reply is whole points, ended the way the request did" {
    const testing = std.testing;

    var buf: [32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try encode(&writer, 13.5, .bel);
    try testing.expectEqualStrings("\x1b]7777;14\x07", writer.buffered());

    var st_buf: [32]u8 = undefined;
    var st_writer: std.Io.Writer = .fixed(&st_buf);
    try encode(&st_writer, 12.0, .st);
    try testing.expectEqualStrings("\x1b]7777;12\x1b\\", st_writer.buffered());
}

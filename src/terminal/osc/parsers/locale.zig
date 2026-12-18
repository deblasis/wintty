//! OSC 701: rxvt-unicode's locale query and set.
//!
//! `ESC ] 701 ; ? ST` asks which locale the terminal runs under. The
//! reply is `ESC ] 701 ; <locale> ST`, ended the way the request was.
//!
//! A set (`701;<locale>`) names a locale for the terminal to use. This
//! terminal runs under its process's locale, and a program cannot change
//! that, so a set is dropped rather than half-applied.

const std = @import("std");
const osc = @import("../../osc.zig");

const Parser = osc.Parser;
const Command = osc.Command;

const log = std.log.scoped(.osc_locale);

/// The query's reply: the locale the terminal runs under, as the process
/// holds it. `locale` is empty when the platform has none to report, and
/// the caller answers with silence rather than an invented name.
pub fn encode(
    writer: anytype,
    locale: []const u8,
    terminator: osc.Terminator,
) !void {
    try writer.print("\x1b]701;{s}{s}", .{ locale, terminator.string() });
}

pub fn parse(parser: *Parser, terminator_ch: ?u8) ?*Command {
    const data = if (parser.capture) |*cap| cap.trailing() else "";
    if (!std.mem.eql(u8, data, "?")) {
        // A set is the only other body the sequence defines.
        log.info("OSC 701: ignoring a locale set of {d} bytes", .{data.len});
        return null;
    }

    parser.command = .{ .locale = .{
        .terminator = osc.Terminator.init(terminator_ch),
    } };
    return &parser.command;
}

test "OSC 701: a question mark is the query" {
    const testing = std.testing;

    var p: Parser = .init(null);
    defer p.deinit();

    // The parser starts at the OSC body; the stream consumed `ESC ]`.
    p.nextSlice("701;?");
    const command = p.end(0x07) orelse return testing.expect(false);
    try testing.expectEqual(osc.Command{ .locale = .{
        .terminator = .bel,
    } }, command.*);
}

test "OSC 701: a locale set is dropped" {
    const testing = std.testing;

    var p: Parser = .init(null);
    defer p.deinit();

    p.nextSlice("701;en_US.UTF-8");
    try testing.expect(p.end(0x07) == null);
}

test "OSC 701: the reply names the locale and ends the way the request did" {
    const testing = std.testing;

    var buf: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try encode(&writer, "en-US", .bel);
    try testing.expectEqualStrings("\x1b]701;en-US\x07", writer.buffered());

    var st_buf: [64]u8 = undefined;
    var st_writer: std.Io.Writer = .fixed(&st_buf);
    try encode(&st_writer, "en_US.UTF-8", .st);
    try testing.expectEqualStrings("\x1b]701;en_US.UTF-8\x1b\\", st_writer.buffered());
}

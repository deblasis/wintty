//! The reader of the previous snapshot format, pinned as a test fixture.
//!
//! This is the logic of the base commit's reader (the parent of the commit
//! that added the PROGRAM_RESUME record), reduced to the two decisions a
//! snapshot that carries the record runs into. It is kept so that what the
//! previous build does with such a snapshot is a fact in a test rather than
//! a claim in a comment. When the format next changes, extend this file
//! before changing the writer, and keep every earlier version's reader.
//!
//! Version 3 reader:
//!
//! - The envelope check knows versions 1 through 3 only. Anything else is
//!   `UnsupportedVersion`, before a single record is read.
//! - After CONTINUATION, the next record's header comes from
//!   `record.nextHeader`, and that call skips every record whose tag the
//!   build does not know, checking each skipped record's CRC on the way:
//!
//!   ```zig
//!   try checkpoint.decode(.ready, reader, try record.nextHeader(reader));
//!   ```
//!
//!   A version 3 build does not name tag 11, so the PROGRAM_RESUME record
//!   is skipped and the READY record after it is checked. The previous
//!   reader restores a version 3 snapshot that carries the record, without
//!   the record's state. That was confirmed by running the base reader on
//!   such a snapshot, and is what keeps the record at version 3.
//!
//! The record framing (`Header.decode`, `Reader`) is shared with the live
//! module because it did not change between the two readers. The tag
//! knowledge is not: this build names tag 11, so the fixture carries the
//! base's own `known` and its own copy of the skip loop, which would
//! otherwise run against this build's tag table and stop at the record.

const std = @import("std");
const record = @import("../record.zig");

/// The highest wire version this reader accepts.
pub const version: u16 = 3;

pub const magic = "GHOSTSNP";

/// The tags the version 3 reader knows. Tag 11 is not among them.
fn known(tag: record.Tag) bool {
    return switch (tag) {
        .terminal,
        .screen,
        .page,
        .history,
        .ready,
        .finish,
        .continuation,
        .kitty_image_storage,
        .kitty_image_payload,
        .kitty_image_page_placements,
        => true,

        // This build names the tag; the version 3 reader does not.
        .program_resume, _ => false,
    };
}

pub const EnvelopeError = error{ InvalidMagic, UnsupportedVersion };

/// The envelope check of the version 3 reader: its `envelope.decodeVersion`.
pub fn envelopeCheck(bytes: []const u8) EnvelopeError!void {
    if (bytes.len < magic.len + 2) return error.UnsupportedVersion;
    if (!std.mem.eql(u8, magic, bytes[0..magic.len])) return error.InvalidMagic;
    const actual_version = std.mem.readInt(u16, bytes[magic.len..][0..2], .little);
    if (actual_version < 1 or actual_version > version) return error.UnsupportedVersion;
}

pub const ReadyError = record.NextHeaderError || error{UnexpectedRecordTag};

/// The version 3 reader's `nextHeader`: the next record whose tag it knows,
/// skipping every other record to its end after checking its CRC.
fn nextHeader(source: *std.Io.Reader) record.NextHeaderError!record.Header {
    while (true) {
        const header = try record.Header.decode(source);
        if (known(header.tag)) return header;

        var skipped: record.Reader = undefined;
        skipped.initHeader(source, header);
        try skipped.payloadReader().discardAll(header.payload_len);
        try skipped.finish();
    }
}

/// The READY check of the version 3 reader on the record that follows the
/// last SCREEN's CONTINUATION. `continuation_end` is the offset of the
/// next record's header, the reader position the base `decode` is at when
/// it reaches the line quoted above.
pub fn readyCheck(bytes: []const u8, continuation_end: usize) ReadyError!void {
    var source: std.Io.Reader = .fixed(bytes[continuation_end..]);
    const header = try nextHeader(&source);
    if (header.tag != .ready) return error.UnexpectedRecordTag;
}

test {
    const testing = std.testing;

    // The envelope check refuses what the base reader refuses.
    try testing.expectError(error.UnsupportedVersion, envelopeCheck("GHOSTSNP\x04\x00"));
    try testing.expectError(error.InvalidMagic, envelopeCheck("GHOSTSNX\x03\x00"));
    try envelopeCheck("GHOSTSNP\x03\x00");

    // This build knows tag 11; the version 3 reader does not.
    try testing.expect(record.Tag.program_resume.known());
    try testing.expect(!known(.program_resume));

    // A tag-11 record is skipped on the way to READY, and a known record
    // that is not READY is the error the base reader reports.
    var skipped: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&skipped);
    try record.testWriteRaw(&w, @backingInt(record.Tag.program_resume), "history");
    try record.testWriteRaw(&w, @backingInt(record.Tag.ready), "");
    try readyCheck(skipped[0..w.end], 0);

    var wrong: [64]u8 = undefined;
    var w2: std.Io.Writer = .fixed(&wrong);
    try record.testWriteRaw(&w2, @backingInt(record.Tag.page), "");
    try record.testWriteRaw(&w2, @backingInt(record.Tag.ready), "");
    try testing.expectError(error.UnexpectedRecordTag, readyCheck(wrong[0..w2.end], 0));
}

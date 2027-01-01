//! System interface for the terminal package.
//!
//! This provides runtime-swappable function pointers for operations that
//! depend on external implementations (e.g. image decoding). Each function
//! pointer is initialized with a default implementation if available.
//!
//! This exists so that the terminal package doesn't have hard dependencies
//! on specific libraries and enables embedders of the terminal package to
//! swap out implementations as needed at startup to provide their own
//! implementations.
const std = @import("std");
const Allocator = std.mem.Allocator;
const build_options = @import("terminal_options");

/// Decode PNG data into RGBA pixels. If null, PNG decoding is unsupported
/// and the exact semantics are up to callers. For example, the Kitty Graphics
/// Protocol will work but cannot accept PNG images.
pub var decode_png: ?DecodePngFn = png: {
    if (build_options.artifact == .lib) break :png null;
    break :png &decodePngWuffs;
};

/// Decode JPEG data into RGBA pixels. Same semantics as decode_png. Used by
/// the iTerm2 OSC 1337 File= synth path which sniffs the magic bytes and
/// routes JPEG payloads through the Kitty graphics decoder.
pub var decode_jpeg: ?DecodeJpegFn = jpeg: {
    if (build_options.artifact == .lib) break :jpeg null;
    break :jpeg &decodeJpegWuffs;
};

/// Decode the first frame of a GIF into RGBA pixels. Same semantics as
/// decode_png. Used by the iTerm2 OSC 1337 File= synth path alongside PNG and
/// JPEG, and for still GIFs when decode_gif_frames is unavailable.
pub var decode_gif: ?DecodeGifFn = gif: {
    if (build_options.artifact == .lib) break :gif null;
    break :gif &decodeGifWuffs;
};

/// Decode every frame of a GIF. When this is available a multi-frame GIF
/// becomes an animation; when it is null the caller falls back to decode_gif
/// and shows the first frame only.
///
/// This is separate from decode_gif rather than replacing it because the two
/// answer different questions, and because decode_gif is what the C API
/// exposes to embedders. An embedder that only supplies a still decoder keeps
/// working unchanged.
pub var decode_gif_frames: ?DecodeGifFramesFn = gif: {
    if (build_options.artifact == .lib) break :gif null;
    break :gif &decodeGifFramesWuffs;
};

pub const DecodeError = Allocator.Error || error{InvalidData};
pub const DecodePngFn = *const fn (Allocator, []const u8) DecodeError!Image;
pub const DecodeJpegFn = *const fn (Allocator, []const u8) DecodeError!Image;
pub const DecodeGifFn = *const fn (Allocator, []const u8) DecodeError!Image;
pub const DecodeGifFramesFn = *const fn (Allocator, []const u8) DecodeError!Animation;

/// The result of decoding an image. The caller owns the returned data
/// and must free it with the same allocator that was passed to the
/// decode function.
pub const Image = struct {
    width: u32,
    height: u32,
    data: []u8,
};

/// The result of decoding an animated image. Every frame is composed to the
/// full canvas, so frames are independent of one another. The caller owns
/// every buffer and the slice, and must free them with the same allocator
/// that was passed to the decode function.
pub const Animation = struct {
    width: u32,
    height: u32,
    frames: []Frame,

    /// Total plays, zero meaning forever.
    loop_count: u32,

    /// The delay of the frame that preceded `frames`, in milliseconds.
    ///
    /// Decoders leave this zero because they return every frame. It is filled
    /// in by a caller that peels the first frame off to use as the image
    /// itself, which would otherwise lose that frame's timing.
    root_delay_ms: u32 = 0,

    /// zero_delay_frames of the frame that preceded `frames`, filled in by
    /// the same caller and for the same reason.
    root_zero_delay_frames: u32 = 0,

    pub const Frame = struct {
        data: []u8,

        /// The delay the file declares, in milliseconds. A declared zero is
        /// passed through as zero; substituting a default is the caller's
        /// policy decision.
        delay_ms: u32,

        /// How many source frames this one stands in for declared no delay.
        ///
        /// A decoder that drops frames folds their delays into the frame that
        /// replaces them, and zeros fold into zero, so a caller substituting
        /// a default gap needs a count rather than a flag. Decoders that
        /// return every frame may leave this zero.
        zero_delay_frames: u32 = 0,
    };

    pub fn deinit(self: *Animation, alloc: Allocator) void {
        for (self.frames) |frame| alloc.free(frame.data);
        alloc.free(self.frames);
        self.* = undefined;
    }
};

fn decodePngWuffs(
    alloc: Allocator,
    data: []const u8,
) DecodeError!Image {
    const wuffs = @import("wuffs");
    const result = wuffs.png.decode(
        alloc,
        data,
    ) catch |err| switch (err) {
        error.WuffsError => return error.InvalidData,
        error.OutOfMemory => return error.OutOfMemory,
        error.Overflow => return error.InvalidData,
    };

    return .{
        .width = result.width,
        .height = result.height,
        .data = result.data,
    };
}

/// Fill a buffer with cryptographically secure random bytes. If null,
/// the terminal's `std.Io` (`randomSecure`) is used. This is an override
/// for embedders whose Io has no entropy source (e.g. wasm32-freestanding,
/// where TinyIo degrades to `std.Io.failing`) or that want to control
/// the source; when set it is used on every target.
///
/// This is used for secrets, so it must be a real CSPRNG. An error
/// makes the operation that needed the entropy fail; nothing falls back
/// to weaker randomness.
pub var random_secure: ?RandomSecureFn = null;

pub const RandomSecureError = error{EntropyUnavailable};
pub const RandomSecureFn = *const fn ([]u8) RandomSecureError!void;

/// Fill `buffer` with secure random bytes from `random_secure` if set,
/// otherwise from `io`. Every use of secure entropy in the terminal
/// package goes through this so the override applies uniformly.
pub fn randomSecure(io: std.Io, buffer: []u8) std.Io.RandomSecureError!void {
    if (random_secure) |func| return func(buffer);
    return io.randomSecure(buffer);
}

/// A clock that the terminal package can read with `now`.
pub const Clock = enum {
    /// The wall clock, in nanoseconds since the Unix epoch.
    real,
};

/// Read a clock in nanoseconds. If null, the terminal's `std.Io` is used.
/// This is an override for embedders whose Io has no clock (e.g.
/// wasm32-freestanding, where TinyIo degrades to `std.Io.failing`) or
/// that want to control the time, such as in tests. When set it is used
/// on every target.
///
/// Return null if the clock can't be read. `now` then returns null too
/// and doesn't fall back to the Io.
pub var clock: ?ClockFn = null;

pub const ClockFn = *const fn (Clock) ?u64;

/// Read `which` in nanoseconds from `clock` if set, otherwise from `io`.
/// Every clock read in the terminal package goes through this so the
/// override applies uniformly.
///
/// Returns null if there is no clock. Code that needs the time to check
/// something must then refuse to go ahead rather than skip the check:
///
///     const ns = sys.now(io, .real) orelse return false;
pub fn now(io: std.Io, which: Clock) ?u64 {
    if (clock) |func| return func(which);
    const ts: std.Io.Timestamp = .now(io, switch (which) {
        .real => .real,
    });

    // An Io without a clock returns zero. A time before the epoch
    // can't be represented either.
    if (ts.nanoseconds <= 0) return null;
    return std.math.cast(u64, ts.nanoseconds);
}

test "randomSecure: override is preferred over the Io" {
    const testing = std.testing;
    const S = struct {
        fn fill(buffer: []u8) RandomSecureError!void {
            @memset(buffer, 0xAB);
        }
        fn fail(_: []u8) RandomSecureError!void {
            return error.EntropyUnavailable;
        }
    };

    // Without the override a failing Io fails.
    var buf: [8]u8 = @splat(0);
    try testing.expectError(error.EntropyUnavailable, randomSecure(std.Io.failing, &buf));

    // With it, the Io is never consulted.
    random_secure = &S.fill;
    defer random_secure = null;
    try randomSecure(std.Io.failing, &buf);
    try testing.expect(std.mem.allEqual(u8, &buf, 0xAB));

    // An override failure surfaces as the Io's error.
    random_secure = &S.fail;
    try testing.expectError(error.EntropyUnavailable, randomSecure(testing.io, &buf));
}

test "now: override is preferred over the Io" {
    const testing = std.testing;
    const S = struct {
        fn fixed(which: Clock) ?u64 {
            return switch (which) {
                .real => 1234,
            };
        }
        fn unavailable(_: Clock) ?u64 {
            return null;
        }
    };

    // Without the override, an Io with no clock has no time.
    try testing.expectEqual(null, now(std.Io.failing, .real));
    try testing.expect(now(testing.io, .real) != null);

    clock = &S.fixed;
    defer clock = null;
    try testing.expectEqual(1234, now(std.Io.failing, .real));

    // An override without a time doesn't fall back to the Io.
    clock = &S.unavailable;
    try testing.expectEqual(null, now(testing.io, .real));
}

fn decodeJpegWuffs(
    alloc: Allocator,
    data: []const u8,
) DecodeError!Image {
    const wuffs = @import("wuffs");
    const result = wuffs.jpeg.decode(
        alloc,
        data,
    ) catch |err| switch (err) {
        error.WuffsError => return error.InvalidData,
        error.OutOfMemory => return error.OutOfMemory,
        error.Overflow => return error.InvalidData,
    };

    return .{
        .width = result.width,
        .height = result.height,
        .data = result.data,
    };
}

fn decodeGifWuffs(
    alloc: Allocator,
    data: []const u8,
) DecodeError!Image {
    const wuffs = @import("wuffs");
    const result = wuffs.gif.decode(
        alloc,
        data,
    ) catch |err| switch (err) {
        error.WuffsError => return error.InvalidData,
        error.OutOfMemory => return error.OutOfMemory,
        error.Overflow => return error.InvalidData,
    };

    return .{
        .width = result.width,
        .height = result.height,
        .data = result.data,
    };
}

fn decodeGifFramesWuffs(
    alloc: Allocator,
    data: []const u8,
) DecodeError!Animation {
    const wuffs = @import("wuffs");
    var result = wuffs.gif.decodeAnimated(
        alloc,
        data,
    ) catch |err| switch (err) {
        error.WuffsError => return error.InvalidData,
        error.OutOfMemory => return error.OutOfMemory,
        error.Overflow => return error.InvalidData,
    };

    // The two Frame types are identical in layout but belong to different
    // packages, and the terminal package does not depend on wuffs. Move the
    // buffers across rather than copying them.
    //
    // Freeing explicitly rather than with errdefer: this allocation runs
    // right after the decoder committed every frame, so it is the likeliest
    // point to fail and the most expensive one to leak.
    const frames = alloc.alloc(Animation.Frame, result.frames.len) catch |err| {
        result.deinit(alloc);
        return err;
    };
    for (result.frames, frames) |src, *dst| dst.* = .{
        .data = src.data,
        .delay_ms = src.delay_ms,
        .zero_delay_frames = src.zero_delay_frames,
    };

    // The buffers now belong to `frames`, so release only the outer slice.
    alloc.free(result.frames);

    return .{
        .width = result.width,
        .height = result.height,
        .frames = frames,
        .loop_count = result.loop_count,
    };
}

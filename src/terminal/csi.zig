const lib = @import("lib.zig");

/// Modes for the ED CSI command.
pub const EraseDisplay = enum(u8) {
    below = 0,
    above = 1,
    complete = 2,
    scrollback = 3,

    /// This is an extension added by Kitty to move the viewport into the
    /// scrollback and then erase the display.
    scroll_complete = 22,
};

/// Modes for the EL CSI command.
pub const EraseLine = enum(u8) {
    right = 0,
    left = 1,
    complete = 2,
    right_unless_pending_wrap = 4,

    // Non-exhaustive so that @intToEnum never fails since the inputs are
    // user-generated.
    _,
};

/// Modes for the TBC (tab clear) command.
pub const TabClear = enum(u8) {
    current = 0,
    all = 3,

    // Non-exhaustive so that @intToEnum never fails since the inputs are
    // user-generated.
    _,
};

/// Style formats for terminal size reports.
pub const SizeReportStyle = lib.Enum(
    lib.target,
    &.{
        // XTWINOPS
        "csi_14_t",
        "csi_16_t",
        "csi_18_t",
        "csi_19_t",
        "csi_21_t",
        // iTerm2 OSC 1337 ReportCellSize. Triggered by OSC, but the
        // response (cell pixel dimensions written to the pty) shares
        // the size-report dispatch path with the XTWINOPS forms, so
        // it lives on this enum.
        "iterm2_report_cell_size",
    },
);

/// XTWINOPS CSI 22/23
pub const TitlePushPop = struct {
    op: Op,
    index: u16,

    pub const Op = enum { push, pop };
};

/// The attributes an XTPUSHSGR names, by the SGR code each is set with:
/// bit `n - 1` is code `n`, as xterm's mask is laid out. A pop restores
/// only the attributes its push named; a push that named none restores all.
pub const SgrMask = packed struct(u32) {
    bold: bool = false,
    faint: bool = false,
    italic: bool = false,
    underline: bool = false,
    blink: bool = false,
    _6: u1 = 0,
    inverse: bool = false,
    invisible: bool = false,
    strikethrough: bool = false,
    _10_20: u11 = 0,
    double_underline: bool = false,
    _22_29: u8 = 0,
    foreground: bool = false,
    background: bool = false,
    /// Code 31 is the last xterm defines; the top bit is unused.
    _31: u1 = 0,

    /// Every attribute, for a push that named none.
    pub const all: SgrMask = .{
        .bold = true,
        .faint = true,
        .italic = true,
        .underline = true,
        .blink = true,
        .inverse = true,
        .invisible = true,
        .strikethrough = true,
        .double_underline = true,
        .foreground = true,
        .background = true,
    };
    /// The mask a push's parameters name. A parameter that names no
    /// attribute is ignored; none at all names all of them. Named for the
    /// push rather than `fromParams`: the parser already has a
    /// `Rectangle.fromParams` taking two arguments, and a bare `.fromParams(`
    /// between two definitions is ambiguous at every existing call site.
    pub fn fromPushParams(params: []const u16) SgrMask {
        if (params.len == 0) return all;
        var mask: SgrMask = .{};
        for (params) |p| {
            switch (p) {
                // The current 30/31 and the deprecated 38/48.
                30, 38 => mask.foreground = true,
                31, 48 => mask.background = true,
                1 => mask.bold = true,
                2 => mask.faint = true,
                3 => mask.italic = true,
                4 => mask.underline = true,
                5 => mask.blink = true,
                7 => mask.inverse = true,
                8 => mask.invisible = true,
                9 => mask.strikethrough = true,
                21 => mask.double_underline = true,
                else => {},
            }
        }
        return mask;
    }
};

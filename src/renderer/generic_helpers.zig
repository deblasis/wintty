//! The fork's file-scope helpers for the generic renderer: pure decisions
//! and small state machines that `generic.zig` calls into, and their tests.
//!
//! `generic.zig` is upstream-owned, so the code the fork appends to it lives
//! here instead and an upstream sync only replays the call sites. Every
//! declaration takes its inputs as values and reads no renderer state, which
//! is what lets the tests below run without a GPU, a font grid or a render
//! thread.
//!
//!   - the atlas texture sync and its dropped-upload record
//!     (`syncAtlasTexture`, `replaceAtlasTexture`)
//!   - the themed-background debt a config swap owes the screen
//!     (`ThemedBackground`, `BackgroundArrival`) and the frame-draw decision
//!     (`needsRedraw`)
//!   - the custom-shader precondition (`customShaderUsable`)
//!   - cell colours: `selectionColors`, `cellForeground`, `foregroundHidden`
//!   - the device-recovery budget (`RecoveryBudget`, `AbandonReason`)

const std = @import("std");
const builtin = @import("builtin");
const configpkg = @import("../config.zig");
const font = @import("../font/main.zig");
const terminal = @import("../terminal/main.zig");

/// Whether `texture` has a dropped upload on record.
///
/// DX12's `replaceRegion` cannot fail -- it shares a signature with
/// Metal's, which cannot either -- so it swallows staging-buffer failures
/// and marks the texture instead. Backends that have no way to drop an
/// upload never report one.
fn atlasUploadDropped(texture: anytype) bool {
    if (!@hasField(@TypeOf(texture.*), "upload_dropped")) return false;
    return texture.upload_dropped;
}

/// `atlasUploadDropped`, clearing the record. `replaceRegion` only ever
/// sets it, so every sync starts by taking what the last one left behind:
/// a record left standing would make each later sync report a drop it did
/// not have, and the caller's counter would never advance again.
fn takeAtlasUploadDropped(texture: anytype) bool {
    if (!@hasField(@TypeOf(texture.*), "upload_dropped")) return false;
    return texture.takeUploadDropped();
}

/// Sync the atlas data to the given texture. If the atlas no longer fits
/// into the texture, the texture is reallocated and the whole atlas copied
/// into it; otherwise only `dirty` is copied.
///
/// `dirty` is what the atlas says this texture is missing, from
/// `font.Atlas.dirtySince`; null means the atlas has nothing to offer it.
/// That is not the same as the texture holding everything -- a sync that
/// dropped an upload lost rows the atlas has already handed over.
///
/// Returns whether the texture now holds everything it was given. A false
/// return means the caller must not advance its upload counter: the atlas
/// stops reporting a region as dirty once it has been handed over, so a
/// counter advanced over bytes that never arrived leaves them stale for as
/// long as this texture lives.
///
/// A texture that dropped an upload gets the same dirty band as anyone
/// else next time: not advancing the counter is enough on its own. Since
/// the counter stayed put, `dirtySince` either hands back a box that has
/// only grown by union over the rows that went missing, or -- if the box
/// restarted, which raises `dirty_base` above a counter we did not
/// advance -- the whole atlas. Escalating to a full upload instead would
/// ask for the largest upload the atlas can produce at exactly the moment
/// a staging buffer allocation has just failed, which is the request most
/// likely to fail again and to keep re-arming itself.
///
/// Caller must hold the font grid's read lock.
pub fn syncAtlasTexture(
    api: anytype,
    atlas: *const font.Atlas,
    texture: anytype,
    dirty: ?font.Atlas.Region,
) !bool {
    // DX12 rotates command lists across triple-buffered frames.
    // Update the texture to use the current frame's command list
    // before any upload or resize operation. Metal and OpenGL use
    // immediate uploads so they don't need this.
    if (@hasDecl(@TypeOf(api.*), "updateTextureCommandList")) {
        api.updateTextureCommandList(texture);
    }

    // Clear whatever the last sync left behind, so that what this one
    // reports describes this one. The record is still worth keeping: it
    // says this texture is missing rows nobody has re-offered yet.
    const dropped_before = takeAtlasUploadDropped(texture);

    if (atlas.size > texture.width) {
        // A grown texture is empty, so it needs the whole atlas no matter
        // how little the caller asked for.
        try replaceAtlasTexture(api, atlas, texture);
        try texture.replaceRegion(0, 0, atlas.size, atlas.size, atlas.data);
        return !atlasUploadDropped(texture);
    }

    // Nothing dirty means the atlas has nothing this texture is missing --
    // unless the last sync dropped an upload, in which case it is missing
    // exactly what that one lost and the atlas has not been asked for it
    // again. Reporting synced would advance the caller's counter over
    // those rows, which is the one thing this function exists to prevent.
    // Reporting not-synced keeps the counter back, so the next change to
    // the atlas hands `dirtySince` a consumer that is behind and it
    // re-offers them.
    //
    // Today's callers never reach this with a standing record: they only
    // call in when `atlas.modified` is ahead of their counter, and
    // `dirtySince` is null only when it is not. That is their invariant,
    // not one this function can see, so it does not lean on it.
    const region = dirty orelse return !dropped_before;

    // `replaceRegion` takes tightly packed rows and has no source
    // stride, so the narrowest thing we can hand it without copying
    // the region out first is the full-width band of rows the dirty
    // box spans, which is already a slice of the atlas data. The
    // columns outside the box come along for the ride; they hold
    // what the texture holds, so re-uploading them changes nothing.
    const stride: usize = @as(usize, atlas.size) * atlas.format.depth();
    const start: usize = @as(usize, region.y) * stride;
    const len: usize = @as(usize, region.height) * stride;
    try texture.replaceRegion(
        0,
        region.y,
        atlas.size,
        region.height,
        atlas.data[start..][0..len],
    );
    return !atlasUploadDropped(texture);
}

/// Point `texture` at a freshly allocated texture sized for `atlas`,
/// giving up the one it held.
///
/// The new texture is created before the old one is released, so that a
/// creation failure leaves `texture.*` holding a texture that still owns
/// its resource. Releasing first would leave it holding a released one,
/// and since a failed grow does not advance the atlas modified counter,
/// the next frame syncs the same texture again and releases it a second
/// time -- on DX12 that double-releases the GPU resource and returns its
/// descriptor slots to the heap twice.
///
/// This ordering is also what keeps the backends interchangeable: DX12's
/// Texture has an all-defaults zero value that deinits to nothing, but
/// Metal's and OpenGL's wrap a bare handle with no such value, so there is
/// no "invalid texture" to park in `texture.*` on the error path.
fn replaceAtlasTexture(
    api: anytype,
    atlas: *const font.Atlas,
    texture: anytype,
) !void {
    const new_texture = try api.initAtlasTexture(atlas);
    texture.deinit();
    texture.* = new_texture;
}

/// The pane background a config change owes the screen, and the frame it
/// is owed.
///
/// The pane interior and the chrome are two channels off one config. The
/// chrome repaints from the app side on every reload, because it is
/// painted by XAML and does not need a frame. The pane interior is the
/// renderer's `bg_color` draw step, which runs *inside* a frame, so the
/// background only lands if a frame that carries it is actually drawn.
///
/// That is not a given. `updateFrame` bails early on a dormant surface,
/// on synchronized output, and `drawFrameLocked` bails on an unrealized
/// or zero-sized surface and on its own no-work fast path -- and every one
/// of those bails leaves `self.config` already holding the new background.
/// The swap chain then keeps the content of the last frame it was handed,
/// and the pane reads its idle colour while the gutter and every chrome
/// surface around it read the new theme. The disagreement is by
/// construction: the chrome is the half guaranteed to update.
///
/// So the config swap records the obligation here, where none of those
/// bails can reach it, and the obligation survives until a frame that
/// actually presents clears it. Both halves matter: without the record
/// the frame is skipped, and without surviving the bails the record is
/// lost in exactly the states the theme path runs in.
///
/// File scope, and taking the values rather than reading renderer state,
/// so the matrix can be tested without a GPU (see the tests below).
pub const ThemedBackground = struct {
    /// The background a config swap named and no presented frame has
    /// carried yet, or null when nothing is owed.
    owed: ?Owed = null,

    /// The background the last presented frame carried when it was a themed
    /// one, or null if no themed frame has been presented since this
    /// renderer existed. This is the half of the seam that tells a config
    /// that *arrived* from a frame that *reached the screen*; the two
    /// disagreeing is the whole defect.
    presented: ?Owed = null,

    /// A pane background: the RGB plus the opacity that scales its alpha.
    ///
    /// Both halves travel together because both are named by the same
    /// config key pair and both reach the pane as one uniform.
    pub const Owed = struct {
        rgb: terminal.color.RGB,
        opacity: f64,

        /// The uniform a frame paints this background with. One place, so
        /// `changeConfig` and `updateFrame` cannot disagree about the
        /// alpha scaling or about macOS glass zeroing it.
        pub fn uniform(self: Owed, blur: configpkg.Config.BackgroundBlur) [4]u8 {
            var out: [4]u8 = .{
                self.rgb.r,
                self.rgb.g,
                self.rgb.b,
                @intFromFloat(@round(self.opacity * 255.0)),
            };
            if (comptime builtin.target.os.tag == .macos) switch (blur) {
                .@"macos-glass-regular",
                .@"macos-glass-clear",
                => out[3] = 0,

                else => {},
            };
            return out;
        }
    };

    /// Whether a config swap names a different pane background.
    ///
    /// Opacity counts: it is half of what the pane pixel is, so a swap
    /// that only moves it still owes a frame.
    pub fn renamed(
        old_rgb: terminal.color.RGB,
        old_opacity: f64,
        new_rgb: terminal.color.RGB,
        new_opacity: f64,
    ) bool {
        return !old_rgb.eql(new_rgb) or old_opacity != new_opacity;
    }

    /// A config swap renamed the background: the surface owes a frame, and
    /// this is the uniform the frame that discharges it must paint.
    ///
    /// Returned rather than only stored because `changeConfig` writes it
    /// into `self.uniforms` immediately, on the render thread under
    /// `draw_mutex`, before any frame has a chance to run. That write is
    /// the half of the fix that reaches a surface whose frame is skipped:
    /// the debt makes the frame happen, and the uniform makes the frame
    /// that happens carry the new theme.
    pub fn owe(
        self: *ThemedBackground,
        rgb: terminal.color.RGB,
        opacity: f64,
        blur: configpkg.Config.BackgroundBlur,
    ) [4]u8 {
        const owed: Owed = .{ .rgb = rgb, .opacity = opacity };
        self.owed = owed;
        return owed.uniform(blur);
    }

    /// Whether the surface still owes the background a frame. This is the
    /// term `drawFrameLocked`'s no-work fast path is not allowed to take.
    pub fn frameOwed(self: *const ThemedBackground) bool {
        return self.owed != null;
    }

    /// A frame carried the owed background and reached the screen: the
    /// obligation is discharged, and the frame's value is recorded so a
    /// seam read can compare it against the config that asked for it.
    ///
    /// A frame drawn with nothing owed records nothing. `presented` is the
    /// last *themed* frame, so the ordinary frames drawn between a config
    /// swap and the one that carries it must not erase what the swap was
    /// for.
    pub fn framePresented(self: *ThemedBackground) void {
        if (self.owed) |owed| {
            self.presented = owed;
        }
        self.owed = null;
    }

    /// What a seam read reports for this surface: what was asked for,
    /// what was shown, and whether the two are still in debt.
    fn arrival(self: *const ThemedBackground) BackgroundArrival {
        return .{
            .configured = self.owed orelse self.presented,
            .presented = self.presented,
            .owed = self.owed != null,
        };
    }
};

/// Whether this draw has to actually render, or whether the frame it
/// would produce is identical to the last one presented.
///
/// This is `drawFrameLocked`'s no-work fast path as a function of its
/// terms, so the surface-state matrix can be checked without a swap
/// chain. The themed-background term is the load-bearing one for this
/// job: a config swap that renamed the background has already put the new
/// colour in the uniform, and if this can answer false the pane keeps the
/// content of the last frame it was handed -- the previous theme -- while
/// every chrome surface around it, which does not depend on a frame, has
/// already repainted.
///
/// Note what this function is *not*: it is not a general "repaint on
/// config change". Only a renamed background sets that term, so the cost
/// is one frame per theme change and nothing per frame after.
const RedrawTerms = struct {
    /// The surface size differs from what the last frame was drawn at.
    size_changed: bool = false,
    /// The swap chain had to be (re)built.
    swap_chain_rebuilt: bool = false,
    /// A resize the API has recorded but not applied.
    swap_chain_resize_pending: bool = false,
    /// The last update produced frame state the drawn frame does not show.
    cells_rebuilt: bool = false,
    /// The last update rebuilt the Kitty image placements, which can
    /// change what is drawn without any cell changing.
    images_rebuilt: bool = false,
    /// An animation is mid-flight, so every draw must render.
    animation: bool = false,
    /// A config swap renamed the background and no frame has carried it
    /// yet. See `ThemedBackground`.
    themed_background_owed: bool = false,
    /// The caller asked for a synchronous draw.
    sync: bool = false,
};

pub fn needsRedraw(terms: RedrawTerms) bool {
    return terms.size_changed or
        terms.swap_chain_rebuilt or
        terms.swap_chain_resize_pending or
        terms.cells_rebuilt or
        terms.images_rebuilt or
        terms.animation or
        terms.themed_background_owed or
        terms.sync;
}

/// The pane background's arrival, as one read. This is what the seam
/// reports, so a config that arrived and a frame that was presented become
/// two values in a single readout instead of a pixel sample and a hope.
pub const BackgroundArrival = struct {
    /// The background the renderer was last asked to paint.
    configured: ?ThemedBackground.Owed,
    /// The background the last presented frame actually carried.
    presented: ?ThemedBackground.Owed,
    /// True when a config change is still owed a frame.
    owed: bool,
};

/// Whether the post-process custom shader path can be used for a frame.
///
/// `resources_valid` carries the backend-specific texture/PSO null checks
/// done at the call site (they need the concrete `Texture` / `Pipeline`
/// types, so they can't move in here). What this function owns is the
/// backend-independent precondition that has to hold for the retarget to
/// be safe at all.
///
/// `post_pipeline_count` is the load-bearing one, and it is easy to miss:
/// taking this path retargets the frame to `custom_shader_state.back_texture`,
/// and the only code that blits back to `frame.target` is the loop over
/// `post_pipelines`. With an empty list the retarget still happens but the
/// blit loop never runs, so `frame.target` is presented having never been
/// written -- the terminal renders as a transparent hole instead of falling
/// back to an unshaded terminal. An empty list is therefore "cannot use",
/// not "nothing to validate".
///
/// That list is empty whenever every configured shader failed to build: on
/// DX12, dxcompiler.dll missing at runtime, DXC rejecting the generated
/// HLSL, or pipeline creation failing. All are recoverable -- the terminal
/// just renders unshaded -- but only if we refuse the path here.
pub fn customShaderUsable(
    has_state: bool,
    resources_valid: bool,
    post_pipeline_count: usize,
) bool {
    if (!has_state) return false;
    if (post_pipeline_count == 0) return false;
    return resources_valid;
}

/// What a selected cell is drawn with.
///
/// The decision is a pure function of these inputs so that it can be
/// tested without a GPU, a font grid or a render thread. `rebuildRow`
/// used to inline it, which left it reachable by nothing.
///
/// The two values it returns are also what OSC 17 and OSC 19 report: the
/// app initialises the terminal's highlight colours from the same
/// configuration and the same fallback, so a reply and a drawing are one
/// value. A colour a program set with OSC 17/19 wins over everything.
const SelectionTerms = struct {
    /// A colour a program set with OSC 17 / OSC 19, if any.
    override_background: ?terminal.color.RGB = null,
    override_foreground: ?terminal.color.RGB = null,

    /// `selection-background` / `selection-foreground` from the config.
    configured_background: ?configpkg.Config.TerminalColor = null,
    configured_foreground: ?configpkg.Config.TerminalColor = null,

    /// Whether the cell's own style is inverse, which swaps its colours.
    inverse: bool = false,

    /// The cell's own colours, before any selection is applied.
    fg_style: terminal.color.RGB,
    /// The cell's own background. Null when it has none and is drawn on
    /// the terminal's.
    bg_style: ?terminal.color.RGB,
    /// `bg_style`, or the terminal's background when it is null.
    final_bg: terminal.color.RGB,
    /// The terminal's default foreground and background, which are what
    /// an unconfigured selection falls back to.
    default_fg: terminal.color.RGB,
    default_bg: terminal.color.RGB,

    const Colors = struct {
        background: ?terminal.color.RGB,
        foreground: terminal.color.RGB,
    };
};

/// Resolve a selected cell's two colours. See `SelectionTerms`.
///
/// Unconfigured, the selection background is the foreground and the
/// selection foreground is the background: a selection is an inversion.
/// The two are NOT interchangeable, and swapping them reports a
/// highlight colour the terminal does not draw with.
pub fn selectionColors(terms: SelectionTerms) SelectionTerms.Colors {
    const inverse = terms.inverse;

    const background: ?terminal.color.RGB = if (terms.override_background) |c|
        c
    else if (terms.configured_background) |v| switch (v) {
        .color => |color| color.toTerminalRGB(),
        .@"cell-foreground" => if (inverse) terms.bg_style else terms.fg_style,
        .@"cell-background" => if (inverse) terms.fg_style else terms.bg_style,
    } else terms.default_fg;

    const foreground: terminal.color.RGB = if (terms.override_foreground) |c|
        c
    else if (terms.configured_foreground) |v| switch (v) {
        .color => |color| color.toTerminalRGB(),
        .@"cell-foreground" => if (inverse) terms.final_bg else terms.fg_style,
        .@"cell-background" => if (inverse) terms.fg_style else terms.final_bg,
    } else terms.default_bg;

    return .{ .background = background, .foreground = foreground };
}

/// What a cell's text is drawn in.
const CellForegroundTerms = struct {
    style: terminal.Style,
    /// A colour a program set with OSC 5 for bold text, if any.
    override: ?terminal.color.RGB = null,
    /// `bold-color` from the config.
    configured: ?terminal.Style.BoldColor = null,
    /// The terminal's default foreground.
    default: terminal.color.RGB,
    palette: *const terminal.color.Palette,
};

/// Resolve a cell's text colour.
///
/// `Style.fg`'s `bold` option does two things at once, and they must be
/// kept apart here. For a bold cell with no colour of its own it supplies
/// the colour; and its mere presence, whichever variant, sends a bold cell
/// with a palette colour to that colour's bright variant (`bold-is-bright`).
/// The second is a user setting. So the configured value is passed through
/// untouched, and a colour a program set is applied afterwards, on its
/// own, and only where the cell has no colour of its own.
///
/// Routing a program's colour through the option instead would switch
/// `bold-is-bright` on for every coloured bold cell on the surface, for as
/// long as the program's colour stands, though nobody asked for it.
pub fn cellForeground(terms: CellForegroundTerms) terminal.color.RGB {
    // The pin's drawing, exactly: the configured option and nothing else.
    const fg = terms.style.fg(.{
        .default = terms.default,
        .palette = terms.palette,
        .bold = terms.configured,
    });

    const override = terms.override orelse return fg;
    if (!terms.style.flags.bold) return fg;

    // "No colour of its own" is the CELL's state, not whether the
    // resolved colour happens to equal the default: with `bold-color`
    // configured, a default cell resolves to that colour, which is not
    // the default, and the override used to be dropped here. The pin's
    // own rule is `Style.fg`'s: `.none` is no colour, an `.rgb` equal to
    // the default is treated as none, and a palette colour is the cell's
    // own.
    const own = switch (terms.style.fg_color.value()) {
        .none => false,
        .palette => true,
        .rgb => |rgb| !rgb.eql(terms.default),
    };
    if (own) return fg;

    return override;
}

/// Why a surface's GPU device will never be rebuilt again.
///
/// An enum rather than a string because one caller has to ask which
/// reason this is, not just print it: only a run of losses can plausibly
/// be a custom shader's doing.
pub const AbandonReason = enum {
    /// The device kept dying, faster than `RecoveryBudget` allows.
    lost_repeatedly,
    /// A replacement device could not be built, attempt after attempt.
    rebuild_failed,
    /// The backend has no way to hand the embedder a new swap chain, so
    /// there was never an attempt to make.
    unrecoverable_surface,

    /// Completes "giving up on this surface's GPU device: ...".
    pub fn text(self: AbandonReason) []const u8 {
        return switch (self) {
            .lost_repeatedly => "it has been lost too many times in a row",
            .rebuild_failed => "it could not be rebuilt",
            .unrecoverable_surface => "this surface has no way to be handed a new one",
        };
    }

    /// Whether a loaded custom shader is a plausible cause worth naming.
    ///
    /// Only for a run of losses: a shader with an unbounded loop hangs
    /// the GPU, gets the device removed, and hangs the rebuilt one the
    /// same way. The other two cannot be its doing -- a driver that will
    /// not create a device never ran the shader, and an unrecoverable
    /// surface is decided from the surface's mode before any GPU work.
    /// Blaming a shader there sends the user down a dead end.
    pub fn blamesShader(self: AbandonReason) bool {
        return switch (self) {
            .lost_repeatedly => true,
            .rebuild_failed, .unrecoverable_surface => false,
        };
    }
};

/// What is left of a surface's allowance for rebuilding a GPU device that
/// will not stay up.
///
/// Two different runaways to stop, which is why there are two counters.
/// A driver that refuses to give us a device fails every attempt, so
/// attempts are capped per loss. A device that comes back and dies again
/// -- the shape a custom shader that hangs the GPU produces -- succeeds
/// every attempt and is visible only in how little the rebuild bought, so
/// losses are capped by how long the rebuilt device survived. Without
/// both, a surface rebuilds forever for as long as the tab is open.
///
/// The second counter deliberately does not measure how often the device
/// dies. Hardware that drops out every half minute and recovers cleanly
/// is being helped by the rebuild, and giving up on it would turn a
/// terminal the user is working in into a dead one.
///
/// At file scope, and taking durations rather than reading a clock, so
/// the thresholds can be tested without a GPU or a real second passing.
pub const RecoveryBudget = struct {
    /// Rebuild attempts that have failed since the current loss.
    attempts: u8 = 0,

    /// Consecutive rebuilds that bought no useful uptime.
    losses: u8 = 0,

    /// Rebuild attempts one loss gets. With the doubling delay below,
    /// ten of them span about three minutes -- comfortably longer than a
    /// driver upgrade leaves the machine with no adapter to enumerate,
    /// which is the one thing that legitimately fails every attempt for a
    /// long time.
    const attempt_cap: u8 = 10;

    /// Rebuilds that bought nothing before we stop making them.
    const loss_cap: u8 = 3;

    /// How long a rebuilt device has to survive for the rebuild to have
    /// been worth making. Longer than this and the run resets.
    ///
    /// This is the whole judgement, so it is worth being precise about
    /// what is being stopped. A device that comes back and keeps working
    /// is being helped by the rebuild, however often it dies -- flaky
    /// hardware that drops out every half minute and recovers cleanly
    /// leaves the user working through brief flickers, and abandoning
    /// that surface would turn a working terminal into a dead one. What
    /// cannot be helped is a device that dies again immediately, every
    /// time, which is the shape a shader that hangs the GPU produces: the
    /// rebuilt device runs the same shader and hangs on its first frame.
    /// Ten seconds is far longer than that takes and far shorter than any
    /// interval a user would call working.
    const min_useful_uptime: std.Io.Duration = .fromSeconds(10);

    /// Seconds before the first retry. Later ones double.
    const first_retry_seconds: i64 = 1;

    /// How far the doubling goes: 1, 2, 4, 8, 16, then 32 for the rest.
    /// Capped so a device that comes back late is still picked up
    /// reasonably soon rather than after a quarter of an hour asleep.
    const max_retry_doublings: u6 = 5;

    /// Record a fresh device loss. `uptime` is how long the last rebuilt
    /// device survived, or null when no rebuild preceded this loss (the
    /// first one, and any loss after a rebuild that never landed).
    /// Returns false when rebuilding has stopped being worth it.
    pub fn recordLoss(self: *RecoveryBudget, uptime: ?std.Io.Duration) bool {
        self.attempts = 0;
        // `Duration.nanoseconds` is signed, and a negative uptime would
        // mean the clock ran backwards. `recovery_clock` is documented
        // monotonic so this cannot happen; if it ever did, counting it as
        // a wasted rebuild errs towards giving up, which is the safe
        // direction when the alternative is an unbounded rebuild loop.
        //
        // A null uptime is not counted as wasted. No rebuild has been
        // proved useless yet, so the run starts fresh.
        const wasted = if (uptime) |d|
            d.nanoseconds < min_useful_uptime.nanoseconds
        else
            false;
        self.losses = if (wasted) self.losses +| 1 else 1;
        return self.losses <= loss_cap;
    }

    /// Record a rebuild attempt that failed. Returns false when this loss
    /// has used up its attempts.
    pub fn attemptFailed(self: *RecoveryBudget) bool {
        self.attempts +|= 1;
        return self.attempts < attempt_cap;
    }

    /// How long to wait before the next attempt, given how many have
    /// already failed.
    ///
    /// Doubling rather than fixed because the thing most likely to fail
    /// every attempt is a driver install, which routinely leaves no
    /// adapter for tens of seconds. A flat one-second retry would spend
    /// the whole allowance inside the first ten of them and give up on a
    /// GPU that was about to come back.
    pub fn retryDelay(self: RecoveryBudget) std.Io.Duration {
        const failed = self.attempts -| 1;
        const doublings: u6 = @intCast(@min(failed, max_retry_doublings));
        return .fromSeconds(first_retry_seconds << doublings);
    }
};

test "RecoveryBudget: a first loss is always worth rebuilding" {
    var budget: RecoveryBudget = .{};
    try std.testing.expect(budget.recordLoss(null));
}

test "RecoveryBudget: rebuilds that buy nothing run out" {
    var budget: RecoveryBudget = .{};
    const wasted: std.Io.Duration = .fromSeconds(1);
    try std.testing.expect(budget.recordLoss(null));
    try std.testing.expect(budget.recordLoss(wasted));
    try std.testing.expect(budget.recordLoss(wasted));
    // The fourth is one past the cap. Three rebuilds that each died within
    // a second are not going to be followed by one that does not.
    try std.testing.expect(!budget.recordLoss(wasted));
}

test "RecoveryBudget: a device that keeps working is never abandoned" {
    // The case a loss-frequency rule gets wrong. Hardware that drops out
    // every half minute and recovers cleanly leaves the user working
    // through brief flickers; giving up would turn that into a dead pane.
    var budget: RecoveryBudget = .{};
    const working: std.Io.Duration = .fromSeconds(30);
    try std.testing.expect(budget.recordLoss(null));
    for (0..20) |_| {
        try std.testing.expect(budget.recordLoss(working));
    }
}

test "RecoveryBudget: one good rebuild clears a run of wasted ones" {
    var budget: RecoveryBudget = .{};
    const wasted: std.Io.Duration = .fromSeconds(1);
    const working: std.Io.Duration = .fromSeconds(30);
    try std.testing.expect(budget.recordLoss(null));
    try std.testing.expect(budget.recordLoss(wasted));
    try std.testing.expect(budget.recordLoss(wasted));
    // A rebuild that held up says the surface is recoverable after all,
    // and it gets its full allowance back rather than one last chance.
    try std.testing.expect(budget.recordLoss(working));
    try std.testing.expect(budget.recordLoss(wasted));
    try std.testing.expect(budget.recordLoss(wasted));
    try std.testing.expect(!budget.recordLoss(wasted));
}

test "RecoveryBudget: failed attempts run out inside one loss" {
    var budget: RecoveryBudget = .{};
    try std.testing.expect(budget.recordLoss(null));
    for (0..RecoveryBudget.attempt_cap - 1) |_| {
        try std.testing.expect(budget.attemptFailed());
    }
    try std.testing.expect(!budget.attemptFailed());
}

test "RecoveryBudget: a new loss restores the attempt allowance" {
    var budget: RecoveryBudget = .{};
    try std.testing.expect(budget.recordLoss(null));
    for (0..RecoveryBudget.attempt_cap - 1) |_| {
        try std.testing.expect(budget.attemptFailed());
    }
    try std.testing.expect(!budget.attemptFailed());

    // The rebuild eventually landed and the device died again. That is a
    // new problem and gets its own attempts, or a device that takes two
    // goes to rebuild would be abandoned on its second loss forever.
    try std.testing.expect(budget.recordLoss(.fromSeconds(1)));
    try std.testing.expect(budget.attemptFailed());
}

test "RecoveryBudget: the uptime boundary is exclusive" {
    // Surviving exactly `min_useful_uptime` counts as useful. Pinned
    // because the comparison is the whole rule, and an off-by-one here
    // shows up only as a surface abandoned slightly too eagerly.
    var budget: RecoveryBudget = .{};
    try std.testing.expect(budget.recordLoss(null));
    try std.testing.expect(budget.recordLoss(RecoveryBudget.min_useful_uptime));
    try std.testing.expectEqual(@as(u8, 1), budget.losses);

    var thrash: RecoveryBudget = .{};
    try std.testing.expect(thrash.recordLoss(null));
    try std.testing.expect(thrash.recordLoss(.{
        .nanoseconds = RecoveryBudget.min_useful_uptime.nanoseconds - 1,
    }));
    try std.testing.expectEqual(@as(u8, 2), thrash.losses);
}

test "RecoveryBudget: a backwards uptime counts as wasted" {
    // Cannot happen on a monotonic clock; pinned because the comment
    // claims a direction and this is the only thing that holds it to it.
    var budget: RecoveryBudget = .{};
    try std.testing.expect(budget.recordLoss(null));
    try std.testing.expect(budget.recordLoss(.{ .nanoseconds = -1 }));
    try std.testing.expectEqual(@as(u8, 2), budget.losses);
}

test "RecoveryBudget: a rebuild that never landed does not count against the run" {
    // Null uptime means no rebuild completed, so nothing has been proved
    // useless. The attempt cap is what bounds that case, not this counter.
    var budget: RecoveryBudget = .{};
    const wasted: std.Io.Duration = .fromSeconds(1);
    try std.testing.expect(budget.recordLoss(null));
    try std.testing.expect(budget.recordLoss(wasted));
    try std.testing.expect(budget.recordLoss(null));
    try std.testing.expectEqual(@as(u8, 1), budget.losses);
}

test "RecoveryBudget: the retry delay doubles and then holds" {
    var budget: RecoveryBudget = .{};
    try std.testing.expect(budget.recordLoss(null));

    // One second before the first retry, doubling to the cap, then flat.
    const want = [_]i64{ 1, 2, 4, 8, 16, 32, 32, 32, 32 };
    for (want) |seconds| {
        try std.testing.expect(budget.attemptFailed());
        try std.testing.expectEqual(
            std.Io.Duration.fromSeconds(seconds).nanoseconds,
            budget.retryDelay().nanoseconds,
        );
    }

    // The whole allowance has to outlast a driver install, which is the
    // one thing that legitimately fails every attempt for a long time.
    var total: i64 = 0;
    for (want) |seconds| total += seconds;
    try std.testing.expect(total > 120);
}

test "AbandonReason: only a run of losses blames a shader" {
    // A driver that will not create a device never ran the shader, and an
    // unrecoverable surface is decided before any GPU work, so naming a
    // shader there sends the user down a dead end.
    try std.testing.expect(AbandonReason.lost_repeatedly.blamesShader());
    try std.testing.expect(!AbandonReason.rebuild_failed.blamesShader());
    try std.testing.expect(!AbandonReason.unrecoverable_surface.blamesShader());
}

test "AbandonReason: every reason completes the log sentence" {
    for (std.enums.values(AbandonReason)) |reason| {
        try std.testing.expect(reason.text().len > 0);
    }
}

/// Backing store for the fake API and textures below. Release is tracked
/// per texture id so a second release of the same texture is observable
/// instead of being the silent GPU corruption it is in production.
const TestAtlasTextures = struct {
    fail_next: bool = false,
    next_id: usize = 0,
    released: [8]bool = @splat(false),
    double_release: bool = false,

    /// Makes the next `replaceRegion` behave the way DX12's does when a
    /// staging buffer cannot be allocated: it copies nothing and says
    /// nothing, leaving the record behind on the texture.
    drop_next_upload: bool = false,

    /// The last region handed to `replaceRegion`, and how many times it
    /// has been called at all.
    uploads: usize = 0,
    last_y: usize = 0,
    last_height: usize = 0,
};

/// Stands in for a backend `Texture`, modelling the two things
/// `syncAtlasTexture` needs from one: a size to compare the atlas
/// against, and an upload that can quietly drop what it was given.
const TestAtlasTexture = struct {
    store: *TestAtlasTextures,
    id: usize,
    width: usize,
    upload_dropped: bool = false,

    fn deinit(self: TestAtlasTexture) void {
        if (self.store.released[self.id]) {
            self.store.double_release = true;
            return;
        }
        self.store.released[self.id] = true;
    }

    fn replaceRegion(
        self: *TestAtlasTexture,
        x: usize,
        y: usize,
        width: usize,
        height: usize,
        data: []const u8,
    ) error{}!void {
        _ = x;
        _ = width;
        _ = data;
        self.store.uploads += 1;
        if (self.store.drop_next_upload) {
            self.store.drop_next_upload = false;
            self.upload_dropped = true;
            return;
        }
        self.store.last_y = y;
        self.store.last_height = height;
    }

    fn takeUploadDropped(self: *TestAtlasTexture) bool {
        defer self.upload_dropped = false;
        return self.upload_dropped;
    }
};

/// Stands in for a `GraphicsAPI`, with a const self like all three real
/// ones so the call in `replaceAtlasTexture` binds the same way.
const TestAtlasApi = struct {
    store: *TestAtlasTextures,

    fn initAtlasTexture(
        self: *const TestAtlasApi,
        atlas: *const font.Atlas,
    ) !TestAtlasTexture {
        if (self.store.fail_next) return error.TextureCreateFailed;
        defer self.store.next_id += 1;
        return .{
            .store = self.store,
            .id = self.store.next_id,
            .width = atlas.size,
        };
    }
};

/// A 4x4 grayscale atlas with real backing bytes, for the sync tests
/// below (the `replaceAtlasTexture` tests never touch the data).
fn testSyncAtlas(data: []u8, size: u32) font.Atlas {
    return .{ .data = data, .size = size, .format = .grayscale };
}

const test_atlas: font.Atlas = .{
    .data = undefined,
    .size = 1,
    .format = .grayscale,
};

test "replaceAtlasTexture: a failed grow keeps the texture it had" {
    // Regression: the grow path used to release the old texture before
    // asking for the new one. On the error path `texture.*` was left
    // holding the released value, so the next sync -- the very next frame,
    // since a failed grow does not advance the atlas modified counter --
    // released it a second time. On DX12 that double-releases the GPU
    // resource and hands the same SRV descriptor slots back twice.
    var store: TestAtlasTextures = .{};
    const api: TestAtlasApi = .{ .store = &store };
    var texture = try api.initAtlasTexture(&test_atlas);

    store.fail_next = true;
    try std.testing.expectError(
        error.TextureCreateFailed,
        replaceAtlasTexture(&api, &test_atlas, &texture),
    );

    // The texture we still hold must still own its resource: it is what
    // the renderer keeps drawing from until a later grow succeeds.
    try std.testing.expect(!store.released[texture.id]);

    // And tearing the frame state down now must be that texture's first
    // release, not its second.
    texture.deinit();
    try std.testing.expect(!store.double_release);
}

test "replaceAtlasTexture: a successful grow releases the old texture once" {
    var store: TestAtlasTextures = .{};
    const api: TestAtlasApi = .{ .store = &store };
    var texture = try api.initAtlasTexture(&test_atlas);
    const old_id = texture.id;

    try replaceAtlasTexture(&api, &test_atlas, &texture);

    try std.testing.expect(texture.id != old_id);
    try std.testing.expect(store.released[old_id]);
    try std.testing.expect(!store.released[texture.id]);
    try std.testing.expect(!store.double_release);
}

test "replaceAtlasTexture: repeated failed grows never double release" {
    // The failure is not one-shot: a device that cannot create the bigger
    // texture usually cannot create it on the next frame either, and the
    // renderer retries every frame for as long as that lasts.
    var store: TestAtlasTextures = .{};
    const api: TestAtlasApi = .{ .store = &store };
    var texture = try api.initAtlasTexture(&test_atlas);

    store.fail_next = true;
    for (0..5) |_| {
        try std.testing.expectError(
            error.TextureCreateFailed,
            replaceAtlasTexture(&api, &test_atlas, &texture),
        );
    }
    try std.testing.expect(!store.double_release);
    try std.testing.expect(!store.released[texture.id]);
}

test "syncAtlasTexture: a clean band upload ships only the band and reports synced" {
    var store: TestAtlasTextures = .{};
    const api: TestAtlasApi = .{ .store = &store };
    var data: [16]u8 = @splat(0);
    const atlas = testSyncAtlas(&data, 4);
    var texture = try api.initAtlasTexture(&atlas);

    try std.testing.expect(try syncAtlasTexture(&api, &atlas, &texture, .{
        .x = 0,
        .y = 1,
        .width = 4,
        .height = 2,
    }));
    try std.testing.expectEqual(@as(usize, 1), store.last_y);
    try std.testing.expectEqual(@as(usize, 2), store.last_height);
}

test "syncAtlasTexture: a dropped upload is not reported as synced" {
    // Regression: DX12's replaceRegion swallows staging-buffer failures to
    // keep a signature Metal can implement, so a sync that copied nothing
    // still returned cleanly. The caller advanced its upload counter over
    // rows the texture never received, and since only the region that goes
    // dirty afterwards is ever shipped, they stayed stale for the life of
    // that frame state.
    var store: TestAtlasTextures = .{};
    const api: TestAtlasApi = .{ .store = &store };
    var data: [16]u8 = @splat(0);
    const atlas = testSyncAtlas(&data, 4);
    var texture = try api.initAtlasTexture(&atlas);

    store.drop_next_upload = true;
    try std.testing.expect(!try syncAtlasTexture(&api, &atlas, &texture, .{
        .x = 0,
        .y = 1,
        .width = 4,
        .height = 2,
    }));
}

test "syncAtlasTexture: the sync after a dropped upload ships the band, not the whole atlas" {
    // `replaceRegion` drops an upload when a staging buffer cannot be
    // allocated. Answering that with the largest upload the atlas can
    // produce -- 256 MiB grayscale at the 16384 ceiling -- asks the
    // allocation that just failed to succeed at a hundred times the size,
    // and each failure sets the record again. The caller not advancing
    // its counter is what repairs the drop: the box it gets back next
    // time still covers the rows that went missing.
    var store: TestAtlasTextures = .{};
    const api: TestAtlasApi = .{ .store = &store };
    var data: [16]u8 = @splat(0);
    const atlas = testSyncAtlas(&data, 4);
    var texture = try api.initAtlasTexture(&atlas);

    store.drop_next_upload = true;
    _ = try syncAtlasTexture(&api, &atlas, &texture, .{
        .x = 0,
        .y = 0,
        .width = 4,
        .height = 1,
    });

    // What the caller comes back with, having left its counter alone.
    try std.testing.expect(try syncAtlasTexture(&api, &atlas, &texture, .{
        .x = 0,
        .y = 0,
        .width = 4,
        .height = 2,
    }));
    try std.testing.expectEqual(@as(usize, 0), store.last_y);
    try std.testing.expectEqual(@as(usize, 2), store.last_height);
}

test "syncAtlasTexture: a drop does not stick to the texture" {
    // The record is set by `replaceRegion` and never cleared there. A sync
    // that did not clear it before uploading would report every later
    // clean upload as dropped too, and the caller's counter would never
    // advance again.
    var store: TestAtlasTextures = .{};
    const api: TestAtlasApi = .{ .store = &store };
    var data: [16]u8 = @splat(0);
    const atlas = testSyncAtlas(&data, 4);
    var texture = try api.initAtlasTexture(&atlas);

    store.drop_next_upload = true;
    try std.testing.expect(!try syncAtlasTexture(&api, &atlas, &texture, .{
        .x = 0,
        .y = 0,
        .width = 4,
        .height = 1,
    }));

    try std.testing.expect(try syncAtlasTexture(&api, &atlas, &texture, .{
        .x = 0,
        .y = 0,
        .width = 4,
        .height = 1,
    }));
    try std.testing.expect(!texture.upload_dropped);
}

test "syncAtlasTexture: nothing dirty means no upload at all" {
    var store: TestAtlasTextures = .{};
    const api: TestAtlasApi = .{ .store = &store };
    var data: [16]u8 = @splat(0);
    const atlas = testSyncAtlas(&data, 4);
    var texture = try api.initAtlasTexture(&atlas);

    try std.testing.expect(try syncAtlasTexture(&api, &atlas, &texture, null));
    try std.testing.expectEqual(@as(usize, 0), store.uploads);
}

test "syncAtlasTexture: nothing dirty after a dropped upload is not synced" {
    // The early return for a null `dirty` used to answer "synced" without
    // looking at what the previous sync left on the texture, so a standing
    // drop record was taken, thrown away, and reported as success -- the
    // caller would then advance its counter over rows that never arrived.
    var store: TestAtlasTextures = .{};
    const api: TestAtlasApi = .{ .store = &store };
    var data: [16]u8 = @splat(0);
    const atlas = testSyncAtlas(&data, 4);
    var texture = try api.initAtlasTexture(&atlas);

    store.drop_next_upload = true;
    try std.testing.expect(!try syncAtlasTexture(&api, &atlas, &texture, .{
        .x = 0,
        .y = 0,
        .width = 4,
        .height = 1,
    }));

    // The record from that sync is still standing, and the atlas is now
    // offering nothing. The texture is still short those rows.
    try std.testing.expect(!try syncAtlasTexture(&api, &atlas, &texture, null));
    try std.testing.expectEqual(@as(usize, 1), store.uploads);
}

test "syncAtlasTexture: a grow ships the whole atlas into the new texture" {
    var store: TestAtlasTextures = .{};
    const api: TestAtlasApi = .{ .store = &store };
    var small: [4]u8 = @splat(0);
    const before = testSyncAtlas(&small, 2);
    var texture = try api.initAtlasTexture(&before);

    var data: [16]u8 = @splat(0);
    const after = testSyncAtlas(&data, 4);
    try std.testing.expect(try syncAtlasTexture(&api, &after, &texture, .{
        .x = 0,
        .y = 3,
        .width = 4,
        .height = 1,
    }));
    try std.testing.expectEqual(@as(usize, 4), texture.width);
    try std.testing.expectEqual(@as(usize, 0), store.last_y);
    try std.testing.expectEqual(@as(usize, 4), store.last_height);
}

test "syncAtlasTexture: a grow whose upload is dropped is not reported as synced" {
    var store: TestAtlasTextures = .{};
    const api: TestAtlasApi = .{ .store = &store };
    var small: [4]u8 = @splat(0);
    const before = testSyncAtlas(&small, 2);
    var texture = try api.initAtlasTexture(&before);

    var data: [16]u8 = @splat(0);
    const after = testSyncAtlas(&data, 4);
    store.drop_next_upload = true;
    try std.testing.expect(!try syncAtlasTexture(&api, &after, &texture, null));
}

const themed_bg = ThemedBackground.Owed{
    .rgb = .{ .r = 0x7A, .g = 0x10, .b = 0x10 },
    .opacity = 1.0,
};

const themed_bg_next = ThemedBackground.Owed{
    .rgb = .{ .r = 0x00, .g = 0x28, .b = 0x2C },
    .opacity = 1.0,
};

/// The default blur mode, named so the uniform tests do not have to know
/// which enum case it is on a platform that never reaches the glass
/// branches.
const no_blur: configpkg.Config.BackgroundBlur = .false;

test "ThemedBackground: a renamed background is a rename" {
    try std.testing.expect(ThemedBackground.renamed(
        themed_bg_next.rgb,
        themed_bg_next.opacity,
        themed_bg.rgb,
        themed_bg.opacity,
    ));
}

test "ThemedBackground: an identical background is not a rename" {
    try std.testing.expect(!ThemedBackground.renamed(
        themed_bg.rgb,
        themed_bg.opacity,
        themed_bg.rgb,
        themed_bg.opacity,
    ));
}

test "ThemedBackground: opacity alone is a rename" {
    // Half the pane pixel is the alpha, so a reload that only moves
    // background-opacity still has to reach the screen.
    try std.testing.expect(ThemedBackground.renamed(
        themed_bg_next.rgb,
        themed_bg_next.opacity,
        themed_bg_next.rgb,
        0.5,
    ));
}

test "ThemedBackground: the uniform scales opacity to the alpha byte" {
    try std.testing.expectEqual(
        [4]u8{ 0x7A, 0x10, 0x10, 255 },
        themed_bg.uniform(no_blur),
    );
    try std.testing.expectEqual(
        [4]u8{ 0x7A, 0x10, 0x10, 128 },
        (ThemedBackground.Owed{ .rgb = themed_bg.rgb, .opacity = 0.5 }).uniform(no_blur),
    );
    try std.testing.expectEqual(
        [4]u8{ 0x7A, 0x10, 0x10, 0 },
        (ThemedBackground.Owed{ .rgb = themed_bg.rgb, .opacity = 0.0 }).uniform(no_blur),
    );
}

test "ThemedBackground: an ordinary frame does not erase the record" {
    // Between the config swap and the frame that carries it, other frames
    // are drawn -- a cursor blink is enough. If those cleared the record,
    // a seam reading after them would report "nothing presented" for a
    // theme that had already landed.
    var themed: ThemedBackground = .{};
    _ = themed.owe(themed_bg.rgb, themed_bg.opacity, no_blur);
    themed.framePresented();

    for (0..5) |_| themed.framePresented();

    // Asserted through the optional on purpose: with the record erased this
    // is a clean expectation failure naming the row, not a panic on the
    // unwrap that would take the rest of the suite down with it.
    const read = themed.arrival().presented;
    try std.testing.expect(read != null);
    try std.testing.expectEqual(themed_bg.rgb, read.?.rgb);
}

test "ThemedBackground: a fresh renderer owes nothing" {
    // The scope guard's first row. No config change, no debt, and so no
    // term in `needs_redraw` that a frame is paying for.
    var themed: ThemedBackground = .{};
    try std.testing.expect(!themed.frameOwed());
    try std.testing.expectEqual(false, themed.arrival().owed);
}

test "ThemedBackground: a config change owes a frame until one presents" {
    var themed: ThemedBackground = .{};
    // The uniform the swap writes straight into the renderer. This is the
    // pane pixel for every frame drawn before `updateFrame` gets far
    // enough to overwrite it from the terminal, which is what makes it
    // the seam's answer for a surface whose frame is skipped.
    try std.testing.expectEqual(
        [4]u8{ 0x7A, 0x10, 0x10, 255 },
        themed.owe(themed_bg.rgb, themed_bg.opacity, no_blur),
    );

    try std.testing.expect(themed.frameOwed());
    try std.testing.expectEqual(true, themed.arrival().owed);

    // The arrival readout names the config that arrived and admits that
    // nothing has presented it yet. That disagreement is what the seam
    // reads; before the fix there was no `presented` half at all.
    const mid = themed.arrival();
    try std.testing.expect(mid.owed);
    try std.testing.expectEqual(null, mid.presented);
    try std.testing.expectEqual(themed_bg.rgb, mid.configured.?.rgb);

    themed.framePresented();
    try std.testing.expect(!themed.frameOwed());
}

test "ThemedBackground: a presented frame records what reached the screen" {
    var themed: ThemedBackground = .{};
    _ = themed.owe(themed_bg.rgb, themed_bg.opacity, no_blur);
    themed.framePresented();

    const after = themed.arrival();
    try std.testing.expect(!after.owed);
    try std.testing.expectEqual(themed_bg.rgb, after.presented.?.rgb);
    try std.testing.expectEqual(themed_bg.rgb, after.configured.?.rgb);
}

test "ThemedBackground: a second theme before the first presents keeps the newer debt" {
    // The swap chain is still holding the first frame, so what is owed is
    // the newest background: recording the older one would discharge the
    // debt onto a value nobody asked for.
    var themed: ThemedBackground = .{};
    _ = themed.owe(themed_bg_next.rgb, themed_bg_next.opacity, no_blur);
    _ = themed.owe(themed_bg.rgb, themed_bg.opacity, no_blur);
    themed.framePresented();

    try std.testing.expectEqual(themed_bg.rgb, themed.arrival().presented.?.rgb);
}

test "ThemedBackground: a debt survives a frame that drew nothing" {
    // The whole shape of the fix. Whatever the render thread's state was
    // when the theme arrived, the debt is a field the swap owns and no
    // skipped frame touches, so the next frame that does draw owes the
    // background -- dormant, mid synchronized output, no-work, zero-sized
    // and unrealized are all just "this frame did not happen".
    var themed: ThemedBackground = .{};
    const uniform = themed.owe(themed_bg.rgb, themed_bg.opacity, no_blur);

    // Each of these names one skipped-frame state -- dormant, mid
    // synchronized output, the no-work fast path, a zero-sized surface, an
    // unrealized display. They are all the same assertion: the debt is a
    // field the config swap owns, so a frame that did not happen cannot
    // have touched it, and the next frame that does draw still owes the
    // background, still with the themed value in the uniform.
    const skipped_states = [_][]const u8{
        "dormant: updateFrame bailed before the bg_color write",
        "synchronized output: updateFrame returned from inside the critical section",
        "no work: drawFrameLocked took the no-work fast path",
        "zero-sized: drawFrameLocked returned before the swap chain",
        "unrealized: drawFrameLocked returned before drawing",
    };
    try std.testing.expectEqual(@as(usize, 5), skipped_states.len);
    for (skipped_states) |_| {
        try std.testing.expect(themed.frameOwed());
        try std.testing.expect(needsRedraw(.{ .themed_background_owed = true }));
        try std.testing.expectEqual(themed_bg.rgb, themed.arrival().configured.?.rgb);
    }
    // The pixel the next frame paints is the themed one, which is the
    // other half of the row: a forced frame carrying the old background
    // would still be the defect this is fixing.
    try std.testing.expectEqual([4]u8{ 0x7A, 0x10, 0x10, 255 }, uniform);
}

test "ThemedBackground: an idle surface pays nothing after the frame lands" {
    // The scope guard's second row: the unconditional path costs one frame
    // per theme change and nothing after. Without this, the fix would
    // redraw every surface forever.
    var themed: ThemedBackground = .{};
    _ = themed.owe(themed_bg.rgb, themed_bg.opacity, no_blur);
    themed.framePresented();

    for (0..10) |_| {
        try std.testing.expect(!themed.frameOwed());
    }
}

// ---- The surface-state x theme-change matrix, happy rows first. ----
//
// Each row states the render-thread state a theme change lands in and
// what the config swap owes the screen from it. `needsRedraw` is the
// decision the fix turns on, so a row that asserts "a frame is owed" is a
// row that was red before the fix: without the themed term this answers
// false for every one of them and the pane sits in the old theme.
//
// The custom-shader row is here rather than UNTESTABLE: whether the
// background reaches the screen through `back_texture` and the
// post-process chain instead of straight to `frame.target` is decided at
// `customShaderUsable`, *after* this decision, and both paths carry the
// same `uniforms.bg_color` because the uniform is synced into the frame
// before the render pass either way. So the row is answerable here, and
// what is not answerable without a GPU is the pixels themselves.

test "ThemedBackground matrix: a theme change draws the frame on every surface state" {
    const states = [_]struct {
        name: []const u8,
        // Whether the surface was drawing frames normally when the config
        // swap arrived. `false` is exactly the red-before case: the swap
        // is the only thing that asks for a frame.
        quiescent: bool,
    }{
        .{ .name = "awake, cells rebuilt by the swap", .quiescent = false },
        .{ .name = "dormant (updateFrame bailed at the backstop)", .quiescent = true },
        .{ .name = "mid synchronized output", .quiescent = true },
        .{ .name = "no work (the no-work fast path)", .quiescent = true },
        .{ .name = "zero-sized surface", .quiescent = true },
        .{ .name = "unrealized display", .quiescent = true },
    };

    for (states) |state| {
        // The swap arms the debt...
        var themed: ThemedBackground = .{};
        _ = themed.owe(themed_bg.rgb, themed_bg.opacity, no_blur);

        // ...and the frame that carries it is not skippable, whatever the
        // surface was doing, because no other term in the decision is true.
        try std.testing.expect(needsRedraw(.{
            .size_changed = false,
            .swap_chain_rebuilt = false,
            .swap_chain_resize_pending = false,
            .cells_rebuilt = !state.quiescent,
            .animation = false,
            .themed_background_owed = themed.frameOwed(),
            .sync = false,
        }));
    }
}

test "ThemedBackground matrix: a quiescent surface owes the frame alone" {
    // The row that is red today and green after: no work, no resize, no
    // animation, no forced sync, and a background that was renamed. Before
    // the fix this is the case that left the pane in its old theme.
    try std.testing.expect(needsRedraw(.{
        .themed_background_owed = true,
    }));
}

test "ThemedBackground matrix: a usable custom shader still draws" {
    // The custom-shader cell. `customShaderUsable` picks the target
    // later, and it cannot suppress a frame this decision already owes.
    const usable = customShaderUsable(true, true, 2);
    try std.testing.expect(usable);
    try std.testing.expect(needsRedraw(.{ .themed_background_owed = true }));

    // And the fall-back paths a shader can take do not change it either.
    try std.testing.expect(!customShaderUsable(true, false, 2));
    try std.testing.expect(!customShaderUsable(false, true, 2));
    try std.testing.expect(!customShaderUsable(true, true, 0));
    try std.testing.expect(needsRedraw(.{ .themed_background_owed = true }));
}

test "ThemedBackground matrix: nothing changed means no frame" {
    // The scope guard's hard row. This has to stay false or the fix would
    // repaint every idle surface forever, which is the failure mode the
    // brief's guard is written against.
    try std.testing.expect(!needsRedraw(.{}));
}

test "ThemedBackground matrix: a discharged debt stops asking for frames" {
    // ...and this is the same claim one theme change later, which is what
    // makes the guard hold over the surface's life rather than for one
    // frame.
    var themed: ThemedBackground = .{};
    _ = themed.owe(themed_bg.rgb, themed_bg.opacity, no_blur);
    themed.framePresented();

    for (0..10) |_| {
        try std.testing.expect(!needsRedraw(.{
            .themed_background_owed = themed.frameOwed(),
        }));
    }
}

test "ThemedBackground matrix: the other terms still redraw on their own" {
    // The fix must not have displaced any existing reason to draw.
    try std.testing.expect(needsRedraw(.{ .size_changed = true }));
    try std.testing.expect(needsRedraw(.{ .swap_chain_rebuilt = true }));
    try std.testing.expect(needsRedraw(.{ .swap_chain_resize_pending = true }));
    try std.testing.expect(needsRedraw(.{ .cells_rebuilt = true }));
    try std.testing.expect(needsRedraw(.{ .images_rebuilt = true }));
    try std.testing.expect(needsRedraw(.{ .animation = true }));
    try std.testing.expect(needsRedraw(.{ .sync = true }));
}

test "customShaderUsable: no custom shader state means no custom shader path" {
    try std.testing.expect(!customShaderUsable(false, true, 1));
}

test "customShaderUsable: empty post_pipelines must not take the path" {
    // Regression: an empty pipeline list used to pass validation
    // vacuously (the validity loop had nothing to reject), the frame was
    // retargeted to the offscreen texture, and the blit loop that would
    // have copied it back never ran -- presenting an unwritten surface.
    try std.testing.expect(!customShaderUsable(true, true, 0));
}

test "customShaderUsable: invalid resources fall back even with pipelines" {
    try std.testing.expect(!customShaderUsable(true, false, 1));
}

test "customShaderUsable: valid state, resources and pipelines uses the path" {
    try std.testing.expect(customShaderUsable(true, true, 1));
    try std.testing.expect(customShaderUsable(true, true, 3));
}

test "customShaderUsable: empty pipelines lose to every other input" {
    // The empty-list guard must not be reachable-around: no combination
    // of the other two inputs may re-enable the path when there is
    // nothing to blit the offscreen texture back with.
    for ([_]bool{ true, false }) |has_state| {
        for ([_]bool{ true, false }) |resources_valid| {
            try std.testing.expect(!customShaderUsable(has_state, resources_valid, 0));
        }
    }
}

test "selection colours: unconfigured, the selection background is the foreground" {
    // The terminal's own rule when nothing is set: a selected cell is
    // drawn with the foreground behind it and the background in front,
    // which is an inversion. These two are what OSC 17 and 19 report for
    // an unconfigured selection, so the drawing and the reply are one
    // value.
    const fg = solid(0x0d, 0x0e, 0x0f);
    const bg = solid(0x0a, 0x0b, 0x0c);
    const c = selectionColors(.{
        .fg_style = fg,
        .bg_style = bg,
        .final_bg = bg,
        .default_fg = fg,
        .default_bg = bg,
    });
    try std.testing.expectEqual(fg, c.background);
    try std.testing.expectEqual(bg, c.foreground);

    // And not the other way round, which would report the background as
    // the selection background.
    try std.testing.expect(c.background != c.foreground);
}

test "selection colours: a configured colour wins over the fallback" {
    const fg = solid(0x0d, 0x0e, 0x0f);
    const bg = solid(0x0a, 0x0b, 0x0c);
    const sel_bg = solid(0xcf, 0xe0, 0xf5);
    const sel_fg = solid(0x14, 0x18, 0x28);
    const c = selectionColors(.{
        .configured_background = .{ .color = toConfigColor(sel_bg) },
        .configured_foreground = .{ .color = toConfigColor(sel_fg) },
        .fg_style = fg,
        .bg_style = bg,
        .final_bg = bg,
        .default_fg = fg,
        .default_bg = bg,
    });
    try std.testing.expectEqual(sel_bg, c.background);
    try std.testing.expectEqual(sel_fg, c.foreground);
}

test "selection colours: a colour a program set wins over the configuration" {
    // OSC 17 / OSC 19 are the program's, over whatever the user set.
    const fg = solid(0x0d, 0x0e, 0x0f);
    const bg = solid(0x0a, 0x0b, 0x0c);
    const set_bg = solid(0x11, 0x22, 0x33);
    const set_fg = solid(0x44, 0x55, 0x66);
    const c = selectionColors(.{
        .override_background = set_bg,
        .override_foreground = set_fg,
        .configured_background = .{ .color = toConfigColor(solid(0xcf, 0xe0, 0xf5)) },
        .configured_foreground = .{ .color = toConfigColor(solid(0x14, 0x18, 0x28)) },
        .fg_style = fg,
        .bg_style = bg,
        .final_bg = bg,
        .default_fg = fg,
        .default_bg = bg,
    });
    try std.testing.expectEqual(set_bg, c.background);
    try std.testing.expectEqual(set_fg, c.foreground);
}

test "selection colours: a cell-background selection is the cell's own, not the fallback" {
    // A per-cell configuration reads the cell's colours, and follows the
    // inverse flag: the background of an inverse cell is its foreground.
    const fg = solid(0x0d, 0x0e, 0x0f);
    const bg = solid(0x0a, 0x0b, 0x0c);
    const plain = selectionColors(.{
        .configured_background = .@"cell-background",
        .fg_style = fg,
        .bg_style = bg,
        .final_bg = bg,
        .default_fg = fg,
        .default_bg = bg,
    });
    try std.testing.expectEqual(bg, plain.background);

    const inverse = selectionColors(.{
        .configured_background = .@"cell-background",
        .inverse = true,
        .fg_style = fg,
        .bg_style = bg,
        .final_bg = bg,
        .default_fg = fg,
        .default_bg = bg,
    });
    try std.testing.expectEqual(fg, inverse.background);
}

test "selection colours: a cell with no background of its own keeps the default" {
    // `Style.bg` is optional: a cell with no background is drawn on the
    // terminal's. A selection that reads the cell's background then has
    // nothing to read, and must not unwrap a null.
    const fg = solid(0x0d, 0x0e, 0x0f);
    const bg = solid(0x0a, 0x0b, 0x0c);
    const c = selectionColors(.{
        .configured_background = .@"cell-background",
        .bg_style = null,
        .fg_style = fg,
        .final_bg = bg,
        .default_fg = fg,
        .default_bg = bg,
    });
    try std.testing.expectEqual(@as(?terminal.color.RGB, null), c.background);
}

test "selection colours: cell-foreground on the background side follows the inverse flag" {
    // `selection-invert-fg-bg` sets exactly this: selection-background =
    // cell-foreground, selection-foreground = cell-background. On a plain
    // cell the background is the cell's foreground; on an inverse cell it
    // is the cell's background.
    const fg = solid(0x0d, 0x0e, 0x0f);
    const bg = solid(0x0a, 0x0b, 0x0c);
    const plain = selectionColors(.{
        .configured_background = .@"cell-foreground",
        .fg_style = fg,
        .bg_style = bg,
        .final_bg = bg,
        .default_fg = fg,
        .default_bg = bg,
    });
    try std.testing.expectEqual(@as(?terminal.color.RGB, fg), plain.background);

    const inverse = selectionColors(.{
        .configured_background = .@"cell-foreground",
        .inverse = true,
        .fg_style = fg,
        .bg_style = bg,
        .final_bg = bg,
        .default_fg = fg,
        .default_bg = bg,
    });
    try std.testing.expectEqual(@as(?terminal.color.RGB, bg), inverse.background);
}

test "selection colours: per-cell on the foreground side reads final_bg, not bg_style" {
    // The foreground side is the only place `final_bg` is read. On a plain
    // cell, cell-background is the cell's background; on an inverse cell
    // it is the cell's foreground. A cell with no background of its own
    // falls to the terminal's, which is `final_bg`.
    const fg = solid(0x0d, 0x0e, 0x0f);
    const bg = solid(0x0a, 0x0b, 0x0c);
    const plain = selectionColors(.{
        .configured_foreground = .@"cell-background",
        .fg_style = fg,
        .bg_style = bg,
        .final_bg = bg,
        .default_fg = fg,
        .default_bg = bg,
    });
    try std.testing.expectEqual(bg, plain.foreground);

    const inverse = selectionColors(.{
        .configured_foreground = .@"cell-background",
        .inverse = true,
        .fg_style = fg,
        .bg_style = bg,
        .final_bg = bg,
        .default_fg = fg,
        .default_bg = bg,
    });
    try std.testing.expectEqual(fg, inverse.foreground);

    const no_bg = selectionColors(.{
        .configured_foreground = .@"cell-background",
        .fg_style = fg,
        .bg_style = null,
        .final_bg = bg,
        .default_fg = fg,
        .default_bg = bg,
    });
    try std.testing.expectEqual(bg, no_bg.foreground);
}

test "selection colours: cell-foreground on the foreground side follows the inverse flag" {
    const fg = solid(0x0d, 0x0e, 0x0f);
    const bg = solid(0x0a, 0x0b, 0x0c);
    const plain = selectionColors(.{
        .configured_foreground = .@"cell-foreground",
        .fg_style = fg,
        .bg_style = bg,
        .final_bg = bg,
        .default_fg = fg,
        .default_bg = bg,
    });
    try std.testing.expectEqual(fg, plain.foreground);

    // Inverse: the foreground of the drawn cell is its own background.
    const inverse = selectionColors(.{
        .configured_foreground = .@"cell-foreground",
        .inverse = true,
        .fg_style = fg,
        .bg_style = bg,
        .final_bg = bg,
        .default_fg = fg,
        .default_bg = bg,
    });
    try std.testing.expectEqual(bg, inverse.foreground);
}

test "selection colours: one override alone leaves the other side to the configuration" {
    // A program can send OSC 17 without OSC 19. The side it did not set
    // must still read the configuration, not the override.
    const fg = solid(0x0d, 0x0e, 0x0f);
    const bg = solid(0x0a, 0x0b, 0x0c);
    const set_bg = solid(0x11, 0x22, 0x33);
    const sel_fg = solid(0x44, 0x55, 0x66);
    const c = selectionColors(.{
        .override_background = set_bg,
        .configured_foreground = .{ .color = toConfigColor(sel_fg) },
        .fg_style = fg,
        .bg_style = bg,
        .final_bg = bg,
        .default_fg = fg,
        .default_bg = bg,
    });
    try std.testing.expectEqual(@as(?terminal.color.RGB, set_bg), c.background);
    try std.testing.expectEqual(sel_fg, c.foreground);
}

test "selection colours: an override beats a configured cell-* value too" {
    // The override is the program's, and it wins over every configured
    // variant, not only over a configured colour.
    const fg = solid(0x0d, 0x0e, 0x0f);
    const bg = solid(0x0a, 0x0b, 0x0c);
    const set_bg = solid(0x11, 0x22, 0x33);
    const c = selectionColors(.{
        .override_background = set_bg,
        .configured_background = .@"cell-foreground",
        .fg_style = fg,
        .bg_style = bg,
        .final_bg = bg,
        .default_fg = fg,
        .default_bg = bg,
    });
    try std.testing.expectEqual(@as(?terminal.color.RGB, set_bg), c.background);
}

test "selection colours: unconfigured with an inverse cell does not follow the flag" {
    // The fallback is the terminal's foreground and background, not the
    // cell's: a selected inverse cell with nothing configured is still
    // foreground-on-background. Following the inverse flag here would
    // report a colour the terminal does not use for the role.
    const fg = solid(0x0d, 0x0e, 0x0f);
    const bg = solid(0x0a, 0x0b, 0x0c);
    const c = selectionColors(.{
        .inverse = true,
        .fg_style = bg,
        .bg_style = fg,
        .final_bg = fg,
        .default_fg = fg,
        .default_bg = bg,
    });
    try std.testing.expectEqual(@as(?terminal.color.RGB, fg), c.background);
    try std.testing.expectEqual(bg, c.foreground);
}

test "bold colour: a colour a program set leaves a coloured bold cell its own" {
    // `SGR 1;31`: bold, and red. A program's OSC 5 colour replaces the
    // foreground only where the cell has none of its own. It must not turn
    // a red cell bright red, which is `bold-is-bright`, a different setting
    // that neither the user nor the program asked for.
    const palette = terminal.color.default;
    const override = solid(0x11, 0x22, 0x33);
    const style: terminal.Style = .{ .fg_color = .palette(1), .flags = .{ .bold = true } };
    const c = cellForeground(.{
        .style = style,
        .override = override,
        .configured = null,
        .default = solid(0x0d, 0x0e, 0x0f),
        .palette = &palette,
    });
    try std.testing.expectEqual(palette[1], c);
    try std.testing.expect(!c.eql(palette[9]));
}

test "bold colour: a colour a program set colours a bold cell with no colour of its own" {
    const palette = terminal.color.default;
    const override = solid(0x11, 0x22, 0x33);
    const plain_fg = solid(0x0d, 0x0e, 0x0f);
    const style: terminal.Style = .{ .flags = .{ .bold = true } };
    const c = cellForeground(.{
        .style = style,
        .override = override,
        .configured = null,
        .default = plain_fg,
        .palette = &palette,
    });
    try std.testing.expectEqual(override, c);
}

test "bold colour: a bold cell with no colour of its own keeps the foreground when nothing is set" {
    // The shipped configuration: no `bold-color`, no program set. The pin's
    // drawing, unchanged.
    const palette = terminal.color.default;
    const plain_fg = solid(0x0d, 0x0e, 0x0f);
    const style: terminal.Style = .{ .flags = .{ .bold = true } };
    const c = cellForeground(.{
        .style = style,
        .override = null,
        .configured = null,
        .default = plain_fg,
        .palette = &palette,
    });
    try std.testing.expectEqual(plain_fg, c);
}

test "bold colour: a colour a program set does not touch a cell that is not bold" {
    const palette = terminal.color.default;
    const plain_fg = solid(0x0d, 0x0e, 0x0f);
    const style: terminal.Style = .{};
    const c = cellForeground(.{
        .style = style,
        .override = solid(0x11, 0x22, 0x33),
        .configured = null,
        .default = plain_fg,
        .palette = &palette,
    });
    try std.testing.expectEqual(plain_fg, c);
}

test "bold colour: a configured bold colour does not swallow a program's set" {
    // With `bold-color = #cc6666`, a bold cell with no colour of its own
    // resolves to the configured colour. The reply still reports the
    // program's OSC 5;0 set (`colors.bold.get()` is the override), and the
    // drawing must agree: "no colour of its own" is the CELL's state, not
    // whether the resolved colour happens to equal the default. Drawing it
    // with the configured colour here would contradict the reply.
    const palette = terminal.color.default;
    const override = solid(0x11, 0x22, 0x33);
    const configured = solid(0xcc, 0x66, 0x66);
    const style: terminal.Style = .{ .flags = .{ .bold = true } };
    const c = cellForeground(.{
        .style = style,
        .override = override,
        .configured = .{ .color = configured },
        .default = solid(0x0d, 0x0e, 0x0f),
        .palette = &palette,
    });
    try std.testing.expectEqual(override, c);

    // A cell with a palette colour does NOT take the override, and the
    // pin's `Style.fg` sends it to its bright variant whenever a bold
    // colour is configured at all (bold-is-bright, a user setting). So
    // the override is for default-coloured cells only.
    const coloured: terminal.Style = .{ .fg_color = .palette(1), .flags = .{ .bold = true } };
    try std.testing.expectEqual(palette[9], cellForeground(.{
        .style = coloured,
        .override = override,
        .configured = .{ .color = configured },
        .default = solid(0x0d, 0x0e, 0x0f),
        .palette = &palette,
    }));
}

fn solid(r: u8, g: u8, b: u8) terminal.color.RGB {
    return .{ .r = r, .g = g, .b = b };
}

/// Whether a cell's foreground elements (decorations and glyphs) are hidden
/// this frame: the invisible attribute always, and the blink attribute while
/// the text blink phase is off. Background cells are drawn separately.
pub fn foregroundHidden(style: terminal.Style, text_blink_visible: bool) bool {
    return style.flags.invisible or (style.flags.blink and !text_blink_visible);
}

fn toConfigColor(c: terminal.color.RGB) configpkg.Config.Color {
    return .{ .r = c.r, .g = c.g, .b = c.b };
}

test "text blink hides foreground only while the phase is off" {
    const visible: terminal.Style = .{};
    try std.testing.expect(!foregroundHidden(visible, false));

    const blink: terminal.Style = .{ .flags = .{ .blink = true } };
    try std.testing.expect(!foregroundHidden(blink, true));
    try std.testing.expect(foregroundHidden(blink, false));

    const invisible: terminal.Style = .{ .flags = .{ .invisible = true } };
    try std.testing.expect(foregroundHidden(invisible, true));
    try std.testing.expect(foregroundHidden(invisible, false));
}

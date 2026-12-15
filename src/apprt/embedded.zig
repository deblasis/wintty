//! Application runtime for the embedded version of Ghostty. The embedded
//! version is when Ghostty is embedded within a parent host application,
//! rather than owning the application lifecycle itself. This is used for
//! example for the macOS build of Ghostty so that we can use a native
//! Swift+XCode-based application.

const std = @import("std");
const builtin = @import("builtin");
const assert = @import("../quirks.zig").inlineAssert;
const Allocator = std.mem.Allocator;
const objc = @import("objc");
const apprt = @import("../apprt.zig");
const crash = @import("../crash/main.zig");
const font = @import("../font/main.zig");
const global = @import("../global.zig");
const input = @import("../input.zig");
const imgui_keys = @import("imgui_keys.zig");
const internal_os = @import("../os/main.zig");
const renderer = @import("../renderer.zig");
const terminal = @import("../terminal/main.zig");
const termio = @import("../termio.zig");
const CoreApp = @import("../App.zig");
const CoreInspector = @import("../inspector/main.zig").Inspector;
const CoreSurface = @import("../Surface.zig");

/// DirectX12 imgui backend for the inspector (Windows only). On other
/// platforms this is an empty namespace so the Inspector still compiles.
const dx12_imgui = if (builtin.target.os.tag == .windows)
    @import("../renderer/directx12/imgui.zig")
else
    struct {};
const dx12_inspector_surface = if (builtin.target.os.tag == .windows)
    @import("../renderer/directx12/inspector_surface.zig")
else
    struct {};
const configpkg = @import("../config.zig");
const Config = configpkg.Config;
const String = @import("../main_c.zig").String;

const log = std.log.scoped(.embedded_window);

pub const resourcesDir = internal_os.resourcesDir;

pub const App = struct {
    /// Because we only expect the embedding API to be used in embedded
    /// environments, the options are extern so that we can expose it
    /// directly to a C callconv and not pay for any translation costs.
    ///
    /// C type: ghostty_runtime_config_s
    pub const Options = extern struct {
        /// These are just aliases to make the function signatures below
        /// more obvious what values will be sent.
        const AppUD = ?*anyopaque;
        const SurfaceUD = ?*anyopaque;

        /// Userdata that is passed to all the callbacks.
        userdata: AppUD = null,

        /// True if the selection clipboard is supported.
        supports_selection_clipboard: bool = false,

        /// Callback called to wakeup the event loop. This should trigger
        /// a full tick of the app loop.
        wakeup: *const fn (AppUD) callconv(.c) void,

        /// Callback called to handle an action.
        action: *const fn (*App, apprt.Target.C, apprt.Action.C) callconv(.c) bool,

        /// Read the clipboard value. The result only reports facts about
        /// the clipboard: whether the request was started (in which case
        /// complete_clipboard_request or deny_clipboard_request must
        /// eventually be called with the given state pointer), whether the
        /// clipboard has no servable contents, or whether the clipboard
        /// can't be read at all. How each non-started state is answered is
        /// up to the core.
        ///
        /// The MIME types are exactly the representations the caller wants
        /// served; the embedder should read only those. Text-like types
        /// are always requested as the canonical "text/plain". The final
        /// bool asks for the listing of all MIME types available on the
        /// clipboard to be delivered with the completion.
        read_clipboard: *const fn (
            SurfaceUD,
            c_int,
            *apprt.ClipboardRequest,
            [*]const [*:0]const u8,
            usize,
            bool,
        ) callconv(.c) apprt.ClipboardReadResult,

        /// This may be called after a read clipboard call to request
        /// confirmation that the clipboard value is safe to read. The
        /// embedder must call complete_clipboard_request (usually with
        /// the confirmation's contents, which are only borrowed for
        /// this call) or deny_clipboard_request with the given request.
        confirm_read_clipboard: *const fn (
            SurfaceUD,
            *const CAPI.ClipboardConfirm,
            *apprt.ClipboardRequest,
            apprt.ClipboardRequestType,
        ) callconv(.c) void,

        /// Write the clipboard value.
        write_clipboard: *const fn (
            SurfaceUD,
            c_int,
            [*]const CAPI.ClipboardContent,
            usize,
            bool,
        ) callconv(.c) void,

        /// Close the current surface given by this function.
        close_surface: ?*const fn (SurfaceUD, bool) callconv(.c) void = null,
    };

    /// This is the key event sent for ghostty_surface_key and
    /// ghostty_app_key.
    pub const KeyEvent = struct {
        action: input.Action,
        mods: input.Mods,
        consumed_mods: input.Mods,
        keycode: u32,
        text: ?[:0]const u8,
        unshifted_codepoint: u32,
        composing: bool,

        /// Convert a libghostty key event into a core key event.
        fn core(self: KeyEvent) ?input.KeyEvent {
            const text: []const u8 = if (self.text) |v| v else "";
            const unshifted_codepoint: u21 = std.math.cast(
                u21,
                self.unshifted_codepoint,
            ) orelse 0;

            // We want to get the physical unmapped key to process keybinds.
            const physical_key = keycode: for (input.keycodes.entries) |entry| {
                if (entry.native == self.keycode) break :keycode entry.key;
            } else .unidentified;

            // Build our final key event
            return .{
                .action = self.action,
                .key = physical_key,
                .mods = self.mods,
                .consumed_mods = self.consumed_mods,
                .composing = self.composing,
                .utf8 = text,
                .unshifted_codepoint = unshifted_codepoint,
            };
        }
    };

    core_app: *CoreApp,
    opts: Options,

    /// The keyboard layout keymap. This is lazily initialized on first
    /// use because creating it requires talking to the text input
    /// system (TIS on macOS), and the first such call in a process is
    /// slow (multiple milliseconds). It is only needed once keyboard
    /// events start flowing, at which point the system is warm.
    keymap: ?input.Keymap,

    /// The configuration for the app. This is owned by this structure.
    config: Config,

    pub fn init(
        self: *App,
        core_app: *CoreApp,
        config: *const Config,
        opts: Options,
    ) !void {
        // We have to clone the config.
        const alloc = core_app.alloc;
        var config_clone = try config.clone(alloc);
        errdefer config_clone.deinit();

        self.* = .{
            .core_app = core_app,
            .config = config_clone,
            .opts = opts,
            .keymap = null,
        };
    }

    pub fn terminate(self: *App) void {
        if (self.keymap) |*v| v.deinit();
        self.config.deinit();
    }

    /// Returns true if there are any global keybinds in the configuration.
    pub fn hasGlobalKeybinds(self: *const App) bool {
        var it = self.config.keybind.set.bindings.iterator();
        while (it.next()) |entry| {
            switch (entry.value_ptr.*) {
                .leader => {},
                inline .leaf, .leaf_chained => |leaf| if (leaf.flags.global) return true,
            }
        }

        return false;
    }

    /// The target of a key event. This is used to determine some subtly
    /// different behavior between app and surface key events.
    pub const KeyTarget = union(enum) {
        app,
        surface: *Surface,
    };

    /// See CoreApp.focusEvent
    pub fn focusEvent(self: *App, focused: bool) void {
        self.core_app.focusEvent(focused);
    }

    /// See CoreApp.keyEvent.
    pub fn keyEvent(
        self: *App,
        target: KeyTarget,
        event: KeyEvent,
    ) !bool {
        // Convert our C key event into a Zig one.
        const input_event: input.KeyEvent = event.core() orelse
            return false;

        // Invoke the core Ghostty logic to handle this input.
        const effect: CoreSurface.InputEffect = switch (target) {
            .app => if (self.core_app.keyEvent(
                self,
                input_event,
            )) .consumed else .ignored,

            .surface => |surface| try surface.core_surface.keyCallback(
                input_event,
            ),
        };

        return switch (effect) {
            .closed => true,
            .ignored => false,
            .consumed => true,
        };
    }

    /// This should be called whenever the keyboard layout was changed.
    pub fn reloadKeymap(self: *App) !void {
        // Reload the keymap. If it was never initialized we don't need
        // to do anything since lazy initialization will pick up the
        // current layout.
        if (self.keymap) |*v| try v.reload();
    }

    /// Loads the keyboard layout.
    ///
    /// Kind of expensive so this should be avoided if possible. When I say
    /// "kind of expensive" I mean that its not something you probably want
    /// to run on every keypress.
    pub fn keyboardLayout(self: *App) input.KeyboardLayout {
        // We only support keyboard layout detection on macOS.
        if (comptime builtin.target.os.tag != .macos) return .unknown;

        // Lazily initialize the keymap.
        const keymap: *input.Keymap = keymap: {
            if (self.keymap == null) {
                self.keymap = input.Keymap.init() catch |err| {
                    log.warn("error initializing keymap err={}", .{err});
                    return .unknown;
                };
            }

            break :keymap &self.keymap.?;
        };

        // Any layout larger than this is not something we can handle.
        var buf: [256]u8 = undefined;
        const id = keymap.sourceId(&buf) catch |err| {
            comptime assert(@TypeOf(err) == error{OutOfMemory});
            return .unknown;
        };

        return input.KeyboardLayout.mapAppleId(id) orelse .unknown;
    }

    pub fn wakeup(self: *const App) void {
        self.opts.wakeup(self.opts.userdata);
    }

    pub fn wait(self: *const App) !void {
        _ = self;
    }

    /// Create a new surface for the app.
    fn newSurface(self: *App, opts: Surface.Options) !*Surface {
        // Grab a surface allocation because we're going to need it.
        var surface = try self.core_app.alloc.create(Surface);
        errdefer self.core_app.alloc.destroy(surface);

        // Create the surface
        try surface.init(self, opts);
        errdefer surface.deinit();

        return surface;
    }

    /// Close the given surface.
    pub fn closeSurface(self: *App, surface: *Surface) void {
        surface.deinit();
        self.core_app.alloc.destroy(surface);
    }

    pub fn redrawInspector(self: *App, surface: *Surface) void {
        _ = self;
        surface.queueInspectorRender();
    }

    /// Perform a given action. Returns `true` if the action was able to be
    /// performed, `false` otherwise.
    pub fn performAction(
        self: *App,
        target: apprt.Target,
        comptime action: apprt.Action.Key,
        value: apprt.Action.Value(action),
    ) !bool {
        // Special case certain actions before they are sent to the
        // embedded apprt.
        self.performPreAction(target, action, value);

        log.debug("dispatching action target={t} action={} value={any}", .{
            target,
            action,
            value,
        });
        return self.opts.action(
            self,
            target.cval(),
            @unionInit(apprt.Action, @tagName(action), value).cval(),
        );
    }

    fn performPreAction(
        self: *App,
        target: apprt.Target,
        comptime action: apprt.Action.Key,
        value: apprt.Action.Value(action),
    ) void {
        // Special case certain actions before they are sent to the embedder
        switch (action) {
            .set_title => switch (target) {
                .app => {},
                .surface => |surface| {
                    // Dupe the title so that we can store it. If we get an allocation
                    // error we just ignore it, since this only breaks a few minor things.
                    const alloc = self.core_app.alloc;
                    if (surface.rt_surface.title) |v| alloc.free(v);
                    surface.rt_surface.title = alloc.dupeSentinel(u8, value.title, 0) catch null;
                },
            },

            .config_change => switch (target) {
                .surface => {},

                // For app updates, we update our core config. We need to
                // clone it because the caller owns the param.
                .app => if (value.config.clone(self.core_app.alloc)) |config| {
                    self.config.deinit();
                    self.config = config;
                } else |err| {
                    log.err("error updating app config err={}", .{err});
                },
            },

            else => {},
        }
    }

    /// Send the given IPC to a running Ghostty. Returns `true` if the action was
    /// able to be performed, `false` otherwise.
    ///
    /// Note that this is a static function. Since this is called from a CLI app (or
    /// some other process that is not Ghostty) there is no full-featured apprt App
    /// to use.
    pub fn performIpc(
        _: Allocator,
        _: apprt.ipc.Target,
        comptime action: apprt.ipc.Action.Key,
        _: apprt.ipc.Action.Value(action),
    ) (Allocator.Error || apprt.ipc.Errors)!bool {
        switch (action) {
            .new_window => return false,
            .new_tab => return false,
            .toggle_quick_terminal => return false,
        }
    }
};

/// Holds a C ABI struct to the offsets the header struct it mirrors
/// declares: `expected` is one (name, offset) row per field of T, read
/// from the header, and `size` is the header's sizeof. The row count is
/// held to the field count, so a field added in tail padding fails too,
/// and each row is held to @offsetOf, so a moved or widened field fails
/// with the field and the header struct named.
fn assertHeaderLayout(
    comptime T: type,
    comptime expected: anytype,
    comptime size: usize,
    comptime header_struct: []const u8,
) void {
    @setEvalBranchQuota(100000);
    const fields = @typeInfo(T).@"struct".field_names;
    // Walk the struct's fields, not the table's rows: a row count alone
    // would let a duplicated row stand in for a field the table dropped.
    inline for (fields) |field| {
        var rows: usize = 0;
        inline for (expected) |row| {
            if (comptime std.mem.eql(u8, row.name, field)) rows += 1;
        }
        if (rows != 1) @compileError(std.fmt.comptimePrint(
            "{s}.{s} appears in {d} rows of its layout table; every " ++
                "field of {s} needs exactly one row",
            .{ @typeName(T), field, rows, header_struct },
        ));
        const actual = @offsetOf(T, field);
        inline for (expected) |row| {
            if (comptime std.mem.eql(u8, row.name, field)) {
                if (actual != row.offset) @compileError(std.fmt.comptimePrint(
                    "{s}.{s} is at offset {d} but {s} has it at {d}; the two " ++
                        "layouts must agree",
                    .{ @typeName(T), field, actual, header_struct, row.offset },
                ));
            }
        }
    }
    if (expected.len != fields.len) @compileError(std.fmt.comptimePrint(
        "{s} has {d} fields but its layout table has {d} rows; a row " ++
            "names a field {s} does not have",
        .{ @typeName(T), fields.len, expected.len, header_struct },
    ));
    if (@sizeOf(T) != size) @compileError(std.fmt.comptimePrint(
        "{s} is {d} bytes but {s} is {d}; the two layouts must agree",
        .{ @typeName(T), @sizeOf(T), header_struct, size },
    ));
}

/// Platform-specific configuration for libghostty.
pub const Platform = union(PlatformTag) {
    macos: MacOS,
    ios: IOS,
    windows: Windows,

    // If our build target for libghostty is not darwin then we do
    // not include macos support at all.
    pub const MacOS = if (builtin.target.os.tag.isDarwin()) struct {
        /// The view to render the surface on.
        nsview: objc.Object,
    } else void;

    pub const IOS = if (builtin.target.os.tag.isDarwin()) struct {
        /// The view to render the surface on.
        uiview: objc.Object,
    } else void;

    pub const Windows = if (builtin.target.os.tag == .windows) struct {
        /// The HWND to render into, or null for composition/shared texture modes.
        hwnd: ?std.os.windows.HANDLE,
        /// Non-null selects SwapChainPanel mode. The renderer only checks
        /// it for null; it no longer binds the panel itself. The embedder
        /// binds the surface handle from ghostty_surface_get_swap_chain_handle
        /// via ISwapChainPanelNative2::SetSwapChainHandle.
        swap_chain_panel: ?*anyopaque = null,
        /// Shared-texture surface configuration. Only honoured when
        /// both `hwnd` and `swap_chain_panel` are null and
        /// `shared_texture.enabled` is true. Mirrors the nested
        /// `shared_texture` struct in ghostty_platform_windows_s.
        shared_texture: SharedTexture = .{},

        pub const SharedTexture = struct {
            enabled: bool = false,
            width: u32 = 0,
            height: u32 = 0,
        };
    } else void;

    // The C ABI compatible version of this union. The tag is expected
    // to be stored elsewhere.
    pub const C = extern union {
        macos: extern struct {
            nsview: ?*anyopaque,
        },

        ios: extern struct {
            uiview: ?*anyopaque,
        },

        windows: extern struct {
            hwnd: ?*anyopaque,
            swap_chain_panel: ?*anyopaque,
            // Mirrors the anonymous `shared_texture` sub-struct in
            // ghostty_platform_windows_s. The C side declares this as
            // an anonymous nested struct; we flatten it into an inline
            // extern struct here to preserve the same layout.
            shared_texture: extern struct {
                enabled: bool,
                width: u32,
                height: u32,
            },
        },
    };

    // C.windows is declared twice: here and as ghostty_platform_windows_s
    // in include/ghostty.h. Nothing links them, so a field added on one
    // side compiles cleanly and reads the wrong bytes at run time. These
    // are the header's offsets on 64-bit targets, one row per field, and
    // the comptime block below holds them to the real layout. The nested
    // shared_texture gets its own table: a field appended to it can absorb
    // into padding without moving any offset or size above it.
    const expected_windows_layout = .{
        .{ .name = "hwnd", .offset = 0 },
        .{ .name = "swap_chain_panel", .offset = 8 },
        .{ .name = "shared_texture", .offset = 16 },
    };
    const expected_shared_texture_layout = .{
        .{ .name = "enabled", .offset = 0 },
        .{ .name = "width", .offset = 4 },
        .{ .name = "height", .offset = 8 },
    };

    comptime {
        if (@sizeOf(usize) == 8) {
            assertHeaderLayout(
                @FieldType(C, "windows"),
                expected_windows_layout,
                32,
                "ghostty_platform_windows_s",
            );
            assertHeaderLayout(
                @FieldType(@FieldType(C, "windows"), "shared_texture"),
                expected_shared_texture_layout,
                12,
                "ghostty_platform_windows_s.shared_texture",
            );
        } else {
            @compileError(
                "the embedded apprt layout checks against include/ghostty.h " ++
                    "assume a 64-bit target; a non-64-bit build would skip " ++
                    "them, which must not happen silently",
            );
        }
    }

    /// Initialize a Platform a tag and configuration from the C ABI.
    pub fn init(tag_int: c_int, c_platform: C) !Platform {
        const tag = std.enums.fromInt(PlatformTag, tag_int) orelse return error.InvalidEnumTag;
        return switch (tag) {
            .macos => if (MacOS != void) macos: {
                const config = c_platform.macos;
                const nsview = objc.Object.fromId(config.nsview orelse
                    break :macos error.NSViewMustBeSet);
                break :macos .{ .macos = .{ .nsview = nsview } };
            } else error.UnsupportedPlatform,

            .ios => if (IOS != void) ios: {
                const config = c_platform.ios;
                const uiview = objc.Object.fromId(config.uiview orelse
                    break :ios error.UIViewMustBeSet);
                break :ios .{ .ios = .{ .uiview = uiview } };
            } else error.UnsupportedPlatform,

            .windows => if (Windows != void) .{ .windows = .{
                .hwnd = c_platform.windows.hwnd,
                .swap_chain_panel = c_platform.windows.swap_chain_panel,
                .shared_texture = .{
                    .enabled = c_platform.windows.shared_texture.enabled,
                    .width = c_platform.windows.shared_texture.width,
                    .height = c_platform.windows.shared_texture.height,
                },
            } } else error.UnsupportedPlatform,
        };
    }
};

pub const PlatformTag = enum(c_int) {
    // "0" is reserved for invalid so we can detect unset values
    // from the C API.

    macos = 1,
    ios = 2,
    windows = 3,
};

pub const EnvVar = extern struct {
    /// The name of the environment variable.
    key: [*:0]const u8,

    /// The value of the environment variable.
    value: [*:0]const u8,
};

pub const Surface = struct {
    app: *App,
    platform: Platform,
    userdata: ?*anyopaque = null,
    core_surface: CoreSurface,
    content_scale: apprt.ContentScale,
    size: apprt.SurfaceSize,
    cursor_pos: apprt.CursorPos,
    inspector: ?*Inspector = null,

    /// The current title of the surface. The embedded apprt saves this so
    /// that getTitle works without the implementer needing to save it.
    title: ?[:0]const u8 = null,

    /// Windows buffers WM_KEYDOWN here so a following WM_CHAR can
    /// attach text before dispatching through key encoding.
    pending_key: if (builtin.target.os.tag == .windows)
        ?PendingKey
    else
        void = if (builtin.target.os.tag == .windows) null else {},

    /// Text buffer for the pending key. Lives outside the optional so
    /// it isn't poisoned when the optional is cleared in debug builds.
    /// Sized to match GTK's im_buf so IME compositions aren't truncated.
    pending_key_text: if (builtin.target.os.tag == .windows)
        [128]u8
    else
        void = if (builtin.target.os.tag == .windows) @splat(0) else {},

    /// Input redirect for in-process features (e.g., theme picker).
    input_redirect: if (builtin.target.os.tag == .windows)
        ?InputRedirect
    else
        void = if (builtin.target.os.tag == .windows) null else {},

    scroll_redirect: if (builtin.target.os.tag == .windows)
        ?ScrollRedirect
    else
        void = if (builtin.target.os.tag == .windows) null else {},

    resize_redirect: if (builtin.target.os.tag == .windows)
        ?ResizeRedirect
    else
        void = if (builtin.target.os.tag == .windows) null else {},

    const PendingKey = struct {
        event: App.KeyEvent,

        /// The key was dispatched without waiting for a character. If one
        /// still arrives it belongs to this key and is dropped rather
        /// than sent as text, so the key cannot be delivered twice.
        dispatched: bool = false,
    };

    /// Intercepts events at the apprt boundary before they reach
    /// core Surface. Used by the inline theme picker.
    const InputRedirect = struct {
        callback: *const fn (ud: ?*anyopaque, event: *const input.KeyEvent) bool,
        userdata: ?*anyopaque,
    };

    /// yoff is positive for scroll-up, negative for scroll-down.
    /// Return true if consumed.
    const ScrollRedirect = struct {
        callback: *const fn (ud: ?*anyopaque, yoff: f64) bool,
        userdata: ?*anyopaque,
    };

    /// Called after the core surface recalculates its grid, so cols/rows
    /// reflect the new size.
    const ResizeRedirect = struct {
        callback: *const fn (ud: ?*anyopaque, cols: u16, rows: u16) void,
        userdata: ?*anyopaque,
    };

    /// Surface initialization options.
    pub const Options = extern struct {
        /// The platform that this surface is being initialized for and
        /// the associated platform-specific configuration.
        platform_tag: c_int = 0,
        platform: Platform.C = std.mem.zeroes(Platform.C),

        /// Userdata passed to some of the callbacks.
        userdata: ?*anyopaque = null,

        /// The scale factor of the screen.
        scale_factor: f64 = 1,

        /// The font size to inherit. If 0, default font size will be used.
        font_size: f32 = 0,

        /// The working directory to load into.
        working_directory: ?[*:0]const u8 = null,

        /// The command to run in the new surface. If this is set then
        /// the "wait-after-command" option is also automatically set to true,
        /// since this is used for scripting.
        ///
        /// This command always run in a shell (e.g. via `/bin/sh -c`),
        /// despite Ghostty allowing directly executed commands via config.
        /// This is a legacy thing and we should probably change it in the
        /// future once we have a concrete use case.
        command: ?[*:0]const u8 = null,

        /// Extra environment variables to set for the surface.
        env_vars: ?[*]EnvVar = null,
        env_var_count: usize = 0,

        /// Input to send to the command after it is started.
        initial_input: ?[*:0]const u8 = null,

        /// Wait after the command exits
        wait_after_command: bool = false,

        /// Context for the new surface
        context: apprt.surface.NewSurfaceContext = .window,

        /// Per-surface custom shader override. When set (non-empty), this
        /// surface's renderer uses ONLY this shader, replacing the app
        /// config's custom-shader list. Embedding apprts use this for shader
        /// preview UIs. The string is borrowed and must remain valid until
        /// the surface is freed (same rule as working_directory/command).
        custom_shader: ?[*:0]const u8 = null,

        /// The surface's size in pixels, as the embedder measured it before
        /// creating the surface. When both are non-zero the grid, and so the
        /// pty the shell starts on, is derived from this size rather than a
        /// placeholder, so the shell's first view is the pane's real size
        /// (the way Windows Terminal sizes its pseudoconsole before starting
        /// it). Zero keeps the placeholder until the first set_size.
        width: u32 = 0,
        height: u32 = 0,

        /// The command is a one-off launch command (`-e`): close the surface
        /// when it exits 0 and keep it open on any other exit, as Windows
        /// Terminal's `closeOnExit: graceful` does. Ignored when the user set
        /// `wait-after-command` themselves, which then holds as configured.
        close_on_clean_exit: bool = false,

        /// The host's per-profile `restart-on-exit` opt-in. The core adds it
        /// to the exit-offer predicate; false keeps today's notice.
        restart_on_exit: bool = false,
    };

    // Options is declared three times: here, as ghostty_surface_config_s in
    // include/ghostty.h, and for the Windows app as GhosttySurfaceConfig in
    // windows/Ghostty.Core/Interop/GhosttySurfaceConfig.cs. Nothing links
    // them, so a field added in a different place on one side compiles
    // cleanly and reads the wrong bytes at run time. The table below is the
    // header's offsets on 64-bit targets, one row per field, and the
    // comptime block holds it to the real layout: the row count is held to
    // the field count, so a field added in tail padding fails too.
    // GhosttyStructHeaderParityTests reads the table back and holds it to
    // the header, and holds the C# struct to the header too, so the three
    // agree or a build or a test fails.
    const expected_options_layout = .{
        .{ .name = "platform_tag", .offset = 0 },
        .{ .name = "platform", .offset = 8 },
        .{ .name = "userdata", .offset = 40 },
        .{ .name = "scale_factor", .offset = 48 },
        .{ .name = "font_size", .offset = 56 },
        .{ .name = "working_directory", .offset = 64 },
        .{ .name = "command", .offset = 72 },
        .{ .name = "env_vars", .offset = 80 },
        .{ .name = "env_var_count", .offset = 88 },
        .{ .name = "initial_input", .offset = 96 },
        .{ .name = "wait_after_command", .offset = 104 },
        .{ .name = "context", .offset = 108 },
        .{ .name = "custom_shader", .offset = 112 },
        .{ .name = "width", .offset = 120 },
        .{ .name = "height", .offset = 124 },
        .{ .name = "close_on_clean_exit", .offset = 128 },
        .{ .name = "restart_on_exit", .offset = 129 },
    };

    comptime {
        if (@sizeOf(usize) == 8) {
            assertHeaderLayout(
                Options,
                expected_options_layout,
                136,
                "ghostty_surface_config_s",
            );
        } else {
            @compileError(
                "the embedded apprt layout checks against include/ghostty.h " ++
                    "assume a 64-bit target; a non-64-bit build would skip " ++
                    "them, which must not happen silently",
            );
        }
    }

    pub fn init(self: *Surface, app: *App, opts: Options) !void {
        self.* = .{
            .app = app,
            .platform = try .init(opts.platform_tag, opts.platform),
            .userdata = opts.userdata,
            .core_surface = undefined,
            .content_scale = .{
                .x = @floatCast(opts.scale_factor),
                .y = @floatCast(opts.scale_factor),
            },
            .size = if (opts.width > 0 and opts.height > 0)
                .{ .width = opts.width, .height = opts.height }
            else
                .{ .width = 800, .height = 600 },
            .cursor_pos = .{ .x = -1, .y = -1 },
        };

        // Add ourselves to the list of surfaces on the app.
        try app.core_app.addSurface(self);
        errdefer app.core_app.deleteSurface(self);

        // Shallow copy the config so that we can modify it.
        var config = try apprt.surface.newConfig(app.core_app, &app.config, opts.context);
        defer config.deinit();

        // If we have a working directory from the options then we set it.
        if (opts.working_directory) |c_wd| {
            const wd = std.mem.sliceTo(c_wd, 0);
            if (wd.len > 0) wd: {
                var dir = std.Io.Dir.openDirAbsolute(global.io(), wd, .{}) catch |err| {
                    log.warn(
                        "error opening requested working directory dir={s} err={}",
                        .{ wd, err },
                    );
                    break :wd;
                };
                defer dir.close(global.io());

                const stat = dir.stat(global.io()) catch |err| {
                    log.warn(
                        "failed to stat requested working directory dir={s} err={}",
                        .{ wd, err },
                    );
                    break :wd;
                };

                if (stat.kind != .directory) {
                    log.warn(
                        "requested working directory is not a directory dir={s}",
                        .{wd},
                    );
                    break :wd;
                }

                var wd_val: configpkg.WorkingDirectory = .{ .path = wd };
                if (wd_val.finalize(config.arenaAlloc())) |_| {
                    config.@"working-directory" = wd_val;
                    // The host chose this directory (a profile's, a restore's), so a
                    // WSL pane opens there rather than in HOME.
                    config._working_directory_defaulted = false;
                } else |err| {
                    log.warn(
                        "error finalizing working directory config dir={s} err={}",
                        .{ wd_val.path, err },
                    );
                }
            }
        }

        // Per-surface custom-shader override: REPLACE the configured shader
        // list with this single path so a preview surface shows exactly the
        // selected shader (the config's list is not chained onto). Arena
        // memory, same pattern as the working-directory override above.
        if (opts.custom_shader) |c_shader| {
            const shader_path = std.mem.sliceTo(c_shader, 0);
            if (shader_path.len > 0) {
                if (configpkg.Path.parse(config.arenaAlloc(), shader_path)) |maybe| {
                    if (maybe) |item| {
                        var rp: configpkg.RepeatablePath = .{};
                        if (rp.value.append(config.arenaAlloc(), item)) {
                            config.@"custom-shader" = rp;
                        } else |err| {
                            log.warn("custom shader override out of memory err={}", .{err});
                        }
                    }
                } else |err| {
                    log.warn(
                        "error parsing custom shader override path={s} err={}",
                        .{ shader_path, err },
                    );
                }
            }
        }

        // What the user configured, before a host command forces it on.
        const user_wait_after_command = config.@"wait-after-command";

        // A one-off launch command gets `-e`'s shell-integration rule (see
        // `initial-command` in Config.zig): forced integration is unlikely to
        // suit a command that is probably not a shell. On Windows the config
        // no longer applies it globally, so it lands on this pane alone.
        if (comptime builtin.target.os.tag == .windows) {
            if (opts.close_on_clean_exit and config.@"shell-integration" != .none) {
                config.@"shell-integration" = .detect;
            }
        }

        // If we have a command from the options then we set it. An empty
        // command forces nothing: the Windows host passes a non-null
        // empty-string command pointer for panes with no command, so a
        // bare non-null check would force every shell pane.
        var wait_forced_by_host = false;
        if (opts.command) |c_command| {
            const cmd = std.mem.sliceTo(c_command, 0);
            if (cmd.len > 0) {
                config.command = try configpkg.Command.fromHost(config.arenaAlloc(), cmd);
                config.@"wait-after-command" = true;
                wait_forced_by_host = true;
            }
        }

        // On Windows the host owns `-e`: a launch that carries one always
        // hands its window's first pane the command as argv. libghostty's
        // first-surface `initial-command` must therefore never apply, with
        // or without a host command on this surface. Otherwise whichever
        // surface happened to initialize first (the hidden quick terminal,
        // with no profile to give it a command) would run `-e` as well.
        if (comptime builtin.target.os.tag == .windows) {
            config.@"initial-command" = null;
        }

        // Apply any environment variables that were requested. A null
        // pointer with a non-zero count is a caller bug; read it as "none"
        // rather than dereferencing the null.
        if (opts.env_vars) |env_vars| {
            const alloc = config.arenaAlloc();
            for (env_vars[0..opts.env_var_count]) |env_var| {
                const key = std.mem.sliceTo(env_var.key, 0);
                const value = std.mem.sliceTo(env_var.value, 0);
                try config.env.map.put(
                    alloc,
                    try alloc.dupeSentinel(u8, key, 0),
                    try alloc.dupeSentinel(u8, value, 0),
                );
            }
        }

        // If we have an initial input then we set it.
        if (opts.initial_input) |c_input| {
            const alloc = config.arenaAlloc();

            // We need to escape the string because the "raw" field
            // expects a Zig string.
            var buf: std.Io.Writer.Allocating = .init(alloc);
            defer buf.deinit();
            try std.zig.stringEscape(
                std.mem.sliceTo(c_input, 0),
                &buf.writer,
            );

            config.input.list.clearRetainingCapacity();
            try config.input.list.append(
                alloc,
                .{ .raw = try buf.toOwnedSliceSentinel(0) },
            );
        }

        // Wait after command
        if (opts.wait_after_command) {
            config.@"wait-after-command" = true;
            wait_forced_by_host = true;
        }

        // Initialize our surface right away. We're given a view that is
        // ready to use.
        try self.core_surface.init(
            app.core_app.alloc,
            &config,
            app.core_app,
            app,
            self,
        );
        errdefer self.core_surface.deinit();

        // Set before any child exit can be processed: exits arrive through
        // the surface mailbox, which this thread has not drained yet.
        self.core_surface.close_on_clean_exit =
            opts.close_on_clean_exit and !user_wait_after_command;

        // Record the forces that fired above so a config reload keeps
        // them: the reloaded file usually leaves `wait-after-command`
        // unset, and re-deriving from it alone would flip this pane to
        // close on any exit (#1176). The record comes from the force
        // sites themselves, so it cannot drift from what creation did.
        self.core_surface.wait_after_command_forced = wait_forced_by_host;

        // The host's per-profile opt-in. Set before the mailbox drain, like
        // the close flag above.
        self.core_surface.restart_on_exit = opts.restart_on_exit;

        // If our options requested a specific font-size, set that.
        if (opts.font_size != 0) {
            var font_size = self.core_surface.font_size;
            font_size.points = opts.font_size;
            try self.core_surface.setFontSize(font_size);
        }
    }

    pub fn deinit(self: *Surface) void {
        // Shut down our inspector
        self.freeInspector();

        // Free our title
        if (self.title) |v| self.app.core_app.alloc.free(v);

        // Remove ourselves from the list of known surfaces in the app.
        self.app.core_app.deleteSurface(self);

        // Clean up our core surface so that all the rendering and IO stop.
        self.core_surface.deinit();
    }

    /// Initialize the inspector instance. A surface can only have one
    /// inspector at any given time, so this will return the previous inspector
    /// if it was already initialized.
    pub fn initInspector(self: *Surface) !*Inspector {
        if (self.inspector) |v| return v;

        const alloc = self.app.core_app.alloc;
        const inspector = try alloc.create(Inspector);
        errdefer alloc.destroy(inspector);
        inspector.* = try .init(self);
        self.inspector = inspector;
        return inspector;
    }

    pub fn freeInspector(self: *Surface) void {
        if (self.inspector) |v| {
            v.deinit();
            self.app.core_app.alloc.destroy(v);
            self.inspector = null;
        }
    }

    pub fn core(self: *Surface) *CoreSurface {
        return &self.core_surface;
    }

    pub fn rtApp(self: *const Surface) *App {
        return self.app;
    }

    pub fn close(self: *const Surface, process_alive: bool) void {
        const func = self.app.opts.close_surface orelse {
            log.info("runtime embedder does not support closing a surface", .{});
            return;
        };

        func(self.userdata, process_alive);
    }

    pub fn getContentScale(self: *const Surface) !apprt.ContentScale {
        return self.content_scale;
    }

    pub fn getSize(self: *const Surface) !apprt.SurfaceSize {
        return self.size;
    }

    pub fn getTitle(self: *Surface) ?[:0]const u8 {
        return self.title;
    }

    pub fn supportsClipboard(
        self: *const Surface,
        clipboard_type: apprt.Clipboard,
    ) bool {
        return switch (clipboard_type) {
            .standard => true,
            .selection => self.app.opts.supports_selection_clipboard,

            // No embedder can serve the primary selection: the embedding
            // API has no option to declare support for it, and macOS (the
            // only GUI embedder) has no primary selection. The selection
            // flag above covers a distinct custom pasteboard, not this.
            .primary => false,
        };
    }

    pub fn clipboardRequest(
        self: *Surface,
        clipboard_type: apprt.Clipboard,
        state: apprt.ClipboardRequest,
    ) !apprt.ClipboardReadResult {
        // Kitty clipboard writes carry their own contents and read
        // nothing from the clipboard, so they skip the read callback
        // entirely: the request is completed immediately, and a
        // completion that requires confirmation diverts into the
        // apprt confirmation flow just like a read.
        if (state == .kitty_write) {
            // A write to a location the embedder can't serve is
            // rejected before the transaction completes so the caller
            // answers ENOSYS without a permission prompt, matching
            // reads, where the embedder reports an unsupported
            // location from the read callback. The write callback only
            // fires after any prompt, so it is too late to reject.
            if (!self.supportsClipboard(clipboard_type)) return .unsupported;

            const alloc = self.app.core_app.alloc;
            const state_ptr = try alloc.create(apprt.ClipboardRequest);
            errdefer alloc.destroy(state_ptr);
            state_ptr.* = state;
            self.completeKittyClipboardWrite(state_ptr);
            return .started;
        }

        // The representations the read wants served. Text-only
        // requesters ask for the canonical text type; Kitty clipboard
        // reads ask for exactly what the program requested, with
        // text-like aliases normalized so the embedder never has to
        // know about them.
        var mimes_buf: [terminal.kitty.clipboard.max_read_mimes][*:0]const u8 = undefined;
        const mimes: []const [*:0]const u8 = switch (state) {
            .paste, .osc_52_read => &.{"text/plain"},

            // A mode 5522 paste event only lists types and must not read
            // any clipboard data.
            .list => &.{},

            .kitty_read => |kitty| mimes: {
                assert(kitty.mimes.len <= mimes_buf.len);
                for (kitty.mimes, mimes_buf[0..kitty.mimes.len]) |mime, *dst| {
                    dst.* = if (terminal.clipboard.isTextMime(mime))
                        "text/plain"
                    else
                        mime.ptr;
                }
                break :mimes mimes_buf[0..kitty.mimes.len];
            },

            // Handled above.
            .kitty_write => unreachable,

            // No clipboard write code paths travel through this function
            .osc_52_write => unreachable,
        };
        const list = switch (state) {
            // Paste events need the full MIME listing without reading any
            // representation. Kitty reads only ask for it when requested.
            .list => true,
            .kitty_read => |kitty| kitty.list,
            else => false,
        };

        // We need to allocate to get a pointer to store our clipboard request
        // so that it is stable until the read_clipboard callback and call
        // complete_clipboard_request. This sucks but clipboard requests aren't
        // high throughput so it's probably fine.
        const alloc = self.app.core_app.alloc;
        const state_ptr = try alloc.create(apprt.ClipboardRequest);
        errdefer alloc.destroy(state_ptr);
        state_ptr.* = state;

        const result = self.app.opts.read_clipboard(
            self.userdata,
            @intCast(@backingInt(clipboard_type)),
            state_ptr,
            mimes.ptr,
            mimes.len,
            list,
        );

        // Only a started request completes later and keeps the state.
        if (result != .started) alloc.destroy(state_ptr);
        return result;
    }

    /// Complete a Kitty clipboard protocol write request. The apprt
    /// contributes nothing to the completion (the authoritative
    /// contents live in the request itself), but a completion that
    /// requires confirmation diverts into the confirm callback, which
    /// keeps the state alive for the asynchronous prompt.
    fn completeKittyClipboardWrite(
        self: *Surface,
        state: *apprt.ClipboardRequest,
    ) void {
        const alloc = self.app.core_app.alloc;
        const kitty = state.kitty_write;

        self.core_surface.completeClipboardRequest(
            state.*,
            .{},
        ) catch |err| switch (err) {
            error.UnauthorizedPaste => {
                // Convert the would-be contents so the permission
                // prompt can display exactly what would be written.
                var stack_buf: [1024]u8 = undefined;
                var stack: std.heap.BufferFirstAllocator = .init(&stack_buf, alloc);
                const conv_alloc = stack.allocator();
                const contents = conv_alloc.alloc(
                    CAPI.ClipboardContent,
                    kitty.contents.len,
                ) catch |alloc_err| {
                    log.err("error confirming clipboard request err={}", .{alloc_err});
                    self.core_surface.denyClipboardRequest(state.*);
                    alloc.destroy(state);
                    return;
                };
                defer conv_alloc.free(contents);
                for (kitty.contents, contents) |src, *dst| dst.* = .{
                    .mime = src.mime,
                    .data = src.data.ptr,
                    .len = src.data.len,
                };

                self.app.opts.confirm_read_clipboard(
                    self.userdata,
                    &.{
                        .contents = contents.ptr,
                        .contents_len = contents.len,
                        .available = null,
                        .available_len = 0,
                        .name = if (kitty.name.len > 0) kitty.name.ptr else null,
                        .can_remember = kitty.pw.len > 0,
                    },
                    state,
                    state.*,
                );

                return;
            },

            else => log.err("error completing clipboard request err={}", .{err}),
        };

        // We don't defer this because the clipboard confirmation route
        // preserves the clipboard request.
        alloc.destroy(state);
    }

    fn completeClipboardRequest(
        self: *Surface,
        complete: *const CAPI.ClipboardComplete,
        state: *apprt.ClipboardRequest,
    ) void {
        const alloc = self.app.core_app.alloc;

        // Convert the C representations to the core types. Everything
        // remains borrowed from the caller for the duration of the call.
        var stack_buf: [1024]u8 = undefined;
        var stack: std.heap.BufferFirstAllocator = .init(&stack_buf, alloc);
        const conv_alloc = stack.allocator();

        const raw_contents: []const CAPI.ClipboardContent =
            if (complete.contents) |v| v[0..complete.contents_len] else &.{};
        const contents = conv_alloc.alloc(
            terminal.clipboard.Content,
            raw_contents.len,
        ) catch |err| {
            log.err("error completing clipboard request err={}", .{err});
            alloc.destroy(state);
            return;
        };
        defer conv_alloc.free(contents);
        for (raw_contents, contents) |raw, *content| content.* = .{
            .mime = std.mem.sliceTo(raw.mime, 0),
            .data = raw.data[0..raw.len],
        };

        const raw_available: []const [*:0]const u8 =
            if (complete.available) |v| v[0..complete.available_len] else &.{};
        const available = conv_alloc.alloc(
            []const u8,
            raw_available.len,
        ) catch |err| {
            log.err("error completing clipboard request err={}", .{err});
            alloc.destroy(state);
            return;
        };
        defer conv_alloc.free(available);
        for (raw_available, available) |raw, *mime| {
            mime.* = std.mem.sliceTo(raw, 0);
        }

        // Attempt to complete the request, but we may request
        // confirmation.
        self.core_surface.completeClipboardRequest(state.*, .{
            .contents = contents,
            .available = available,
            .confirmed = complete.confirmed,
            .remember = complete.remember,
        }) catch |err| switch (err) {
            error.UnsafePaste,
            error.UnauthorizedPaste,
            => {
                // Session grant information for the permission prompt,
                // carried only by Kitty clipboard protocol requests.
                const name: ?[*:0]const u8, const can_remember: bool = switch (state.*) {
                    inline .kitty_read, .kitty_write => |kitty| .{
                        if (kitty.name.len > 0) kitty.name.ptr else null,
                        kitty.pw.len > 0,
                    },
                    else => .{ null, false },
                };

                self.app.opts.confirm_read_clipboard(
                    self.userdata,
                    &.{
                        .contents = complete.contents,
                        .contents_len = complete.contents_len,
                        .available = complete.available,
                        .available_len = complete.available_len,
                        .name = name,
                        .can_remember = can_remember,
                    },
                    state,
                    state.*,
                );

                return;
            },

            else => log.err("error completing clipboard request err={}", .{err}),
        };

        // We don't defer this because the clipboard confirmation route
        // preserves the clipboard request.
        alloc.destroy(state);
    }

    fn denyClipboardRequest(
        self: *Surface,
        state: *apprt.ClipboardRequest,
    ) void {
        self.core_surface.denyClipboardRequest(state.*);
        self.app.core_app.alloc.destroy(state);
    }

    pub fn setClipboard(
        self: *const Surface,
        clipboard_type: apprt.Clipboard,
        contents: []const apprt.ClipboardContent,
        confirm: bool,
    ) !void {
        const alloc = self.app.core_app.alloc;
        const array = try alloc.alloc(CAPI.ClipboardContent, contents.len);
        defer alloc.free(array);
        for (contents, 0..) |content, i| {
            array[i] = .{
                .mime = content.mime,
                .data = content.data.ptr,
                .len = content.data.len,
            };
        }

        self.app.opts.write_clipboard(
            self.userdata,
            @intCast(@backingInt(clipboard_type)),
            array.ptr,
            array.len,
            confirm,
        );
    }

    pub fn getCursorPos(self: *const Surface) !apprt.CursorPos {
        return self.cursor_pos;
    }

    pub fn refresh(self: *Surface) void {
        self.core_surface.refreshCallback() catch |err| {
            log.err("error in refresh callback err={}", .{err});
            return;
        };
    }

    pub fn draw(self: *Surface) void {
        self.core_surface.draw() catch |err| {
            log.err("error in draw err={}", .{err});
            return;
        };
    }

    pub fn updateContentScale(self: *Surface, x: f64, y: f64) void {
        // We are an embedded API so the caller can send us all sorts of
        // garbage. We want to make sure that the float values are valid
        // and we don't want to support fractional scaling below 1.
        const x_scaled = @max(1, if (std.math.isNan(x)) 1 else x);
        const y_scaled = @max(1, if (std.math.isNan(y)) 1 else y);

        self.content_scale = .{
            .x = @floatCast(x_scaled),
            .y = @floatCast(y_scaled),
        };

        // Forward the scale to the renderer. The DX12 swap chain needs its
        // inverse as a composition matrix transform: a XAML SwapChainPanel
        // applies the display scale to the swap chain content itself, and
        // the content is already at physical resolution, so without the
        // inverse the surface renders at scale squared. Recorded
        // atomically here; applied on the renderer thread.
        self.core_surface.renderer.setContentScale(
            self.content_scale.x,
            self.content_scale.y,
        );

        self.core_surface.contentScaleCallback(self.content_scale) catch |err| {
            log.err("error in content scale callback err={}", .{err});
            return;
        };
    }

    pub fn updateSize(self: *Surface, width: u32, height: u32) void {
        // Runtimes sometimes generate superfluous resize events even
        // if the size did not actually change (SwiftUI). We check
        // that the size actually changed from what we last recorded
        // since resizes are expensive.
        if (self.size.width == width and self.size.height == height) return;

        self.size = .{
            .width = width,
            .height = height,
        };

        // When an in-process feature owns the screen (Windows-only
        // resize_redirect, e.g. the inline theme picker), wrap the
        // reflow + redraw in a synchronized update (DEC mode 2026) so the
        // renderer never presents the intermediate alt-screen reflow frame
        // before the feature clears and redraws. Mode 2026 is begun BEFORE
        // sizeCallback so the reflow happens under the hold, and ended only
        // after the feature has redrawn, yielding a single clean present.
        // ?2026l is emitted on every exit path of this (non-re-entrant)
        // call so the hold is always released. (#219)
        if (comptime builtin.target.os.tag == .windows) {
            if (self.resize_redirect) |redirect| {
                self.core_surface.writeVt("\x1b[?2026h");
                self.core_surface.sizeCallback(self.size) catch |err| {
                    log.err("error in size callback err={}", .{err});
                    self.core_surface.writeVt("\x1b[?2026l");
                    return;
                };
                const grid = self.core_surface.size.grid();
                redirect.callback(redirect.userdata, @intCast(grid.columns), @intCast(grid.rows));
                self.core_surface.writeVt("\x1b[?2026l");
                return;
            }
        }

        // Default path: no in-process feature owns the screen.
        self.core_surface.sizeCallback(self.size) catch |err| {
            log.err("error in size callback err={}", .{err});
            return;
        };
    }

    pub fn colorSchemeCallback(self: *Surface, scheme: apprt.ColorScheme) void {
        self.core_surface.colorSchemeCallback(scheme) catch |err| {
            log.err("error setting color scheme err={}", .{err});
            return;
        };
    }

    pub fn mouseButtonCallback(
        self: *Surface,
        action: input.MouseButtonState,
        button: input.MouseButton,
        mods: input.Mods,
    ) bool {
        return self.core_surface.mouseButtonCallback(action, button, mods) catch |err| {
            log.err("error in mouse button callback err={}", .{err});
            return false;
        };
    }

    pub fn mousePressureCallback(
        self: *Surface,
        stage: input.MousePressureStage,
        pressure: f64,
    ) void {
        self.core_surface.mousePressureCallback(stage, pressure) catch |err| {
            log.err("error in mouse pressure callback err={}", .{err});
            return;
        };
    }

    pub fn scrollCallback(
        self: *Surface,
        xoff: f64,
        yoff: f64,
        mods: input.ScrollMods,
    ) void {
        if (comptime builtin.target.os.tag == .windows) {
            if (self.scroll_redirect) |redirect| {
                if (redirect.callback(redirect.userdata, yoff))
                    return;
            }
        }

        self.core_surface.scrollCallback(xoff, yoff, mods) catch |err| {
            log.err("error in scroll callback err={}", .{err});
            return;
        };
    }

    pub fn cursorPosCallback(
        self: *Surface,
        x: f64,
        y: f64,
        mods: input.Mods,
    ) void {
        // Convert our unscaled x/y to scaled.
        const pos = self.cursorPosToPixels(.{
            .x = @floatCast(x),
            .y = @floatCast(y),
        }) catch |err| {
            log.err(
                "error converting cursor pos to scaled pixels in cursor pos callback err={}",
                .{err},
            );
            return;
        };

        // There are cases where the platform reports a mouse motion event
        // without the cursor actually moving. For example, on macOS, updating
        // the window title can trigger a phantom mouse-move event at the same
        // coordinates. This can cause the mouse to incorrectly unhide when
        // mouse-hide-while-typing is enabled (commonly seen with TUI apps
        // like Zellij that frequently update the title). To prevent incorrect
        // behavior, we only continue with callback logic if the cursor has
        // actually moved.
        if (@abs(self.cursor_pos.x - pos.x) < 1 and
            @abs(self.cursor_pos.y - pos.y) < 1) return;

        self.cursor_pos = pos;

        self.core_surface.cursorPosCallback(self.cursor_pos, mods) catch |err| {
            log.err("error in cursor pos callback err={}", .{err});
            return;
        };
    }

    pub fn preeditCallback(self: *Surface, preedit_: ?[]const u8) void {
        _ = self.core_surface.preeditCallback(preedit_) catch |err| {
            log.err("error in preedit callback err={}", .{err});
            return;
        };
    }

    pub fn textCallback(self: *Surface, text: []const u8) void {
        _ = self.core_surface.textCallback(text) catch |err| {
            log.err("error in key callback err={}", .{err});
            return;
        };
    }

    /// Dispatch a key event through the core key handling path.
    fn dispatchKey(self: *Surface, event: App.KeyEvent) bool {
        return self.app.keyEvent(
            .{ .surface = self },
            event,
        ) catch |err| {
            log.warn("error processing key event err={}", .{err});
            return false;
        };
    }

    /// Flush a buffered Windows key event. No-op on non-Windows.
    fn flushPendingKey(self: *Surface) void {
        if (comptime builtin.target.os.tag != .windows) return;
        if (self.pending_key) |pending| {
            self.pending_key = null;
            if (!pending.dispatched) _ = self.dispatchKey(pending.event);
        }
    }

    /// What becomes of text that arrives while a key is buffered on Windows:
    /// the way a WM_CHAR follows its WM_KEYDOWN.
    const AttachOutcome = union(enum) {
        /// Dispatch this key, the text joined to it. The text points into
        /// `pending_key_text`, so it lives as long as the dispatch does.
        dispatch: App.KeyEvent,
        /// The key was already dispatched and this is its own late
        /// character: drop it, so the key is not delivered twice.
        drop_own,
        /// The text is not the buffered key's: it takes the paste path.
        paste,
    };

    /// Join `text` to the key buffered for it, or decide that the text is
    /// not the key's. `buffer` is the surface's `pending_key_text`: the
    /// returned text points into it, so it must outlive the dispatch.
    /// Pure in its inputs, so the sequence can be tested without a Surface.
    /// Windows only; elsewhere `pending_key` is void and this is never called.
    fn attachPendingKeyText(pending: PendingKey, text: []const u8, buffer: []u8) AttachOutcome {
        // A key dispatched without waiting for text can still
        // produce a character on a host that delivers one after
        // all. Drop exactly that key's character so it is not
        // delivered twice; any other text (an IME commit, text a
        // harness sent) belongs on the text path.
        if (pending.dispatched) {
            const own = input.key_encode.windowsKeyOwnText(
                pending.event.keycode,
                text,
            );
            return if (own) .drop_own else .paste;
        }

        // Don't attach C0 control characters: WM_CHAR delivers
        // the raw byte (e.g. 0x03 for Ctrl+C) but the key encoder
        // wants the printable character. Mirrors GTK — except
        // plain Ctrl+letter, which is recovered below: the
        // recovered letter is the layout's own translation for
        // Latin-alphabet layouts, so the letter it encodes is
        // authoritative and the encoders then follow the active
        // layout. A layout whose unshifted key types a non-ASCII
        // letter keeps the logical-key fallback.
        const is_c0 = text.len == 1 and (text[0] < 0x20 or text[0] == 0x7f);

        var event = pending.event;

        if (!is_c0) {
            const copy_len: usize = @min(text.len, buffer.len - 1);

            // Buffer lives outside the optional so the text
            // survives setting pending_key to null (Zig poisons
            // optional payloads in debug builds).
            @memcpy(buffer[0..copy_len], text[0..copy_len]);
            buffer[copy_len] = 0;

            event.text = buffer[0..copy_len :0];

            // The text is the translation of this key, so the
            // mods the KeyDown carried to produce it were
            // consumed, not held as binding modifiers. Windows
            // reports no consumed-modifier set to read (GTK reads
            // xkb's, macOS derives one from the translation
            // modifiers), so it is derived here, where the text
            // proves it: see windowsConsumedModsForText.
            event.consumed_mods = input.key_encode.windowsConsumedModsForText(
                event.mods,
                event.consumed_mods,
            );
        } else if (input.key_encode.windowsCtrlLetter(
            event.keycode,
            event.unshifted_codepoint,
            text,
            event.mods,
        )) |letter| {
            // Buffer lives outside the optional so the text
            // survives setting pending_key to null, as above.
            buffer[0] = @intCast(letter);
            buffer[1] = 0;
            event.text = buffer[0..1 :0];
            event.unshifted_codepoint = letter;
        }

        return .{ .dispatch = event };
    }

    test "attachPendingKeyText: a plain key's text joins its buffered press" {
        // The seam's sequence, as the app runs it: the key I pressed with no
        // text, then "i" as the character it produces.
        var buffer: [128]u8 = @splat(0);
        const pending = PendingKey{ .event = .{
            .action = .press,
            .mods = .{},
            .consumed_mods = .{},
            .keycode = 0x17, // MapVirtualKey's scancode for I on a US layout
            .text = null,
            .unshifted_codepoint = 'i',
            .composing = false,
        } };

        const outcome = attachPendingKeyText(pending, "i", &buffer);
        try std.testing.expect(outcome == .dispatch);
        try std.testing.expectEqualStrings("i", outcome.dispatch.text.?);
        try std.testing.expectEqual(@as(u21, 'i'), outcome.dispatch.unshifted_codepoint);
        try std.testing.expectEqual(@as(u8, 0), buffer[1]);
    }

    test "attachPendingKeyText: a ctrl chord's control byte recovers the letter" {
        // Ctrl+I arrives as the key I with ctrl held, then the C0 byte 0x09.
        var buffer: [128]u8 = @splat(0);
        const pending = PendingKey{ .event = .{
            .action = .press,
            .mods = .{ .ctrl = true },
            .consumed_mods = .{},
            .keycode = 0x17,
            .text = null,
            .unshifted_codepoint = 'i',
            .composing = false,
        } };

        const outcome = attachPendingKeyText(pending, "\x09", &buffer);
        try std.testing.expect(outcome == .dispatch);
        try std.testing.expectEqualStrings("i", outcome.dispatch.text.?);
        try std.testing.expectEqual(@as(u21, 'i'), outcome.dispatch.unshifted_codepoint);
    }

    test "attachPendingKeyText: a control byte that recovers no letter dispatches the key alone" {
        // The original fall-through: Enter with a carriage return recovers no
        // letter, so the buffered key is dispatched exactly as it was.
        var buffer: [128]u8 = @splat(0);
        const pending = PendingKey{ .event = .{
            .action = .press,
            .mods = .{},
            .consumed_mods = .{},
            .keycode = 0x1C, // Enter
            .text = null,
            .unshifted_codepoint = 0,
            .composing = false,
        } };

        const outcome = attachPendingKeyText(pending, "\x0d", &buffer);
        try std.testing.expect(outcome == .dispatch);
        try std.testing.expect(outcome.dispatch.text == null);
    }

    test "attachPendingKeyText: a dispatched key's own late character is dropped, other text is not" {
        var buffer: [128]u8 = @splat(0);
        const escape = PendingKey{ .event = .{
            .action = .press,
            .mods = .{},
            .consumed_mods = .{},
            .keycode = 0x01, // Escape
            .text = null,
            .unshifted_codepoint = 0,
            .composing = false,
        }, .dispatched = true };

        try std.testing.expect(attachPendingKeyText(escape, "\x1b", &buffer) == .drop_own);
        try std.testing.expect(attachPendingKeyText(escape, "x", &buffer) == .paste);
    }

    /// Paste explicit text into the surface as if it came from the
    /// clipboard, regardless of the actual clipboard contents. Unlike
    /// textCallback, this honors paste protection: unsafe text routes
    /// through the confirm_read_clipboard callback before it is sent.
    pub fn pasteText(self: *Surface, text: [:0]const u8) void {
        if (text.len == 0) return;

        // The request state must be heap allocated because it outlives
        // this call if confirmation is required. completeClipboardRequest
        // takes ownership of it in every path.
        const alloc = self.app.core_app.alloc;
        const state = alloc.create(apprt.ClipboardRequest) catch |err| {
            log.err("error allocating paste request err={}", .{err});
            return;
        };
        state.* = .{ .paste = .standard };

        const contents = [_]CAPI.ClipboardContent{.{
            .mime = "text/plain",
            .data = text.ptr,
            .len = text.len,
        }};
        self.completeClipboardRequest(&.{
            .contents = &contents,
            .contents_len = contents.len,
            .available = null,
            .available_len = 0,
            .confirmed = false,
            .remember = false,
        }, state);
    }

    pub fn focusCallback(self: *Surface, focused: bool) void {
        // Flush any buffered key event on focus loss so it isn't
        // silently dropped (e.g. user presses a key then Alt-Tabs
        // before WM_CHAR arrives).
        if (!focused) self.flushPendingKey();

        self.core_surface.focusCallback(focused) catch |err| {
            log.err("error in focus callback err={}", .{err});
            return;
        };
    }

    pub fn occlusionCallback(self: *Surface, visible: bool) void {
        self.core_surface.occlusionCallback(visible) catch |err| {
            log.err("error in occlusion callback err={}", .{err});
            return;
        };
    }

    pub fn idleCallback(self: *Surface, idle: bool) void {
        self.core_surface.idleCallback(idle) catch |err| {
            log.err("error in idle callback err={}", .{err});
            return;
        };
    }

    fn queueInspectorRender(self: *Surface) void {
        _ = self.app.performAction(
            .{ .surface = &self.core_surface },
            .render_inspector,
            {},
        ) catch |err| {
            log.err("error rendering the inspector err={}", .{err});
            return;
        };
    }

    pub fn newSurfaceOptions(self: *const Surface, context: apprt.surface.NewSurfaceContext) apprt.Surface.Options {
        const font_size: f32 = font_size: {
            if (!self.app.config.@"window-inherit-font-size") break :font_size 0;
            break :font_size self.core_surface.font_size.points;
        };

        const working_directory: ?[*:0]const u8 = wd: {
            if (!apprt.surface.shouldInheritWorkingDirectory(context, &self.app.config)) break :wd null;
            const alloc = self.app.core_app.alloc;
            const cwd = self.core_surface.pwd(alloc) catch null orelse break :wd null;
            defer alloc.free(cwd);
            break :wd apprt.surface.dupeInheritedPwd(alloc, cwd);
        };

        return .{
            .font_size = font_size,
            .working_directory = working_directory,
            .context = context,
        };
    }

    pub fn defaultTermioEnv(self: *const Surface) !std.process.Environ.Map {
        var env = try global.environMap();
        errdefer env.deinit();

        // Windows: like a Windows Terminal tab, a new terminal starts from
        // the environment a fresh logon gives this user, read now, not from
        // the environment Wintty was launched with (`reload-env`).
        if (comptime builtin.target.os.tag == .windows) {
            if (self.app.config.@"reload-env") {
                const pane = internal_os.windows_logon_env.paneEnv(env.allocator, &env) catch |err| {
                    log.warn("fresh logon environment unavailable, using the app's err={}", .{err});
                    return env;
                };
                env.deinit();
                return pane;
            }
            // reload-env = false: the app's own environment, minus the app's
            // private NO_COLOR note, which is not the terminal's business.
            _ = env.orderedRemove(internal_os.windows_logon_env.no_color_stripped);
        }

        if (comptime builtin.target.os.tag.isDarwin()) {
            if (env.get("__XCODE_BUILT_PRODUCTS_DIR_PATHS") != null) {
                _ = env.orderedRemove("__XCODE_BUILT_PRODUCTS_DIR_PATHS");
                _ = env.orderedRemove("__XPC_DYLD_LIBRARY_PATH");
                _ = env.orderedRemove("DYLD_FRAMEWORK_PATH");
                _ = env.orderedRemove("DYLD_INSERT_LIBRARIES");
                _ = env.orderedRemove("DYLD_LIBRARY_PATH");
                _ = env.orderedRemove("LD_LIBRARY_PATH");
                _ = env.orderedRemove("SECURITYSESSIONID");
                _ = env.orderedRemove("XPC_SERVICE_NAME");
            }

            // Remove this so that running `ghostty` within Ghostty works.
            _ = env.orderedRemove("GHOSTTY_MAC_LAUNCH_SOURCE");

            // If we were launched from the desktop then we want to
            // remove the LANGUAGE env var so that we don't inherit
            // our translation settings for Ghostty. If we aren't from
            // the desktop then we didn't set our LANGUAGE var so we
            // don't need to remove it.
            if (internal_os.launchedFromDesktop()) _ = env.orderedRemove("LANGUAGE");
        }

        return env;
    }

    /// The cursor position from the host directly is in screen coordinates but
    /// all our interface works in pixels.
    fn cursorPosToPixels(self: *const Surface, pos: apprt.CursorPos) !apprt.CursorPos {
        const scale = try self.getContentScale();
        return .{ .x = pos.x * scale.x, .y = pos.y * scale.y };
    }

    pub fn renderDeviceOptions(self: *const Surface) !renderer.Device.Options {
        // The Metal renderer currently does not have any options
        _ = self;
        return .{};
    }
};

/// Inspector is the state required for the terminal inspector. A terminal
/// inspector is 1:1 with a Surface.
pub const Inspector = struct {
    const cimgui = @import("dcimgui");

    surface: *Surface,
    ig_ctx: *cimgui.c.ImGuiContext,
    backend: ?Backend = null,
    content_scale: f64 = 1,

    /// User-controlled zoom for the inspector UI (font + spacing), adjusted
    /// with Ctrl++/Ctrl+- (and Ctrl+0 to reset). Multiplies on top of the
    /// platform content scale.
    ui_scale: f64 = 1,

    /// Our previous instant used to calculate delta time for animations.
    instant: ?std.Io.Timestamp = null,

    /// SRV descriptor heap backing the imgui font atlas for the DirectX12
    /// backend (Windows only). Owned here so its address stays stable for
    /// imgui's descriptor callbacks.
    dx12_heap: if (builtin.target.os.tag == .windows) ?dx12_imgui.SrvHeap else void =
        if (builtin.target.os.tag == .windows) null else {},

    /// Owned DX12 swap chain + present loop for the inspector window.
    dx12_surface: if (builtin.target.os.tag == .windows) ?*dx12_inspector_surface.State else void =
        if (builtin.target.os.tag == .windows) null else {},

    const Backend = enum {
        metal,
        directx12,

        pub fn deinit(self: Backend) void {
            switch (self) {
                .metal => if (builtin.target.os.tag.isDarwin()) cimgui.ImGui_ImplMetal_Shutdown(),
                .directx12 => if (builtin.target.os.tag == .windows) dx12_imgui.shutdown(),
            }
        }
    };

    pub fn init(surface: *Surface) !Inspector {
        const ig_ctx = cimgui.c.ImGui_CreateContext(null) orelse return error.OutOfMemory;
        errdefer cimgui.c.ImGui_DestroyContext(ig_ctx);
        cimgui.c.ImGui_SetCurrentContext(ig_ctx);
        const io: *cimgui.c.ImGuiIO = cimgui.c.ImGui_GetIO();
        io.BackendPlatformName = "ghostty_embedded";

        // Setup our core inspector
        CoreInspector.setup();
        surface.core_surface.activateInspector() catch |err| {
            log.err("failed to activate inspector err={}", .{err});
        };

        return .{
            .surface = surface,
            .ig_ctx = ig_ctx,
        };
    }

    pub fn deinit(self: *Inspector) void {
        self.surface.core_surface.deactivateInspector();
        cimgui.c.ImGui_SetCurrentContext(self.ig_ctx);
        self.shutdownDirectX12Surface();
        if (self.backend) |v| v.deinit();
        self.deinitDx12Heap();
        cimgui.c.ImGui_DestroyContext(self.ig_ctx);
    }

    /// Queue a render for the next frame.
    pub fn queueRender(self: *Inspector) void {
        self.surface.queueInspectorRender();
    }

    /// Initialize the inspector for a metal backend.
    pub fn initMetal(self: *Inspector, device: objc.Object) bool {
        defer device.msgSend(void, objc.sel("release"), .{});
        cimgui.c.ImGui_SetCurrentContext(self.ig_ctx);

        if (self.backend) |v| {
            v.deinit();
            self.backend = null;
        }

        if (!cimgui.ImGui_ImplMetal_Init(device.value)) {
            log.warn("failed to initialize metal backend", .{});
            return false;
        }
        self.backend = .metal;

        log.debug("initialized metal backend", .{});
        return true;
    }

    pub fn renderMetal(
        self: *Inspector,
        command_buffer: objc.Object,
        desc: objc.Object,
    ) !void {
        defer {
            command_buffer.msgSend(void, objc.sel("release"), .{});
            desc.msgSend(void, objc.sel("release"), .{});
        }
        assert(self.backend == .metal);
        //log.debug("render", .{});

        // Setup our imgui frame. We need to render multiple frames to ensure
        // ImGui completes all its state processing. I don't know how to fix
        // this.
        for (0..2) |_| {
            cimgui.ImGui_ImplMetal_NewFrame(desc.value);
            try self.newFrame();
            cimgui.c.ImGui_NewFrame();

            // Build our UI
            render: {
                const surface = &self.surface.core_surface;
                const inspector = surface.inspector orelse break :render;
                inspector.render(surface);
            }

            // Render
            cimgui.c.ImGui_Render();
        }

        // MTLRenderCommandEncoder
        const encoder = command_buffer.msgSend(
            objc.Object,
            objc.sel("renderCommandEncoderWithDescriptor:"),
            .{desc.value},
        );
        defer encoder.msgSend(void, objc.sel("endEncoding"), .{});
        cimgui.ImGui_ImplMetal_RenderDrawData(
            cimgui.c.ImGui_GetDrawData(),
            command_buffer.value,
            encoder.value,
        );
    }

    /// Release the DirectX12 SRV heap if one is allocated. No-op off Windows.
    fn deinitDx12Heap(self: *Inspector) void {
        if (comptime builtin.target.os.tag != .windows) return;
        if (self.dx12_heap) |*h| {
            h.deinit();
            self.dx12_heap = null;
        }
    }

    /// Initialize the inspector for a DirectX12 backend. `device` and
    /// `command_queue` are `ID3D12Device`/`ID3D12CommandQueue` pointers from
    /// the host's inspector window; `rtv_format` is its swap chain's
    /// DXGI_FORMAT. Returns false on non-Windows or on failure.
    pub fn initDirectX12(
        self: *Inspector,
        device: *anyopaque,
        command_queue: *anyopaque,
        num_frames: u32,
        rtv_format: u32,
    ) bool {
        if (comptime builtin.target.os.tag != .windows) return false;

        cimgui.c.ImGui_SetCurrentContext(self.ig_ctx);

        if (self.backend) |v| {
            v.deinit();
            self.backend = null;
        }
        self.deinitDx12Heap();

        const d3d12 = @import("../renderer/directx12/d3d12.zig");
        const dev: *d3d12.ID3D12Device = @ptrCast(@alignCast(device));
        const queue: *d3d12.ID3D12CommandQueue = @ptrCast(@alignCast(command_queue));

        self.dx12_heap = dx12_imgui.createHeap(dev) catch {
            log.warn("failed to create inspector dx12 srv heap", .{});
            return false;
        };
        if (!dx12_imgui.init(dev, queue, num_frames, rtv_format, &self.dx12_heap.?)) {
            log.warn("failed to initialize directx12 backend", .{});
            self.deinitDx12Heap();
            return false;
        }
        self.backend = .directx12;

        log.debug("initialized directx12 backend", .{});
        return true;
    }

    pub fn renderDirectX12(self: *Inspector, command_list: *anyopaque) !void {
        if (comptime builtin.target.os.tag != .windows) return;
        // The host should only call this after a successful init; bail
        // cleanly rather than unwrap a null heap if that invariant breaks.
        if (self.backend != .directx12) return;

        cimgui.c.ImGui_SetCurrentContext(self.ig_ctx);

        // Render multiple frames to ensure ImGui completes its state
        // processing, matching the Metal backend.
        for (0..2) |_| {
            dx12_imgui.newFrame();
            try self.newFrame();
            cimgui.c.ImGui_NewFrame();

            render: {
                const surface = &self.surface.core_surface;
                const inspector = surface.inspector orelse break :render;
                inspector.render(surface);
            }

            cimgui.c.ImGui_Render();
        }

        const d3d12 = @import("../renderer/directx12/d3d12.zig");
        dx12_imgui.renderDrawData(
            cimgui.c.ImGui_GetDrawData(),
            @as(*d3d12.ID3D12GraphicsCommandList, @ptrCast(@alignCast(command_list))),
            &self.dx12_heap.?,
        );
    }

    /// Initialize the inspector's owned DX12 swap chain bound to a WinUI
    /// SwapChainPanel. Returns false on failure.
    pub fn initDirectX12Surface(
        self: *Inspector,
        panel: *anyopaque,
        width: u32,
        height: u32,
    ) bool {
        if (comptime builtin.target.os.tag != .windows) return false;

        self.shutdownDirectX12Surface();

        const dxgi = @import("../renderer/directx12/dxgi.zig");
        const panel_native: *dxgi.ISwapChainPanelNative = @ptrCast(@alignCast(panel));

        var surface = dx12_inspector_surface.State.init(
            panel_native,
            width,
            height,
        ) catch |err| {
            log.warn("inspector dx12 surface init failed: {}", .{err});
            return false;
        };

        const alloc = self.surface.app.core_app.alloc;
        const ptr = alloc.create(dx12_inspector_surface.State) catch {
            surface.deinit();
            return false;
        };
        ptr.* = surface;
        self.dx12_surface = ptr;

        const dev = &ptr.dev;
        const rtv_format: u32 = @backingInt(dxgi.DXGI_FORMAT.B8G8R8A8_UNORM);
        if (!self.initDirectX12(
            @ptrCast(dev.device),
            @ptrCast(dev.command_queue),
            @import("../renderer/directx12/device.zig").frame_count,
            rtv_format,
        )) {
            self.shutdownDirectX12Surface();
            return false;
        }

        log.debug("initialized inspector dx12 surface backend", .{});
        return true;
    }

    pub fn presentDirectX12Surface(self: *Inspector) void {
        if (comptime builtin.target.os.tag != .windows) return;
        const surface = self.dx12_surface orelse return;
        if (self.backend != .directx12) return;

        const frame = surface.beginPresentFrame() catch |err| {
            log.err("inspector beginPresentFrame failed: {}", .{err});
            return;
        };

        self.renderDirectX12(@ptrCast(frame.command_list)) catch |err| {
            log.err("error rendering inspector err={}", .{err});
            // Still end the frame so the back buffer returns to PRESENT.
        };

        var target = frame.target;
        surface.endPresentFrame(frame.frame_idx, &target, frame.command_list) catch |err| {
            log.err("inspector endPresentFrame failed: {}", .{err});
        };
    }

    pub fn resizeDirectX12Surface(self: *Inspector, width: u32, height: u32) void {
        if (comptime builtin.target.os.tag != .windows) return;
        const surface = self.dx12_surface orelse return;
        surface.resize(width, height) catch |err| {
            log.err("inspector dx12 surface resize failed: {}", .{err});
        };
    }

    pub fn shutdownDirectX12Surface(self: *Inspector) void {
        if (comptime builtin.target.os.tag != .windows) return;
        const surface = self.dx12_surface orelse return;

        if (self.backend) |v| {
            v.deinit();
            self.backend = null;
        }
        self.deinitDx12Heap();

        surface.deinit();
        self.surface.app.core_app.alloc.destroy(surface);
        self.dx12_surface = null;
    }

    pub fn updateContentScale(self: *Inspector, x: f64, y: f64) void {
        _ = y;

        // Cache our scale because we use it for cursor position calculations.
        self.content_scale = x;
        self.applyScale();
    }

    /// (Re)build the imgui style from defaults and apply the effective scale.
    /// Spacing/padding scale with content_scale * ui_scale; the font scales
    /// with ui_scale via FontScaleMain (the imgui 1.92 font zoom factor).
    fn applyScale(self: *Inspector) void {
        cimgui.c.ImGui_SetCurrentContext(self.ig_ctx);

        // Setup a new style and scale it appropriately. We must use the
        // ImGuiStyle constructor to get proper default values (e.g.,
        // CurveTessellationTol) rather than zero-initialized values.
        var style: cimgui.c.ImGuiStyle = undefined;
        cimgui.ext.ImGuiStyle_ImGuiStyle(&style);
        cimgui.c.ImGuiStyle_ScaleAllSizes(
            &style,
            @floatCast(self.content_scale * self.ui_scale),
        );
        style.FontScaleMain = @floatCast(self.ui_scale);
        const active_style = cimgui.c.ImGui_GetStyle();
        active_style.* = style;
    }

    /// Multiply the user zoom by `factor` (e.g. 1.1 to zoom in, 1/1.1 to
    /// zoom out), clamped to a sane range, and re-apply the style.
    pub fn zoomBy(self: *Inspector, factor: f64) void {
        self.ui_scale = std.math.clamp(self.ui_scale * factor, 0.5, 3.0);
        self.applyScale();
        self.queueRender();
    }

    /// Reset the user zoom to 1.0.
    pub fn zoomReset(self: *Inspector) void {
        self.ui_scale = 1;
        self.applyScale();
        self.queueRender();
    }

    pub fn updateSize(self: *Inspector, width: u32, height: u32) void {
        cimgui.c.ImGui_SetCurrentContext(self.ig_ctx);
        const io: *cimgui.c.ImGuiIO = cimgui.c.ImGui_GetIO();
        io.DisplaySize = .{ .x = @floatFromInt(width), .y = @floatFromInt(height) };
    }

    pub fn mouseButtonCallback(
        self: *Inspector,
        action: input.MouseButtonState,
        button: input.MouseButton,
        mods: input.Mods,
    ) void {
        _ = mods;

        self.queueRender();
        cimgui.c.ImGui_SetCurrentContext(self.ig_ctx);
        const io: *cimgui.c.ImGuiIO = cimgui.c.ImGui_GetIO();

        const imgui_button = switch (button) {
            .left => cimgui.c.ImGuiMouseButton_Left,
            .middle => cimgui.c.ImGuiMouseButton_Middle,
            .right => cimgui.c.ImGuiMouseButton_Right,
            else => return, // unsupported
        };

        cimgui.c.ImGuiIO_AddMouseButtonEvent(io, imgui_button, action == .press);
    }

    pub fn scrollCallback(
        self: *Inspector,
        xoff: f64,
        yoff: f64,
        mods: input.ScrollMods,
    ) void {
        self.queueRender();
        cimgui.c.ImGui_SetCurrentContext(self.ig_ctx);
        const io: *cimgui.c.ImGuiIO = cimgui.c.ImGui_GetIO();

        // For precision scrolling (trackpads), the values are in pixels which
        // scroll way too fast. Scale them down to approximate discrete wheel
        // notches. imgui expects 1.0 to scroll ~5 lines of text.
        const scale: f64 = if (mods.precision) 0.1 else 1.0;
        cimgui.c.ImGuiIO_AddMouseWheelEvent(
            io,
            @floatCast(xoff * scale),
            @floatCast(yoff * scale),
        );
    }

    pub fn cursorPosCallback(self: *Inspector, x: f64, y: f64) void {
        self.queueRender();
        cimgui.c.ImGui_SetCurrentContext(self.ig_ctx);
        const io: *cimgui.c.ImGuiIO = cimgui.c.ImGui_GetIO();
        cimgui.c.ImGuiIO_AddMousePosEvent(
            io,
            @floatCast(x * self.content_scale),
            @floatCast(y * self.content_scale),
        );
    }

    pub fn focusCallback(self: *Inspector, focused: bool) void {
        self.queueRender();
        cimgui.c.ImGui_SetCurrentContext(self.ig_ctx);
        const io: *cimgui.c.ImGuiIO = cimgui.c.ImGui_GetIO();
        cimgui.c.ImGuiIO_AddFocusEvent(io, focused);
    }

    pub fn textCallback(self: *Inspector, text: [:0]const u8) void {
        self.queueRender();
        cimgui.c.ImGui_SetCurrentContext(self.ig_ctx);
        const io: *cimgui.c.ImGuiIO = cimgui.c.ImGui_GetIO();
        cimgui.c.ImGuiIO_AddInputCharactersUTF8(io, text.ptr);
    }

    pub fn keyCallback(
        self: *Inspector,
        action: input.Action,
        key: input.Key,
        mods: input.Mods,
    ) !void {
        self.queueRender();
        cimgui.c.ImGui_SetCurrentContext(self.ig_ctx);
        const io: *cimgui.c.ImGuiIO = cimgui.c.ImGui_GetIO();

        // Update all our modifiers
        cimgui.c.ImGuiIO_AddKeyEvent(io, cimgui.c.ImGuiKey_LeftShift, mods.shift);
        cimgui.c.ImGuiIO_AddKeyEvent(io, cimgui.c.ImGuiKey_LeftCtrl, mods.ctrl);
        cimgui.c.ImGuiIO_AddKeyEvent(io, cimgui.c.ImGuiKey_LeftAlt, mods.alt);
        cimgui.c.ImGuiIO_AddKeyEvent(io, cimgui.c.ImGuiKey_LeftSuper, mods.super);

        // Send our keypress
        if (imgui_keys.imguiKey(key)) |imgui_key| {
            cimgui.c.ImGuiIO_AddKeyEvent(
                io,
                imgui_key,
                action == .press or action == .repeat,
            );
        }
    }

    fn newFrame(self: *Inspector) !void {
        const io: *cimgui.c.ImGuiIO = cimgui.c.ImGui_GetIO();

        // Determine our delta time
        const now: std.Io.Timestamp = .now(global.io(), .awake);
        io.DeltaTime = if (self.instant) |prev| delta: {
            const since_ns: f64 = @floatFromInt(prev.durationTo(now).toNanoseconds());
            const ns_per_s: f64 = @floatFromInt(std.time.ns_per_s);
            const since_s: f32 = @floatCast(since_ns / ns_per_s);
            break :delta @max(0.00001, since_s);
        } else (1.0 / 60.0);
        self.instant = now;
    }
};

// C API
pub const CAPI = struct {
    /// This is the same as Surface.KeyEvent but this is the raw C API version.
    const KeyEvent = extern struct {
        action: input.Action,
        mods: c_int,
        consumed_mods: c_int,
        keycode: u32,
        text: ?[*:0]const u8,
        unshifted_codepoint: u32,
        composing: bool,

        /// Convert to Zig key event.
        fn keyEvent(self: KeyEvent) App.KeyEvent {
            return .{
                .action = self.action,
                .mods = @bitCast(@as(
                    input.Mods.Backing,
                    @truncate(@as(c_uint, @bitCast(self.mods))),
                )),
                .consumed_mods = @bitCast(@as(
                    input.Mods.Backing,
                    @truncate(@as(c_uint, @bitCast(self.consumed_mods))),
                )),
                .keycode = self.keycode,
                .text = if (self.text) |ptr| std.mem.sliceTo(ptr, 0) else null,
                .unshifted_codepoint = if (self.unshifted_codepoint != 0)
                    self.unshifted_codepoint
                else
                    unshiftedCodepointFromKeycode(self.keycode),
                .composing = self.composing,
            };
        }

        /// Derive the unshifted codepoint from a Win32 scancode via
        /// MapVirtualKeyW (scancode -> VK -> base character). Returns
        /// 0 on non-Windows.
        fn unshiftedCodepointFromKeycode(keycode: u32) u32 {
            if (comptime builtin.target.os.tag != .windows) return 0;

            const win32 = struct {
                const MAPVK_VSC_TO_VK_EX = 3;
                const MAPVK_VK_TO_CHAR = 2;
                extern "user32" fn MapVirtualKeyW(uCode: u32, uMapType: u32) callconv(.winapi) u32;
            };

            // Extended keys have 0xE000 prefix in our scancode
            // encoding. MapVirtualKeyW expects the raw scancode
            // with the extended bit in the high byte (0xE0xx).
            const vk = win32.MapVirtualKeyW(keycode, win32.MAPVK_VSC_TO_VK_EX);
            if (vk == 0) return 0;

            // Bit 31 set means dead key -- mask it off.
            var ch = win32.MapVirtualKeyW(vk, win32.MAPVK_VK_TO_CHAR) & 0x7FFFFFFF;

            // Lowercase A-Z to match the unshifted physical key.
            if (ch >= 'A' and ch <= 'Z') ch = ch - 'A' + 'a';

            return ch;
        }
    };

    const SurfaceSize = extern struct {
        columns: u16,
        rows: u16,
        width_px: u32,
        height_px: u32,
        cell_width_px: u32,
        cell_height_px: u32,
    };

    // ghostty_clipboard_content_s
    //
    // One representation of clipboard contents. The data is binary-safe
    // and its length is explicit; it is not sentinel-terminated.
    const ClipboardContent = extern struct {
        mime: [*:0]const u8,
        data: [*]const u8,
        len: usize,
    };

    // ghostty_clipboard_complete_s
    //
    // The payload for completing a clipboard read request. See
    // Surface.CompleteClipboard for the field documentation.
    const ClipboardComplete = extern struct {
        contents: ?[*]const ClipboardContent,
        contents_len: usize,
        available: ?[*]const [*:0]const u8,
        available_len: usize,
        confirmed: bool,
        remember: bool,
    };

    // ghostty_clipboard_confirm_s
    //
    // The payload of a clipboard read confirmation request: the
    // would-be completion contents plus the information shown in the
    // permission prompt. All memory is borrowed for the duration of
    // the confirm_read_clipboard callback.
    const ClipboardConfirm = extern struct {
        contents: ?[*]const ClipboardContent,
        contents_len: usize,
        available: ?[*]const [*:0]const u8,
        available_len: usize,

        /// The human friendly name of the requesting program for the
        /// prompt, null when the protocol doesn't carry one.
        name: ?[*:0]const u8,

        /// True when the user's decision may be remembered as a
        /// session grant, reported back through the completion's
        /// remember field.
        can_remember: bool,
    };

    // ghostty_text_s
    const Text = extern struct {
        tl_px_x: f64,
        tl_px_y: f64,
        offset_start: u32,
        offset_len: u32,
        text: ?[*:0]const u8,
        text_len: usize,

        pub fn deinit(self: *Text) void {
            if (self.text) |ptr| {
                global.alloc().free(ptr[0..self.text_len :0]);
            }
        }
    };

    // Matches ghostty_config_color_s: separate r/g/b components (not a packed
    // value) for C-friendliness, consistent with the rest of the C API.
    const Color = extern struct {
        r: u8,
        g: u8,
        b: u8,

        fn from(rgb: terminal.color.RGB) Color {
            return .{ .r = rgb.r, .g = rgb.g, .b = rgb.b };
        }
    };

    // ghostty_cell_s: one resolved cell.
    const CellEntry = extern struct {
        codepoint: u32,
        fg: Color,
        bg: Color,
    };

    // ghostty_cells_s: the viewport as row-major resolved cells.
    const Cells = extern struct {
        cells: ?[*]CellEntry = null,
        rows: u16 = 0,
        cols: u16 = 0,

        /// Cursor position in VIEWPORT coordinates (0-based, y down).
        /// Meaningful only when `cursor_in_viewport` is true.
        ///
        /// The cursor rides along with the cells rather than having its own
        /// accessor so that both are resolved under a single hold of the
        /// renderer mutex. A separate call would let a caller pair a cursor
        /// from one frame with cells from another.
        cursor_row: u16 = 0,
        cursor_col: u16 = 0,

        /// False when the cursor is not on screen. The viewport only ever
        /// scrolls UP into scrollback and the cursor always lives in the
        /// active area, so this means the cursor is BELOW the viewport.
        cursor_in_viewport: bool = false,

        pub fn deinit(self: *Cells) void {
            if (self.cells) |ptr| {
                const len: usize = @as(usize, self.rows) * @as(usize, self.cols);
                global.alloc().free(ptr[0..len]);
                self.cells = null;
            }
        }
    };

    // ghostty_point_s
    const Point = extern struct {
        tag: Tag,
        coord_tag: CoordTag,
        x: u32,
        y: u32,

        const Tag = enum(c_int) {
            active = 0,
            viewport = 1,
            screen = 2,
            history = 3,
        };

        const CoordTag = enum(c_int) {
            exact = 0,
            top_left = 1,
            bottom_right = 2,
        };

        fn pin(
            self: Point,
            screen: *const terminal.Screen,
        ) ?terminal.Pin {
            // The core point tag.
            const tag: terminal.point.Tag = switch (self.tag) {
                inline else => |tag| @field(
                    terminal.point.Tag,
                    @tagName(tag),
                ),
            };

            // Columns are the same width in every point space, so unlike
            // y this clamp cannot pick the wrong row. PageList.pin would
            // reject an out of range x on its own; clamping instead
            // answers with the last column, which is what the selection
            // callers who pass a "to the end of the line" x want.
            const clamped_x = @min(self.x, screen.pages.cols -| 1);

            return switch (self.coord_tag) {
                // Exact coordinates require a specific pin.
                .exact => exact: {
                    const pt_x = std.math.cast(
                        terminal.size.CellCountInt,
                        clamped_x,
                    ) orelse std.math.maxInt(terminal.size.CellCountInt);

                    const pt: terminal.Point = switch (tag) {
                        inline else => |v| @unionInit(
                            terminal.Point,
                            @tagName(v),
                            .{
                                .x = pt_x,
                                // Only the active and viewport spaces are
                                // bounded by the screen height. Screen and
                                // history run the full length of the
                                // pagelist, and PageList.pin already
                                // rejects a y past its end, so clamping
                                // them would answer with the wrong row.
                                .y = switch (v) {
                                    .active,
                                    .viewport,
                                    => @min(self.y, screen.pages.rows -| 1),

                                    .screen,
                                    .history,
                                    => self.y,
                                },
                            },
                        ),
                    };

                    break :exact screen.pages.pin(pt) orelse null;
                },

                .top_left => screen.pages.getTopLeft(tag),

                .bottom_right => screen.pages.getBottomRight(tag),
            };
        }
    };

    // ghostty_selection_s
    const Selection = extern struct {
        tl: Point,
        br: Point,
        rectangle: bool,

        fn core(
            self: Selection,
            screen: *const terminal.Screen,
        ) ?terminal.Selection {
            return .{
                .bounds = .{ .untracked = .{
                    .start = self.tl.pin(screen) orelse return null,
                    .end = self.br.pin(screen) orelse return null,
                } },
                .rectangle = self.rectangle,
            };
        }
    };

    // Reference the conditional exports based on target platform
    // so they're included in the C API.
    comptime {
        if (builtin.target.os.tag.isDarwin()) {
            _ = Darwin;
        }
        if (builtin.target.os.tag == .windows) {
            _ = Windows;
        }
    }

    /// Block until the crash reporter is armed, or until `timeout_ms`
    /// elapses. Returns true when it is armed.
    ///
    /// For deliberate crash triggers. The reporter initialises on its own
    /// thread, so a trigger fired straight after ghostty_init can beat the
    /// handler into place and produce no report, which reads as "this class
    /// cannot be captured" when the truth is "nobody was listening yet".
    /// Callers must not infer readiness from the database directory: sentry
    /// creates it during init, before the handler exists, and it outlives the
    /// process.
    export fn ghostty_crash_wait_ready(timeout_ms: u32) bool {
        return crash.sentry.waitReady(timeout_ms);
    }

    /// Create a new app.
    export fn ghostty_app_new(
        opts: *const apprt.runtime.App.Options,
        config: *const Config,
    ) ?*App {
        return app_new_(opts, config) catch |err| {
            log.err("error initializing app err={}", .{err});
            return null;
        };
    }

    fn app_new_(
        opts: *const apprt.runtime.App.Options,
        config: *const Config,
    ) !*App {
        const core_app = try CoreApp.create(global.alloc());
        errdefer core_app.destroy();

        // Seed the core app's conditional state from the config it was
        // created with. The host may have already set a non-default color
        // scheme on `config` (ghostty_config_set_color_scheme) before this
        // call; without this, core_app starts at the `.{}` default (light)
        // and the host's first ghostty_app_set_color_scheme then sees a
        // change, triggering a needless soft config reload right after
        // startup.
        core_app.config_conditional_state = config._conditional_state;

        // Create our runtime app
        var app = try global.alloc().create(App);
        errdefer global.alloc().destroy(app);
        try app.init(core_app, config, opts.*);
        errdefer app.terminate();

        return app;
    }

    /// Tick the event loop. This should be called whenever the "wakeup"
    /// callback is invoked for the runtime.
    export fn ghostty_app_tick(v: *App) void {
        v.core_app.tick(v) catch |err| {
            log.err("error app tick err={}", .{err});
        };
    }

    /// Return the userdata associated with the app.
    export fn ghostty_app_userdata(v: *App) ?*anyopaque {
        return v.opts.userdata;
    }

    export fn ghostty_app_free(v: *App) void {
        const core_app = v.core_app;
        v.terminate();
        global.alloc().destroy(v);
        core_app.destroy();
    }

    /// Update the focused state of the app.
    export fn ghostty_app_set_focus(
        app: *App,
        focused: bool,
    ) void {
        app.focusEvent(focused);
    }

    /// Opt in to (or out of) the program status protocol (OSC 7501). See
    /// termio.program_status. The setting is process-wide: it describes
    /// the embedder, and a process has one. `app` may be NULL, so an
    /// embedder can decide before it has created its app.
    export fn ghostty_app_set_program_status(
        app: ?*App,
        enabled: bool,
    ) void {
        _ = app;
        termio.program_status.set(enabled);
    }

    /// Notify the app of a global keypress capture. This will return
    /// true if the key was captured by the app, in which case the caller
    /// should not process the key.
    export fn ghostty_app_key(
        app: *App,
        event: KeyEvent,
    ) bool {
        return app.keyEvent(.app, event.keyEvent()) catch |err| {
            log.warn("error processing key event err={}", .{err});
            return false;
        };
    }

    /// Returns true if the given key event would trigger a binding
    /// if it were sent to the surface right now. The "right now"
    /// is important because things like trigger sequences are only
    /// valid until the next key event.
    export fn ghostty_config_key_is_binding(
        config: *Config,
        event: KeyEvent,
    ) bool {
        const core_event = event.keyEvent().core() orelse {
            log.warn("error processing key event", .{});
            return false;
        };

        return config.keyEventIsBinding(core_event);
    }

    /// Notify the app that the keyboard was changed. This causes the
    /// keyboard layout to be reloaded from the OS.
    export fn ghostty_app_keyboard_changed(v: *App) void {
        v.reloadKeymap() catch |err| {
            log.err("error reloading keyboard map err={}", .{err});
            return;
        };
    }

    /// Open the configuration.
    export fn ghostty_app_open_config(v: *App) void {
        _ = v.performAction(.app, .open_config, .new_window) catch |err| {
            log.err("error reloading config err={}", .{err});
            return;
        };
    }

    /// Update the configuration to the provided config. This will propagate
    /// to all surfaces as well.
    export fn ghostty_app_update_config(
        v: *App,
        config: *const Config,
    ) void {
        v.core_app.updateConfig(v, config) catch |err| {
            log.err("error updating config err={}", .{err});
            return;
        };
    }

    /// Returns true if the app needs to confirm quitting.
    export fn ghostty_app_needs_confirm_quit(v: *App) bool {
        return v.core_app.needsConfirmQuit();
    }

    /// Returns true if the app has global keybinds.
    export fn ghostty_app_has_global_keybinds(v: *App) bool {
        return v.hasGlobalKeybinds();
    }

    /// Update the color scheme of the app.
    export fn ghostty_app_set_color_scheme(v: *App, scheme_raw: c_int) void {
        const scheme = std.enums.fromInt(apprt.ColorScheme, scheme_raw) orelse return;

        v.core_app.colorSchemeEvent(v, scheme) catch |err| {
            log.err("error setting color scheme err={}", .{err});
            return;
        };
    }

    /// Returns initial surface options.
    export fn ghostty_surface_config_new() apprt.Surface.Options {
        return .{};
    }

    /// Create a new surface as part of an app.
    export fn ghostty_surface_new(
        app: *App,
        opts: *const apprt.Surface.Options,
    ) ?*Surface {
        return surface_new_(app, opts) catch |err| {
            log.err("error initializing surface err={}", .{err});
            return null;
        };
    }

    fn surface_new_(
        app: *App,
        opts: *const apprt.Surface.Options,
    ) !*Surface {
        return try app.newSurface(opts.*);
    }

    export fn ghostty_surface_free(ptr: *Surface) void {
        ptr.app.closeSurface(ptr);
    }

    /// Returns the userdata associated with the surface.
    export fn ghostty_surface_userdata(surface: *Surface) ?*anyopaque {
        return surface.userdata;
    }

    /// Returns the app associated with a surface.
    export fn ghostty_surface_app(surface: *Surface) *App {
        return surface.app;
    }

    /// Returns the config to use for surfaces that inherit from this one.
    /// The caller owns the working directory in the returned config and
    /// releases it with ghostty_surface_free_inherited_config.
    export fn ghostty_surface_inherited_config(
        surface: *Surface,
        source: apprt.surface.NewSurfaceContext,
    ) Surface.Options {
        return surface.newSurfaceOptions(source);
    }

    /// Release the memory owned by a config from
    /// ghostty_surface_inherited_config. Calling it more than once on the
    /// same config, or on a config that carries no directory, is safe.
    ///
    /// No surface is needed to free the config: the copy came from the
    /// process-wide allocator, the same one every other C API allocation
    /// comes from, so a config stays releasable after the surface it was
    /// read from is gone.
    export fn ghostty_surface_free_inherited_config(
        config: *Surface.Options,
    ) void {
        apprt.surface.freeInheritedPwd(
            global.alloc(),
            &config.working_directory,
        );
    }

    /// Update the configuration to the provided config for only this surface.
    export fn ghostty_surface_update_config(
        surface: *Surface,
        config: *const Config,
    ) void {
        surface.core_surface.updateConfig(config) catch |err| {
            log.err("error updating config err={}", .{err});
            return;
        };
    }

    /// Swap this surface's per-surface custom shader override live. This is
    /// the same path a config reload takes (core_surface.updateConfig), so
    /// the renderer rebuilds its post-process pipeline while the grid,
    /// scrollback, and cursor are preserved: a preview can flip through
    /// shaders without ever resetting the terminal. A null or empty path
    /// clears the override (the surface renders with no custom shader).
    ///
    /// The override applies immediately only; a later app-level config
    /// update to this surface re-derives from the app config and drops it
    /// (the embedder re-applies on its next selection change).
    ///
    /// Returns false when the config could not be rebuilt (the surface
    /// keeps rendering with its current shader).
    export fn ghostty_surface_set_custom_shader(
        surface: *Surface,
        c_shader: ?[*:0]const u8,
    ) bool {
        const app = surface.app;

        // Shallow copy of the app config, the same base the surface was
        // created from, so every other setting keeps its current value.
        var config = app.config.shallowClone(app.core_app.alloc);
        defer config.deinit();

        // Replace (never extend) the custom-shader list with the override:
        // a preview surface shows exactly the selected shader, not the
        // configured list chained onto it. Arena memory, same pattern as
        // the creation-time override in Surface.init.
        var override: configpkg.RepeatablePath = .{};
        apply: {
            const c_path = c_shader orelse break :apply;
            const shader_path = std.mem.sliceTo(c_path, 0);
            if (shader_path.len == 0) break :apply;
            const maybe = configpkg.Path.parse(
                config.arenaAlloc(),
                shader_path,
            ) catch break :apply;
            const item = maybe orelse break :apply;
            override.value.append(config.arenaAlloc(), item) catch break :apply;
        }
        config.@"custom-shader" = override;

        surface.core_surface.updateConfig(&config) catch |err| {
            log.err("error updating custom shader err={}", .{err});
            return false;
        };
        return true;
    }

    /// Returns true if the surface needs to confirm quitting.
    export fn ghostty_surface_needs_confirm_quit(surface: *Surface) bool {
        return surface.core_surface.needsConfirmQuit();
    }

    /// Returns true if the surface process has exited.
    export fn ghostty_surface_process_exited(surface: *Surface) bool {
        return surface.core_surface.child_exited;
    }

    /// Whether this key event would restart the surface's armed exit
    /// offer: the same predicate `ghostty_surface_key` applies, over the
    /// same `ghostty_input_key_s`. An embedder that dispatches its own
    /// app-level chords asks this before consuming one, so a chord the
    /// exit notice named still reaches the surface. Asking the core
    /// (rather than re-deriving the match host-side) keeps the answer and
    /// the printed notice the same key on every layout: the physical key
    /// comes from the scancode table and the unshifted codepoint is
    /// backfilled from the scancode, exactly as a forwarded event is.
    export fn ghostty_surface_restart_offer_key(
        surface: *Surface,
        event: *const KeyEvent,
    ) bool {
        const core_event = event.keyEvent().core() orelse return false;
        return surface.core_surface.restartOfferKeyPressed(core_event);
    }

    /// Returns true if the surface has a selection.
    export fn ghostty_surface_has_selection(surface: *Surface) bool {
        return surface.core_surface.hasSelection();
    }

    /// Same as ghostty_surface_read_text but reads from the user selection,
    /// if any.
    export fn ghostty_surface_read_selection(
        surface: *Surface,
        result: *Text,
    ) bool {
        const core_surface = &surface.core_surface;
        // A dormant terminal is undefined until woken; these pull reads
        // serve background tabs (tab overview previews, UIA queries),
        // which are exactly the dormancy candidates. A failed wake
        // answers "nothing to read" rather than walking undefined memory.
        if (!core_surface.io.wakeIfDormant()) return false;
        core_surface.renderer_state.mutex.lockUncancelable(global.io());
        defer core_surface.renderer_state.mutex.unlock(global.io());

        // If we don't have a selection, do nothing.
        const core_sel = core_surface.io.terminal.screens.active.selection orelse return false;

        // Read the text from the selection.
        return readTextLocked(surface, core_sel, result);
    }

    /// Read some arbitrary text from the surface.
    ///
    /// This is an expensive operation so it shouldn't be called too
    /// often. We recommend that callers cache the result and throttle
    /// calls to this function.
    export fn ghostty_surface_read_text(
        surface: *Surface,
        sel: Selection,
        result: *Text,
    ) bool {
        // Wake-first: same dormancy rule as read_selection -- a failed
        // wake answers "nothing to read".
        if (!surface.core_surface.io.wakeIfDormant()) return false;
        surface.core_surface.renderer_state.mutex.lockUncancelable(global.io());
        defer surface.core_surface.renderer_state.mutex.unlock(global.io());

        const core_sel = sel.core(
            surface.core_surface.renderer_state.terminal.screens.active,
        ) orelse return false;

        return readTextLocked(surface, core_sel, result);
    }

    fn readTextLocked(
        surface: *Surface,
        core_sel: terminal.Selection,
        result: *Text,
    ) bool {
        const core_surface = &surface.core_surface;

        // Get our text directly from the core surface.
        const text = core_surface.dumpTextLocked(
            global.alloc(),
            core_sel,
        ) catch |err| {
            log.warn("error reading text err={}", .{err});
            return false;
        };

        const vp: CoreSurface.Text.Viewport = text.viewport orelse .{
            .tl_px_x = -1,
            .tl_px_y = -1,
            .offset_start = 0,
            .offset_len = 0,
        };

        result.* = .{
            .tl_px_x = vp.tl_px_x,
            .tl_px_y = vp.tl_px_y,
            .offset_start = vp.offset_start,
            .offset_len = vp.offset_len,
            .text = text.text.ptr,
            .text_len = text.text.len,
        };

        return true;
    }

    export fn ghostty_surface_free_text(_: *Surface, ptr: *Text) void {
        ptr.deinit();
    }

    /// Read the viewport cells with resolved colors. Used by the tab overview
    /// to render a colored preview. Expensive; callers should cache + throttle.
    export fn ghostty_surface_read_cells(
        surface: *Surface,
        result: *Cells,
    ) bool {
        const core_surface = &surface.core_surface;
        // Wake-first: the tab overview reads background tabs, the exact
        // surfaces dormancy targets; the read below walks their pages.
        if (!core_surface.io.wakeIfDormant()) return false;
        core_surface.renderer_state.mutex.lockUncancelable(global.io());
        defer core_surface.renderer_state.mutex.unlock(global.io());
        return readCellsLocked(core_surface, result) catch |err| {
            log.warn("error reading cells err={}", .{err});
            return false;
        };
    }

    fn readCellsLocked(core_surface: *CoreSurface, result: *Cells) !bool {
        const alloc = global.alloc();

        // Build a render state for the current viewport. This resolves cell
        // colors (palette, default fg/bg, reverse mode) the same way the
        // renderer does, so we don't reimplement color logic here.
        var state: terminal.RenderState = .empty;
        defer state.deinit(alloc);
        // wintty #1414: a READER update — it consumes no dirty state. A
        // plain update() cleared page/row/terminal dirty flags, so a
        // hover-read of a hidden tab stole the very dirt its re-show frame
        // needed: the pane then painted only its cursor until each row
        // changed again. A fresh reader state always takes the full-rebuild
        // path, so it does not need the dirty bits at all.
        try state.updateAsReader(alloc, core_surface.renderer_state.terminal);

        // Iterate the populated row_data: update() resizes it to exactly the
        // viewport height, so its length is the authoritative row count here
        // (using it instead of state.rows keeps the loop self-evidently in bounds).
        const row_data = state.row_data.slice();
        const row_cells = row_data.items(.cells);
        const rows: usize = row_cells.len;
        const cols: usize = state.cols;
        if (rows == 0 or cols == 0) return false;

        const out = try alloc.alloc(CellEntry, rows * cols);
        errdefer alloc.free(out);

        // resolveCell does the shared, bounds-clamped per-cell resolution.
        for (0..rows) |y| {
            for (0..cols) |x| {
                const resolved = state.resolveCell(x, y);
                out[y * cols + x] = .{
                    .codepoint = resolved.codepoint,
                    .fg = Color.from(resolved.fg),
                    .bg = Color.from(resolved.bg),
                };
            }
        }

        const cursor = cursorCell(state.cursor.viewport, rows, cols);

        result.* = .{
            .cells = out.ptr,
            .rows = @intCast(rows),
            .cols = @intCast(cols),
            .cursor_row = cursor.row,
            .cursor_col = cursor.col,
            .cursor_in_viewport = cursor.in_viewport,
        };
        return true;
    }

    /// Resolve the viewport cursor to the cell a reader should land on,
    /// clamped into a grid of `rows` x `cols`. The caller indexes the emitted
    /// cells with this, so it must never be out of range.
    fn cursorCell(
        viewport: ?terminal.RenderState.Cursor.Viewport,
        rows: usize,
        cols: usize,
    ) struct { row: u16, col: u16, in_viewport: bool } {
        const c = viewport orelse return .{ .row = 0, .col = 0, .in_viewport = false };
        assert(rows > 0 and cols > 0);

        const x = @min(@as(usize, c.x), cols - 1);
        return .{
            .row = @intCast(@min(@as(usize, c.y), rows - 1)),
            // On the tail half of a wide character, report the character's own
            // cell so a reader lands on the glyph and not its spacer.
            .col = @intCast(if (c.wide_tail and x > 0) x - 1 else x),
            .in_viewport = true,
        };
    }

    export fn ghostty_surface_free_cells(_: *Surface, ptr: *Cells) void {
        ptr.deinit();
    }

    /// Tell the surface that it needs to schedule a render
    export fn ghostty_surface_refresh(surface: *Surface) void {
        surface.refresh();
    }

    /// Tell the surface that it needs to schedule a render
    /// call as soon as possible (NOW if possible).
    export fn ghostty_surface_draw(surface: *Surface) void {
        surface.draw();
    }

    /// Write raw VT bytes into the surface's terminal parser. The bytes
    /// are processed as if they came from the PTY -- VT sequences update
    /// the terminal grid, cursor, colors, etc. Thread-safe.
    export fn ghostty_surface_vt_write(
        surface: *Surface,
        data: [*]const u8,
        len: usize,
    ) void {
        surface.core_surface.writeVt(data[0..len]);
    }

    /// Run the inline theme picker on a surface. Non-blocking: sets
    /// up picker state and input redirect, then returns. The
    /// theme_callback fires on preview (browsing) and confirm (Enter).
    /// The embedder must call ghostty_surface_list_themes_deinit once
    /// the picker signals should_quit. Returns null on error.
    export fn ghostty_surface_list_themes(
        surface: *Surface,
        theme_cb: ?*const fn ([*:0]const u8, bool) callconv(.c) void,
    ) ?*anyopaque {
        // Windows only: drives Surface.{input,scroll,resize}_redirect.
        if (comptime builtin.target.os.tag != .windows) return null;

        const picker_mod = @import("../cli/inline_theme_picker.zig");
        const alloc = global.alloc();

        // Discover themes using an arena.
        var arena = std.heap.ArenaAllocator.init(alloc);
        const arena_alloc = arena.allocator();

        const themes = picker_mod.discoverThemes(arena_alloc) catch return null;
        if (themes.len == 0) {
            arena.deinit();
            return null;
        }

        const grid = surface.core_surface.size.grid();

        // Write callback: feeds VT bytes into the surface's terminal.
        const write_cb = struct {
            fn write(ud: ?*anyopaque, data: [*]const u8, len: usize) void {
                const cs: *CoreSurface = @ptrCast(@alignCast(ud));
                cs.writeVt(data[0..len]);
            }
        }.write;

        const picker = picker_mod.InlineThemePicker.init(
            alloc,
            themes,
            arena,
            @intCast(grid.columns),
            @intCast(grid.rows),
            write_cb,
            @ptrCast(&surface.core_surface),
            theme_cb,
        ) catch {
            arena.deinit();
            return null;
        };

        // Set up input redirect so keys go to the picker.
        const input_cb = struct {
            fn handle(ud: ?*anyopaque, event: *const input.KeyEvent) bool {
                const p: *picker_mod.InlineThemePicker = @ptrCast(@alignCast(ud));
                return p.handleKey(event);
            }
        }.handle;

        surface.input_redirect = .{
            .callback = input_cb,
            .userdata = @ptrCast(picker),
        };

        // Set up scroll redirect so mouse wheel goes to the picker.
        const scroll_cb = struct {
            fn handle(ud: ?*anyopaque, yoff: f64) bool {
                const p: *picker_mod.InlineThemePicker = @ptrCast(@alignCast(ud));
                return p.handleScroll(yoff);
            }
        }.handle;

        surface.scroll_redirect = .{
            .callback = scroll_cb,
            .userdata = @ptrCast(picker),
        };

        // Set up resize redirect so the picker redraws on window resize.
        const resize_cb = struct {
            fn handle(ud: ?*anyopaque, cols: u16, rows: u16) void {
                const p: *picker_mod.InlineThemePicker = @ptrCast(@alignCast(ud));
                p.resize(cols, rows);
            }
        }.handle;

        surface.resize_redirect = .{
            .callback = resize_cb,
            .userdata = @ptrCast(picker),
        };

        // Enter alt screen and render initial frame.
        picker.enter();

        return @ptrCast(picker);
    }

    /// Check if the inline theme picker has finished (user confirmed
    /// or cancelled). Returns true if the picker wants to quit.
    export fn ghostty_surface_list_themes_should_quit(picker_ptr: ?*anyopaque) bool {
        const picker_mod = @import("../cli/inline_theme_picker.zig");
        const picker: *picker_mod.InlineThemePicker = @ptrCast(@alignCast(picker_ptr orelse return true));
        return picker.should_quit;
    }

    /// Clean up the inline theme picker and restore the surface.
    /// Must be called after the picker signals should_quit.
    export fn ghostty_surface_list_themes_deinit(
        surface: *Surface,
        picker_ptr: ?*anyopaque,
    ) void {
        // Windows only: drives Surface.{input,scroll,resize}_redirect.
        if (comptime builtin.target.os.tag != .windows) return;

        const picker_mod = @import("../cli/inline_theme_picker.zig");
        const picker: *picker_mod.InlineThemePicker = @ptrCast(@alignCast(picker_ptr orelse return));

        // Clear input, scroll, and resize redirects.
        surface.input_redirect = null;
        surface.scroll_redirect = null;
        surface.resize_redirect = null;

        // Exit alt screen and restore terminal.
        picker.exit();

        // Nudge the shell to redraw its prompt; it was blocked on
        // stdin while the picker ran in-process.
        surface.core_surface.writePtyInput("\r");

        picker.deinit();
    }

    /// Return the ID3D12Device* used by this surface's renderer. Shared
    /// texture consumers should call OpenSharedResource1 on this same
    /// device to avoid cross-device synchronization issues. Returns
    /// null on non-DX12 builds or before the device finishes init.
    export fn ghostty_surface_get_d3d12_device(surface: *Surface) ?*anyopaque {
        if (comptime builtin.target.os.tag != .windows) return null;
        const r = &surface.core_surface.renderer;
        // Only the DX12 renderer has a `dev` field holding an ID3D12Device.
        if (comptime !@hasField(@TypeOf(r.api), "dev")) return null;
        // Device-loss recovery replaces `dev` on the renderer thread under
        // the draw mutex; reading it anywhere else needs the same lock.
        r.draw_mutex.lockUncancelable(global.io());
        defer r.draw_mutex.unlock(global.io());
        const dev = if (r.api.dev) |*d| d else return null;
        return @ptrCast(dev.device);
    }

    /// Return the IDXGISwapChain1* used by this surface's renderer.
    /// Bind it to a Windows.UI.Composition visual via
    /// ICompositorInterop.CreateCompositionSurfaceForSwapChain.
    /// Returns null on non-DX12 or before the swap chain is created.
    export fn ghostty_surface_get_swap_chain(surface: *Surface) ?*anyopaque {
        if (comptime builtin.target.os.tag != .windows) return null;
        const r = &surface.core_surface.renderer;
        if (comptime !@hasField(@TypeOf(r.api), "dev")) return null;
        // See ghostty_surface_get_d3d12_device for why the lock.
        r.draw_mutex.lockUncancelable(global.io());
        defer r.draw_mutex.unlock(global.io());
        const dev = if (r.api.dev) |*d| d else return null;
        const sc = dev.swap_chain orelse return null;
        return @ptrCast(sc);
    }

    /// Return the DirectComposition surface handle backing this surface's
    /// swap chain in SwapChainPanel mode. Bind it to a WinUI 3
    /// SwapChainPanel via ISwapChainPanelNative2::SetSwapChainHandle.
    /// Returns null on non-DX12 builds or when the surface is not in
    /// SwapChainPanel mode.
    export fn ghostty_surface_get_swap_chain_handle(surface: *Surface) ?*anyopaque {
        if (comptime builtin.target.os.tag != .windows) return null;
        const r = &surface.core_surface.renderer;
        if (comptime !@hasField(@TypeOf(r.api), "dev")) return null;
        // See ghostty_surface_get_d3d12_device for why the lock.
        r.draw_mutex.lockUncancelable(global.io());
        defer r.draw_mutex.unlock(global.io());
        const dev = if (r.api.dev) |*d| d else return null;
        return @ptrCast(dev.swap_chain_surface_handle orelse return null);
    }

    /// Mirrors ghostty_surface_shared_texture_s in include/ghostty.h.
    const SharedTextureSnapshotC = extern struct {
        resource_handle: ?*anyopaque,
        fence_handle: ?*anyopaque,
        fence_value: u64,
        width: u32,
        height: u32,
        version: u64,
    };

    /// Fill `out` with an atomic snapshot of the shared-texture state
    /// for this surface. Returns false if the surface is not in
    /// shared-texture mode (in which case `out` is untouched).
    export fn ghostty_surface_shared_texture(
        surface: *Surface,
        out: *SharedTextureSnapshotC,
    ) bool {
        if (comptime builtin.target.os.tag != .windows) return false;
        const r = &surface.core_surface.renderer;
        if (comptime @TypeOf(r.api) != renderer.DirectX12) return false;
        // See ghostty_surface_get_d3d12_device for why the lock. It also
        // means "false" here can mean "the device is being rebuilt": poll
        // again rather than treating it as a mode change.
        r.draw_mutex.lockUncancelable(global.io());
        defer r.draw_mutex.unlock(global.io());
        if (r.api.dev == null) return false;
        const dev = &r.api.dev.?;

        dev.shared_texture_mutex.lockUncancelable(global.io());
        defer dev.shared_texture_mutex.unlock(global.io());

        const st = dev.shared_texture orelse return false;

        out.* = .{
            .resource_handle = @ptrCast(st.resource_handle),
            .fence_handle = @ptrCast(st.fence_handle),
            .fence_value = dev.fence_value.load(.acquire),
            .width = st.width,
            .height = st.height,
            .version = st.version,
        };
        return true;
    }

    /// Mirrors ghostty_surface_last_frame_texture_s in include/ghostty.h.
    const LastFrameTextureC = extern struct {
        resource_handle: ?*anyopaque,
        fence_handle: ?*anyopaque,
        fence_value: u64,
        width: u32,
        height: u32,
    };

    /// Fill `out` with an NT handle to a shared texture holding a COPY of
    /// the back buffer the surface's last completed frame presented into,
    /// plus the NT handle of a fence signaled once the copy is done. The
    /// caller owns both handles and closes them when done; the texture is
    /// never the presented buffer itself. Diagnostics/testing hook for
    /// frame-content consumers. Returns false on non-DX12 renderers,
    /// non-swap-chain modes, and allocation or submission failure (in
    /// which case `out` is untouched).
    export fn ghostty_surface_get_last_frame_texture(
        surface: *Surface,
        out: *LastFrameTextureC,
    ) bool {
        if (comptime builtin.target.os.tag != .windows) return false;
        const r = &surface.core_surface.renderer;
        if (comptime @TypeOf(r.api) != renderer.DirectX12) return false;
        // The snapshot submits GPU work, so it runs under the same lock
        // the other cross-thread exports take (see
        // ghostty_surface_get_d3d12_device): against the renderer thread
        // it serializes between whole frames.
        r.draw_mutex.lockUncancelable(global.io());
        defer r.draw_mutex.unlock(global.io());
        const snap = r.api.snapshotLastFrame() catch return false;
        out.* = .{
            .resource_handle = @ptrCast(snap.resource_handle),
            .fence_handle = @ptrCast(snap.fence_handle),
            .fence_value = snap.fence_value,
            .width = snap.width,
            .height = snap.height,
        };
        return true;
    }

    /// Update the size of a surface. This will trigger resize notifications
    /// to the pty and the renderer.
    export fn ghostty_surface_set_size(surface: *Surface, w: u32, h: u32) void {
        surface.updateSize(w, h);
        // For composition surfaces (no HWND), the renderer cannot query
        // the window size via GetClientRect. Forward the desired dimensions
        // so the resize detection loop in beginFrame picks up the change.
        surface.core_surface.renderer.setTargetSize(w, h);
        // Two wakes, two classes. The coalescing `wakeup` drains the
        // mailbox (the reflow round trip) and renders; the dedicated
        // `resize_now` forces the frame that applies the new swap chain
        // size (a pending resize is itself a redraw reason) and arms the
        // one-shot 8 ms backstop that re-checks it. Both are safe from
        // any thread.
        surface.core_surface.renderer_thread.wakeup.notify() catch {};
        surface.core_surface.renderer_thread.resize_now.notify() catch {};
    }

    /// Return the size information a surface has.
    export fn ghostty_surface_size(surface: *Surface) SurfaceSize {
        const grid_size = surface.core_surface.size.grid();
        return .{
            .columns = grid_size.columns,
            .rows = grid_size.rows,
            .width_px = surface.core_surface.size.screen.width,
            .height_px = surface.core_surface.size.screen.height,
            .cell_width_px = surface.core_surface.size.cell.width,
            .cell_height_px = surface.core_surface.size.cell.height,
        };
    }

    /// The pair the renderer is drawing the surface with, read under the
    /// renderer's draw mutex. Wake-first: a dormant terminal must be woken
    /// before its renderer state is meaningful, and a failed wake answers
    /// "no colour" rather than walking a torn-down surface. The values are
    /// the config-derived pair, not a terminal OSC override, so an embedder
    /// can tell whether a config swap reached the surface.
    fn surfaceColor(
        surface: *Surface,
        foreground: bool,
        out: *terminal.color.RGB.C,
    ) bool {
        const core = &surface.core_surface;
        if (!core.io.wakeIfDormant()) return false;
        core.renderer.draw_mutex.lockUncancelable(global.io());
        defer core.renderer.draw_mutex.unlock(global.io());
        const rgb = if (foreground)
            core.renderer.config.foreground
        else
            core.renderer.config.background;
        out.* = rgb.cval();
        return true;
    }

    /// The pair and the generation from one lock acquisition, so a caller
    /// cannot mix a colour from one config swap with a generation from the
    /// next.
    pub const SurfaceColors = extern struct {
        background: terminal.color.RGB.C,
        foreground: terminal.color.RGB.C,
        generation: u64,
    };

    export fn ghostty_surface_colors(
        surface: *Surface,
        out: *SurfaceColors,
    ) bool {
        const core = &surface.core_surface;
        if (!core.io.wakeIfDormant()) return false;
        core.renderer.draw_mutex.lockUncancelable(global.io());
        defer core.renderer.draw_mutex.unlock(global.io());
        out.* = .{
            .background = core.renderer.config.background.cval(),
            .foreground = core.renderer.config.foreground.cval(),
            .generation = core.renderer.config.config_generation,
        };
        return true;
    }

    export fn ghostty_surface_background(
        surface: *Surface,
        out: *terminal.color.RGB.C,
    ) bool {
        return surfaceColor(surface, false, out);
    }

    export fn ghostty_surface_foreground(
        surface: *Surface,
        out: *terminal.color.RGB.C,
    ) bool {
        return surfaceColor(surface, true, out);
    }

    /// Monotonic per-surface renderer config generation. Bumped under the
    /// same draw mutex as the pair, so a caller can poll a swap instead of
    /// guessing from colour equality.
    export fn ghostty_surface_config_generation(surface: *Surface) u64 {
        const core = &surface.core_surface;
        if (!core.io.wakeIfDormant()) return 0;
        core.renderer.draw_mutex.lockUncancelable(global.io());
        defer core.renderer.draw_mutex.unlock(global.io());
        return core.renderer.config.config_generation;
    }

    /// Returns the PID of the foreground process for the surface PTY.
    export fn ghostty_surface_foreground_pid(surface: *Surface) u64 {
        return surface.core_surface.getProcessInfo(.foreground_pid) orelse 0;
    }

    /// Returns the PTY name for the surface. The returned string must be
    /// freed by the caller via ghostty_string_free.
    export fn ghostty_surface_tty_name(surface: *Surface) String {
        const tty_name = surface.core_surface.getProcessInfo(.tty_name) orelse return .empty;
        const copy = surface.app.core_app.alloc.dupeSentinel(u8, tty_name, 0) catch |err| {
            log.err("error allocating tty name err={}", .{err});
            return .empty;
        };

        return .fromSlice(copy);
    }

    /// Update the color scheme of the surface.
    export fn ghostty_surface_set_color_scheme(surface: *Surface, scheme_raw: c_int) void {
        const scheme = std.enums.fromInt(apprt.ColorScheme, scheme_raw) orelse return;
        surface.colorSchemeCallback(scheme);
    }

    /// Update the content scale of the surface.
    export fn ghostty_surface_set_content_scale(surface: *Surface, x: f64, y: f64) void {
        surface.updateContentScale(x, y);
    }

    /// Update the focused state of a surface.
    export fn ghostty_surface_set_focus(surface: *Surface, focused: bool) void {
        surface.focusCallback(focused);
    }

    /// Update the occlusion state of a surface.
    export fn ghostty_surface_set_occlusion(surface: *Surface, visible: bool) void {
        surface.occlusionCallback(visible);
    }

    /// Update the deep-idle state of a surface. The CONTRACT: idle=true
    /// trims state that exists only to make the next frame cheap (parse
    /// captures, renderer image copies on a hidden surface, shaped-run
    /// caches); idle=false
    /// sends no work at all, because waking is lazy -- it only updates
    /// the dedupe latch so a later idle transition can trim again. What
    /// "idle" means is entirely the embedder's determination; the
    /// embedder's own bindings document its policy.
    export fn ghostty_surface_set_idle(surface: *Surface, idle: bool) void {
        surface.idleCallback(idle);
    }

    /// Freeze a surface's terminal into a dormant snapshot: the live
    /// structures are torn down on the IO thread and the state exists
    /// only as (compressed) bytes until the next input wakes it. Returns
    /// false when the request was refused outright (an active search);
    /// other eligibility is re-checked against the terminal on the IO
    /// thread, so poll `ghostty_surface_is_dormant` for the outcome.
    /// Wintty drives this only from its test seam today -- the product
    /// trigger (a long idle threshold and a config knob) is deliberately
    /// not wired yet.
    export fn ghostty_surface_go_dormant(surface: *Surface) bool {
        const core_surface = &surface.core_surface;
        if (core_surface.search != null) return false;
        core_surface.goDormantCallback();
        return true;
    }

    /// Whether the surface's terminal is currently torn down into its
    /// dormant snapshot. Lock-free read of the shared flag.
    export fn ghostty_surface_is_dormant(surface: *Surface) bool {
        return surface.core_surface.isDormant();
    }

    /// Scrollback memory statistics for a surface's primary screen.
    ///
    /// This exists for embedders and harnesses that need to observe the
    /// idle shed (scrollback compression) as a fact about the terminal
    /// rather than a delta in process-wide byte counts, which every other
    /// allocation in the process also moves. Reads the primary screen's
    /// page list under the renderer state mutex so the walk sees a
    /// stable list.
    export fn ghostty_surface_memory_stats(
        surface: *Surface,
        out_total_pages: *u64,
        out_compressed_pages: *u64,
        out_resident_raw_bytes: *u64,
        out_decommitted_raw_bytes: *u64,
        out_encoded_bytes: *u64,
        out_activity_serial: *u64,
    ) void {
        const core_surface = &surface.core_surface;
        core_surface.renderer_state.mutex.lockUncancelable(global.io());
        defer core_surface.renderer_state.mutex.unlock(global.io());

        // A dormant terminal is torn down; its pages exist only as the
        // IO thread's snapshot bytes, and reading the field here would
        // walk freed memory. Zeroes say "nothing resident", which is
        // true in the only sense a memory census reports.
        if (core_surface.renderer_state.dormant.load(.monotonic)) {
            out_total_pages.* = 0;
            out_compressed_pages.* = 0;
            out_resident_raw_bytes.* = 0;
            out_decommitted_raw_bytes.* = 0;
            out_encoded_bytes.* = 0;
            out_activity_serial.* = 0;
            return;
        }

        const term = core_surface.renderer_state.terminal;
        const pages = &term.screens.get(.primary).?.pages;
        const stats = pages.memoryStats();

        out_total_pages.* = @intCast(stats.resident_pages + stats.compressed_pages);
        out_compressed_pages.* = @intCast(stats.compressed_pages);
        out_resident_raw_bytes.* = @intCast(stats.resident_raw_bytes);
        out_decommitted_raw_bytes.* = @intCast(stats.decommitted_raw_bytes);
        out_encoded_bytes.* = @intCast(stats.encoded_bytes);
        // The scheduler's arming input: it compresses only when this
        // serial stops moving, so a harness watching the census can see
        // whether an idle surface is actually idle.
        out_activity_serial.* = term.compressionActivity();
    }

    /// Filter the mods if necessary. This handles settings such as
    /// `macos-option-as-alt`. The filtered mods should be used for
    /// key translation but should NOT be sent back via the `_key`
    /// function -- the original mods should be used for that.
    export fn ghostty_surface_key_translation_mods(
        surface: *Surface,
        mods_raw: c_int,
    ) c_int {
        const mods: input.Mods = @bitCast(@as(
            input.Mods.Backing,
            @truncate(@as(c_uint, @bitCast(mods_raw))),
        ));
        const result = mods.translation(
            surface.core_surface.config.macos_option_as_alt orelse
                surface.app.keyboardLayout().detectOptionAsAlt(),
        );
        return @intCast(@as(input.Mods.Backing, @bitCast(result)));
    }

    /// Send this for raw keypresses (i.e. the keyDown event on macOS).
    /// This will handle the keymap translation and send the appropriate
    /// key and char events.
    ///
    /// On Windows, a press/repeat with no text is buffered until the
    /// following ghostty_surface_text attaches text, handling the split
    /// WM_KEYDOWN / WM_CHAR pattern so embedders don't combine manually.
    /// Keys WinUI delivers without a character (Escape, Ctrl+[) are
    /// dispatched immediately instead; their text, should one arrive, is
    /// dropped rather than delivered a second time.
    export fn ghostty_surface_key(
        surface: *Surface,
        event: KeyEvent,
    ) bool {
        const key_event = event.keyEvent();
        // Input is a wake: handling reads and writes the terminal
        // directly on this thread, and a dormant surface's terminal is
        // undefined until rebuilt. A FAILED wake drops the event: the
        // callbacks below would walk undefined memory, and the surface
        // stays dormant for the next input to retry.
        if (!surface.core_surface.io.wakeIfDormant()) return false;

        if (comptime builtin.target.os.tag == .windows) {
            // Theme picker etc. intercepts before keybinding resolution.
            if (surface.input_redirect) |redirect| {
                const core_event = key_event.core() orelse return false;
                if (redirect.callback(redirect.userdata, &core_event))
                    return true;
            }

            // Flush any prior pending key that never got text (arrows,
            // function keys, backspace).
            surface.flushPendingKey();

            // No text yet: buffer until ghostty_surface_text arrives.
            // Keys WinUI delivers without a character cannot wait for one:
            // a buffered Escape or Ctrl+[ is not dispatched until the next
            // key press, and its bytes are then queued behind that key's,
            // where ConPTY consumes the Escape as a sequence prefix (#1426).
            if (key_event.text == null and key_event.action != .release) {
                const no_character = if (key_event.core()) |core_event|
                    input.key_encode.windowsKeyWithoutCharacter(core_event)
                else
                    false;
                if (no_character) {
                    _ = surface.dispatchKey(key_event);
                    surface.pending_key = .{
                        .event = key_event,
                        .dispatched = true,
                    };
                    return false;
                }

                surface.pending_key = .{ .event = key_event };
                return false;
            }

            return surface.dispatchKey(key_event);
        }

        return surface.dispatchKey(key_event);
    }

    /// Returns true if the given key event would trigger a binding
    /// if it were sent to the surface right now. The "right now"
    /// is important because things like trigger sequences are only
    /// valid until the next key event.
    export fn ghostty_surface_key_is_binding(
        surface: *Surface,
        event: KeyEvent,
        c_flags: ?*input.Binding.Flags.C,
    ) bool {
        const core_event = event.keyEvent().core() orelse {
            log.warn("error processing key event", .{});
            return false;
        };

        const flags = surface.core_surface.keyEventIsBinding(
            core_event,
        ) orelse return false;
        if (c_flags) |ptr| ptr.* = flags.cval();
        return true;
    }

    /// Send raw text to the terminal. Treated as paste, unless on
    /// Windows there is a pending key event from ghostty_surface_key,
    /// in which case the text attaches to that key and dispatches
    /// through key encoding (WM_CHAR after WM_KEYDOWN). A key that was
    /// dispatched without waiting for text consumes its own character
    /// instead; any other text takes the paste path.
    export fn ghostty_surface_text(
        surface: *Surface,
        ptr: [*]const u8,
        len: usize,
    ) void {
        // Input is a wake: handling reads and writes the terminal
        // directly on this thread, and a dormant surface's terminal is
        // undefined until rebuilt. A FAILED wake drops the event: the
        // callbacks below would walk undefined memory, and the surface
        // stays dormant for the next input to retry.
        if (!surface.core_surface.io.wakeIfDormant()) return;
        if (comptime builtin.target.os.tag == .windows) {
            if (surface.pending_key) |pending| {
                // The buffered key is spent by this text whatever it decides.
                surface.pending_key = null;
                switch (Surface.attachPendingKeyText(pending, ptr[0..len], &surface.pending_key_text)) {
                    .dispatch => |event| {
                        _ = surface.dispatchKey(event);
                        return;
                    },
                    .drop_own => return,
                    .paste => {},
                }
            }
        }

        surface.textCallback(ptr[0..len]);
    }

    /// Paste text into the terminal as if it came from the clipboard.
    /// Unlike ghostty_surface_text, this applies paste protection, so
    /// unsafe text (e.g. containing newlines) requests confirmation via
    /// the confirm_read_clipboard callback. The text must be null
    /// terminated and is copied as needed before this returns.
    export fn ghostty_surface_paste_text(
        surface: *Surface,
        ptr: [*:0]const u8,
        len: usize,
    ) void {
        surface.pasteText(ptr[0..len :0]);
    }

    /// Set the preedit text for the surface. This is used for IME
    /// composition. If the pointer is null or the length is 0, then the
    /// preedit text is cleared.
    export fn ghostty_surface_preedit(
        surface: *Surface,
        ptr: ?[*]const u8,
        len: usize,
    ) void {
        const text = ptr orelse return surface.preeditCallback(null);
        surface.preeditCallback(if (len == 0) null else text[0..len]);
    }

    /// Returns true if the surface currently has mouse capturing
    /// enabled.
    export fn ghostty_surface_mouse_captured(surface: *Surface) bool {
        return surface.core_surface.mouseCaptured();
    }

    /// Tell the surface that it needs to schedule a render
    export fn ghostty_surface_mouse_button(
        surface: *Surface,
        action: input.MouseButtonState,
        button: input.MouseButton,
        mods: c_int,
    ) bool {
        // Input is a wake: handling reads and writes the terminal
        // directly on this thread, and a dormant surface's terminal is
        // undefined until rebuilt. A FAILED wake drops the event: the
        // callbacks below would walk undefined memory, and the surface
        // stays dormant for the next input to retry.
        if (!surface.core_surface.io.wakeIfDormant()) return false;
        return surface.mouseButtonCallback(
            action,
            button,
            @bitCast(@as(
                input.Mods.Backing,
                @truncate(@as(c_uint, @bitCast(mods))),
            )),
        );
    }

    /// Update the mouse position within the view.
    export fn ghostty_surface_mouse_pos(
        surface: *Surface,
        x: f64,
        y: f64,
        mods: c_int,
    ) void {
        // Input is a wake: handling reads and writes the terminal
        // directly on this thread, and a dormant surface's terminal is
        // undefined until rebuilt. A FAILED wake drops the event: the
        // callbacks below would walk undefined memory, and the surface
        // stays dormant for the next input to retry.
        if (!surface.core_surface.io.wakeIfDormant()) return;
        surface.cursorPosCallback(
            x,
            y,
            @bitCast(@as(
                input.Mods.Backing,
                @truncate(@as(c_uint, @bitCast(mods))),
            )),
        );
    }

    export fn ghostty_surface_mouse_scroll(
        surface: *Surface,
        x: f64,
        y: f64,
        scroll_mods: c_int,
    ) void {
        // Input is a wake: handling reads and writes the terminal
        // directly on this thread, and a dormant surface's terminal is
        // undefined until rebuilt. A FAILED wake drops the event: the
        // callbacks below would walk undefined memory, and the surface
        // stays dormant for the next input to retry.
        if (!surface.core_surface.io.wakeIfDormant()) return;
        surface.scrollCallback(
            x,
            y,
            @bitCast(@as(u8, @truncate(@as(c_uint, @bitCast(scroll_mods))))),
        );
    }

    export fn ghostty_surface_mouse_pressure(
        surface: *Surface,
        stage_raw: u32,
        pressure: f64,
    ) void {
        const stage = std.enums.fromInt(input.MousePressureStage, stage_raw) orelse return;
        // Input is a wake: handling reads and writes the terminal
        // directly on this thread, and a dormant surface's terminal is
        // undefined until rebuilt. A FAILED wake drops the event: the
        // callbacks below would walk undefined memory, and the surface
        // stays dormant for the next input to retry.
        if (!surface.core_surface.io.wakeIfDormant()) return;
        surface.mousePressureCallback(stage, pressure);
    }

    export fn ghostty_surface_ime_point(
        surface: *Surface,
        x: *f64,
        y: *f64,
        width: *f64,
        height: *f64,
    ) void {
        const pos = surface.core_surface.imePoint();
        x.* = pos.x;
        y.* = pos.y;
        width.* = pos.width;
        height.* = pos.height;
    }

    /// Request that the surface become closed. This will go through the
    /// normal trigger process that a close surface input binding would.
    export fn ghostty_surface_request_close(ptr: *Surface) void {
        // Prefer the binding path so close goes through the same Surface
        // hook as a close-surface keybind, rather than a raw close() that
        // bypasses it.
        const handled = ptr.core_surface.performBindingAction(.{ .close_surface = {} }) catch |err| {
            log.err("error requesting close err={}", .{err});
            return;
        };
        if (!handled) ptr.core_surface.close();
    }

    /// Request that the surface split in the given direction.
    export fn ghostty_surface_split(ptr: *Surface, direction: apprt.action.SplitDirection) void {
        // Menu shortcuts call this C API directly. Route through
        // performBindingAction so menus and keybinds share one path,
        // matching GTK.
        const action: input.Binding.Action = .{
            .new_split = switch (direction) {
                .right => .right,
                .left => .left,
                .down => .down,
                .up => .up,
            },
        };
        _ = ptr.core_surface.performBindingAction(action) catch |err| {
            log.err("error creating new split err={}", .{err});
            return;
        };
    }

    /// Focus on the next split (if any).
    export fn ghostty_surface_split_focus(
        ptr: *Surface,
        direction: apprt.action.GotoSplit,
    ) void {
        const action: input.Binding.Action = .{
            .goto_split = switch (direction) {
                .previous => .previous,
                .next => .next,
                .up => .up,
                .down => .down,
                .left => .left,
                .right => .right,
            },
        };
        _ = ptr.core_surface.performBindingAction(action) catch |err| {
            log.err("error focusing split err={}", .{err});
            return;
        };
    }

    /// Resize the current split by moving the split divider in the given
    /// direction. `direction` specifies which direction the split divider will
    /// move relative to the focused split. `amount` is a fractional value
    /// between 0 and 1 that specifies by how much the divider will move.
    export fn ghostty_surface_split_resize(
        ptr: *Surface,
        direction: apprt.action.ResizeSplit.Direction,
        amount: u16,
    ) void {
        _ = ptr.app.performAction(
            .{ .surface = &ptr.core_surface },
            .resize_split,
            .{ .direction = direction, .amount = amount },
        ) catch |err| {
            log.err("error resizing split err={}", .{err});
            return;
        };
    }

    /// Equalize the size of all splits in the current window.
    export fn ghostty_surface_split_equalize(ptr: *Surface) void {
        _ = ptr.app.performAction(
            .{ .surface = &ptr.core_surface },
            .equalize_splits,
            {},
        ) catch |err| {
            log.err("error equalizing splits err={}", .{err});
            return;
        };
    }

    /// Invoke an action on the surface.
    export fn ghostty_surface_binding_action(
        ptr: *Surface,
        action_ptr: [*]const u8,
        action_len: usize,
    ) bool {
        const action_str = action_ptr[0..action_len];
        const action = input.Binding.Action.parse(action_str) catch |err| {
            log.err("error parsing binding action action={s} err={}", .{ action_str, err });
            return false;
        };

        return ptr.core_surface.performBindingAction(action) catch |err| {
            log.err("error performing binding action action={f} err={}", .{ action, err });
            return false;
        };
    }

    /// Complete a clipboard read request started via the read callback
    /// with the representations that could be served and, if requested,
    /// the listing of available MIME types. All memory is borrowed for
    /// the duration of the call. This can only be called once for a given
    /// request. Once it is called with a request the request pointer will
    /// be invalidated.
    ///
    /// To deny a request use ghostty_surface_deny_clipboard_request
    /// instead.
    export fn ghostty_surface_complete_clipboard_request(
        ptr: *Surface,
        complete: *const ClipboardComplete,
        state: *apprt.ClipboardRequest,
    ) void {
        ptr.completeClipboardRequest(complete, state);
    }

    /// Deny a clipboard read request started via the read callback,
    /// e.g. because the user rejected a confirmation prompt. Request
    /// types whose protocol expects an answer have their denial reply
    /// written to the pty. The request pointer is invalidated.
    export fn ghostty_surface_deny_clipboard_request(
        ptr: *Surface,
        state: *apprt.ClipboardRequest,
    ) void {
        ptr.denyClipboardRequest(state);
    }

    export fn ghostty_surface_inspector(ptr: *Surface) ?*Inspector {
        return ptr.initInspector() catch |err| {
            log.err("error initializing inspector err={}", .{err});
            return null;
        };
    }

    export fn ghostty_inspector_free(ptr: *Surface) void {
        ptr.freeInspector();
    }

    export fn ghostty_inspector_set_size(ptr: *Inspector, w: u32, h: u32) void {
        ptr.updateSize(w, h);
    }

    export fn ghostty_inspector_set_content_scale(ptr: *Inspector, x: f64, y: f64) void {
        ptr.updateContentScale(x, y);
    }

    /// Multiply the inspector's user zoom by `factor` (>1 zooms in, <1 out).
    export fn ghostty_inspector_zoom_by(ptr: *Inspector, factor: f64) void {
        ptr.zoomBy(factor);
    }

    /// Reset the inspector's user zoom to 1.0.
    export fn ghostty_inspector_zoom_reset(ptr: *Inspector) void {
        ptr.zoomReset();
    }

    export fn ghostty_inspector_mouse_button(
        ptr: *Inspector,
        action: input.MouseButtonState,
        button: input.MouseButton,
        mods: c_int,
    ) void {
        ptr.mouseButtonCallback(
            action,
            button,
            @bitCast(@as(
                input.Mods.Backing,
                @truncate(@as(c_uint, @bitCast(mods))),
            )),
        );
    }

    export fn ghostty_inspector_mouse_pos(ptr: *Inspector, x: f64, y: f64) void {
        ptr.cursorPosCallback(x, y);
    }

    export fn ghostty_inspector_mouse_scroll(
        ptr: *Inspector,
        x: f64,
        y: f64,
        scroll_mods: c_int,
    ) void {
        ptr.scrollCallback(
            x,
            y,
            @bitCast(@as(u8, @truncate(@as(c_uint, @bitCast(scroll_mods))))),
        );
    }

    export fn ghostty_inspector_key(
        ptr: *Inspector,
        action: input.Action,
        key: input.Key,
        c_mods: c_int,
    ) void {
        ptr.keyCallback(
            action,
            key,
            @bitCast(@as(
                input.Mods.Backing,
                @truncate(@as(c_uint, @bitCast(c_mods))),
            )),
        ) catch |err| {
            log.err("error processing key event err={}", .{err});
            return;
        };
    }

    export fn ghostty_inspector_text(
        ptr: *Inspector,
        str: [*:0]const u8,
    ) void {
        ptr.textCallback(std.mem.sliceTo(str, 0));
    }

    export fn ghostty_inspector_set_focus(ptr: *Inspector, focused: bool) void {
        ptr.focusCallback(focused);
    }

    /// Sets the window background blur on macOS to the desired value.
    /// I do this in Zig as an extern function because I don't know how to
    /// call these functions in Swift.
    ///
    /// This uses an undocumented, non-public API because this is what
    /// every terminal appears to use, including Terminal.app.
    export fn ghostty_set_window_background_blur(
        app: *App,
        window: *anyopaque,
    ) void {
        // This is only supported on macOS
        if (comptime builtin.target.os.tag != .macos) return;

        const config = &app.config;

        // Do nothing if we don't have background transparency enabled
        if (config.@"background-opacity" >= 1.0) return;

        const nswindow = objc.Object.fromId(window);
        _ = CGSSetWindowBackgroundBlurRadius(
            CGSDefaultConnectionForThread(),
            nswindow.msgSend(usize, objc.sel("windowNumber"), .{}),
            @intCast(config.@"background-blur".cval()),
        );
    }

    /// See ghostty_set_window_background_blur
    extern "c" fn CGSSetWindowBackgroundBlurRadius(*anyopaque, usize, c_int) i32;
    extern "c" fn CGSDefaultConnectionForThread() *anyopaque;

    // Darwin-only C APIs.
    const Darwin = struct {
        export fn ghostty_surface_set_display_id(ptr: *Surface, display_id: u32) void {
            const surface = &ptr.core_surface;
            // Bounded: the notify below is what makes the renderer
            // drain, so parking in the queue here would withhold it.
            _ = renderer.Thread.pushMailbox(
                surface.renderer_thread.mailbox,
                &surface.renderer_thread.wakeup,
                .{ .macos_display_id = display_id },
            );
            surface.renderer_thread.wakeup.notify() catch {};
        }

        /// This returns a CTFontRef that should be used for quicklook
        /// highlighted text. This is always the primary font in use
        /// regardless of the selected text. If coretext is not in use
        /// then this will return nothing.
        export fn ghostty_surface_quicklook_font(ptr: *Surface) ?*anyopaque {
            // For non-CoreText we just return null.
            if (comptime font.options.backend != .coretext) {
                return null;
            }

            // We'll need content scale so fail early if we can't get it.
            const content_scale = ptr.getContentScale() catch return null;

            // Get the shared font grid. We acquire a read lock to
            // read the font face. It should not be deferred since
            // we're loading the primary face.
            const grid = ptr.core_surface.renderer.font_grid;
            grid.lock.lockSharedUncancelable(global.io());
            defer grid.lock.unlockShared(global.io());

            const collection = &grid.resolver.collection;
            const face = collection.getFace(.{}) catch return null;

            // We need to unscale the content scale. We apply the
            // content scale to our font stack because we are rendering
            // at 1x but callers of this should be using scaled or apply
            // scale themselves.
            const size: f32 = size: {
                const num = face.font.copyAttribute(.size) orelse
                    break :size 12;
                defer num.release();
                var v: f32 = 12;
                _ = num.getValue(.float, &v);
                break :size v;
            };

            const copy = face.font.copyWithAttributes(
                size / content_scale.y,
                null,
                null,
            ) catch return null;

            return copy;
        }

        /// This returns the selected word for quicklook. This will populate
        /// the buffer with the word under the cursor and the selection
        /// info so that quicklook can be rendered.
        ///
        /// This does not modify the selection active on the surface (if any).
        export fn ghostty_surface_quicklook_word(
            ptr: *Surface,
            result: *Text,
        ) bool {
            const surface = &ptr.core_surface;
            // Wake-first: same dormancy rule as the other pull reads.
            if (!surface.io.wakeIfDormant()) return false;
            surface.renderer_state.mutex.lockUncancelable(global.io());
            defer surface.renderer_state.mutex.unlock(global.io());

            // Get our word selection
            const sel = sel: {
                const screen: *terminal.Screen = surface.renderer_state.terminal.screens.active;
                const pos = try ptr.getCursorPos();
                const pt_viewport = surface.posToViewport(pos.x, pos.y);
                const pin = screen.pages.pin(.{
                    .viewport = .{
                        .x = pt_viewport.x,
                        .y = pt_viewport.y,
                    },
                }) orelse {
                    if (comptime std.debug.runtime_safety) unreachable;
                    return false;
                };
                break :sel surface.io.terminal.screens.active.selectWord(
                    pin,
                    surface.config.selection_word_chars,
                ) orelse return false;
            };

            // Read the selection
            return readTextLocked(ptr, sel, result);
        }

        export fn ghostty_inspector_metal_init(ptr: *Inspector, device: objc.c.id) bool {
            return ptr.initMetal(.fromId(device));
        }

        export fn ghostty_inspector_metal_render(
            ptr: *Inspector,
            command_buffer: objc.c.id,
            descriptor: objc.c.id,
        ) void {
            return ptr.renderMetal(
                .fromId(command_buffer),
                .fromId(descriptor),
            ) catch |err| {
                log.err("error rendering inspector err={}", .{err});
                return;
            };
        }

        export fn ghostty_inspector_metal_shutdown(ptr: *Inspector) void {
            if (ptr.backend) |v| {
                v.deinit();
                ptr.backend = null;
            }
        }
    };

    // Windows-only C APIs.
    const Windows = struct {
        export fn ghostty_inspector_directx12_init(
            ptr: *Inspector,
            device: ?*anyopaque,
            command_queue: ?*anyopaque,
            num_frames: u32,
            rtv_format: u32,
        ) bool {
            return ptr.initDirectX12(
                device orelse return false,
                command_queue orelse return false,
                num_frames,
                rtv_format,
            );
        }

        export fn ghostty_inspector_directx12_render(
            ptr: *Inspector,
            command_list: ?*anyopaque,
        ) void {
            return ptr.renderDirectX12(command_list orelse return) catch |err| {
                log.err("error rendering inspector err={}", .{err});
                return;
            };
        }

        export fn ghostty_inspector_directx12_shutdown(ptr: *Inspector) void {
            if (ptr.backend) |v| {
                v.deinit();
                ptr.backend = null;
            }
            ptr.deinitDx12Heap();
        }

        // Swap-chain-owning inspector API. The embedder gives us its
        // SwapChainPanel and we own the swap chain, the same split the
        // terminal surface uses: WinUI's SwapChainPanel is a compositor sink
        // rather than a render loop, so it can't hand us a device and command
        // buffer the way MTKView does for the Metal inspector above.
        //
        // init reports failure while there is no DirectX12 backend behind
        // these, which keeps the inspector window inert instead of presenting
        // a swap chain that was never created.

        export fn ghostty_inspector_directx12_surface_init(
            ptr: *Inspector,
            panel: ?*anyopaque,
            width: u32,
            height: u32,
        ) bool {
            return ptr.initDirectX12Surface(panel orelse return false, width, height);
        }

        export fn ghostty_inspector_directx12_surface_present(ptr: *Inspector) void {
            ptr.presentDirectX12Surface();
        }

        export fn ghostty_inspector_directx12_surface_resize(
            ptr: *Inspector,
            width: u32,
            height: u32,
        ) void {
            ptr.resizeDirectX12Surface(width, height);
        }

        export fn ghostty_inspector_directx12_surface_shutdown(ptr: *Inspector) void {
            ptr.shutdownDirectX12Surface();
        }
    };
};

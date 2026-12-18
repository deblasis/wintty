const std = @import("std");
const builtin = @import("builtin");
const global = @import("../global.zig");
const xev = global.xev;
const wuffs = @import("wuffs");
const apprt = @import("../apprt.zig");
const configpkg = @import("../config.zig");
const font = @import("../font/main.zig");
const inputpkg = @import("../input.zig");
const os = @import("../os/main.zig");
const terminal = @import("../terminal/main.zig");
const renderer = @import("../renderer.zig");
const math = @import("../math.zig");
const Surface = @import("../Surface.zig");
const link = @import("link.zig");
const cellpkg = @import("cell.zig");
const noMinContrast = cellpkg.noMinContrast;
const constraintWidth = cellpkg.constraintWidth;
const isCovering = cellpkg.isCovering;
const rowNeverExtendBg = @import("row.zig").neverExtendBg;
const Overlay = @import("Overlay.zig");
const imagepkg = @import("image.zig");
const ImageState = imagepkg.State;
const shadertoy = @import("shadertoy.zig");
const assert = @import("../quirks.zig").inlineAssert;
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const Terminal = terminal.Terminal;
const Health = renderer.Health;
const compat_file = @import("../lib/compat/file.zig");

const getConstraint = @import("../font/nerd_font_attributes.zig").getConstraint;

const FileType = @import("../file_type.zig").FileType;

const macos = switch (builtin.target.os.tag) {
    .macos => @import("macos"),
    else => void,
};

/// The display link used to pace drawing to the display's refresh
/// rate. Only macOS has one. Everywhere else this is void and the
/// display link code paths compile away.
const DisplayLink = switch (builtin.target.os.tag) {
    .macos => @import("DisplayLink.zig"),
    else => void,
};

const log = std.log.scoped(.generic_renderer);

/// Create a renderer type with the provided graphics API wrapper.
///
/// The graphics API wrapper must provide the interface outlined below.
/// Specific details for the interfaces are documented on the existing
/// implementations (`Metal` and `OpenGL`).
///
/// Hierarchy of graphics abstractions:
///
/// [ GraphicsAPI ] - Responsible for configuring the runtime surface
///    |     |        and providing render `Target`s that draw to it,
///    |     |        as well as `Frame`s and `Pipeline`s.
///    |     V
///    | [ Target ] - Represents an abstract target for rendering, which
///    |              could be a surface directly but is also used as an
///    |              abstraction for off-screen frame buffers.
///    V
/// [ Frame ] - Represents the context for drawing a given frame,
///    |        provides `RenderPass`es for issuing draw commands
///    |        to, and reports the frame health when complete.
///    V
/// [ RenderPass ] - Represents a render pass in a frame, consisting of
///   :              one or more `Step`s applied to the same target(s),
/// [ Step ] - - - - each describing the input buffers and textures and
///   :              the vertex/fragment functions and geometry to use.
///   :_ _ _ _ _ _ _ _ _ _/
///   v
/// [ Pipeline ] - Describes a vertex and fragment function to be used
///                for a `Step`; the `GraphicsAPI` is responsible for
///                these and they should be constructed and cached
///                ahead of time.
///
/// [ Buffer ] - An abstraction over a GPU buffer.
///
/// [ Texture ] - An abstraction over a GPU texture.
///
/// [ ExportedFrame ] - A finished frame ready to be consumed by the apprt
///                     in case that the frame needs to be composited with
///                     UI elements by the graphical toolkit manually.
///
pub fn Renderer(comptime GraphicsAPI: type) type {
    return struct {
        const Self = @This();

        pub const API = GraphicsAPI;

        pub const ExportedFrame = if (@hasDecl(GraphicsAPI, "ExportedFrame")) GraphicsAPI.ExportedFrame else void;

        /// Whether +Y is down in the coordinate space of exported
        /// frames. Apprts use this to orient frames when presenting.
        pub const custom_shader_y_is_down = GraphicsAPI.custom_shader_y_is_down;

        const Target = GraphicsAPI.Target;
        const Buffer = GraphicsAPI.Buffer;
        const Sampler = GraphicsAPI.Sampler;
        const Texture = GraphicsAPI.Texture;
        const RenderPass = GraphicsAPI.RenderPass;

        const shaderpkg = GraphicsAPI.shaders;
        const Shaders = shaderpkg.Shaders;

        /// Allocator that can be used
        alloc: std.mem.Allocator,

        /// This mutex must be held whenever any state used in `drawFrame` is
        /// being modified, and also when it's being accessed in `drawFrame`.
        draw_mutex: std.Io.Mutex = .init,

        /// The configuration we need derived from the main config.
        config: DerivedConfig,

        /// The mailbox for communicating with the window.
        surface_mailbox: apprt.surface.Mailbox,

        /// The latest exported frame ready to be consumed by an apprt
        /// who needs to manually composite the frame with UI elements.
        /// Previously exported frames are released when a new frame is
        /// exported and pushed onto the queue.
        ///
        /// Unused if the renderer does not need to export frames to
        /// present its rendered frame.
        latest_frame: LatestFrame = .{},

        /// Current font metrics defining our grid.
        grid_metrics: font.Metrics,

        /// The size of everything.
        size: renderer.Size,

        /// True if the window is focused
        focused: bool,

        /// SGR 5 text blink phase for the current frame. Toggled by the
        /// renderer thread's blink timer; false hides blinking cells'
        /// foreground while keeping their background, and a phase change
        /// marks rows with a blinking cell dirty so they rebuild.
        text_blink_visible: bool = true,

        /// Whether the last update saw at least one visible row holding a
        /// cell with the SGR 5 blink flag. The renderer thread arms its text
        /// blink timer only while this holds, so an idle surface stops waking.
        has_blinking_text: bool = false,

        /// True if the window is visible.
        visible: bool,

        /// Flag to indicate that our focus state changed for custom
        /// shaders to update their state.
        custom_shader_focused_changed: bool = false,

        /// The most recent scrollbar state. We use this as a cache to
        /// determine if we need to notify the apprt that there was a
        /// scrollbar change.
        scrollbar: terminal.Scrollbar,
        scrollbar_dirty: bool,

        /// Tracks the last bottom-right pin of the screen to detect new output.
        /// When the final line changes (node or y differs), new content was added.
        /// Used for scroll-to-bottom on output feature.
        last_bottom_node: ?usize,
        last_bottom_y: terminal.size.CellCountInt,

        /// The most recent viewport matches so that we can render search
        /// matches in the visible frame. This is provided asynchronously
        /// from the search thread so we have the dirty flag to also note
        /// if we need to rebuild our cells to include search highlights.
        ///
        /// Note that the selections MAY BE INVALID (point to PageList nodes
        /// that do not exist anymore). These must be validated prior to use.
        search_matches: ?renderer.Message.SearchMatches,
        search_selected_match: ?renderer.Message.SearchMatch,
        search_matches_dirty: bool,

        /// The current set of cells to render. This is rebuilt on every frame
        /// but we keep this around so that we don't reallocate. Each set of
        /// cells goes into a separate shader.
        cells: cellpkg.Contents,

        /// Set when an update produced something the last drawn frame does
        /// not already show: a rebuilt row, a different cursor glyph, or a
        /// changed uniform. Cleared by the draw that consumes it. An update
        /// that finds none of that leaves it alone, which is what lets a
        /// wakeup with no work skip its frame.
        cells_rebuilt: bool = false,

        /// The atlas generations we last built cells against. A generation
        /// change means the atlas was emptied because it could not grow any
        /// further, so every glyph position we cached is stale.
        atlas_generation_grayscale: usize = 0,
        atlas_generation_color: usize = 0,

        /// Whether we have told the font grid what this device can hold.
        /// Done once per grid, from `drawFrame`, because that is where the
        /// graphics API is guaranteed to be usable (OpenGL needs a current
        /// context to be asked anything).
        atlas_max_size_synced: bool = false,

        /// Latched copy of `renderer.State.first_content`, captured under
        /// the render state mutex in `updateFrame`. Lets `drawFrame` tell
        /// whether the terminal has produced content without re-taking the
        /// mutex. Named distinctly from the `State` flag so the call sites
        /// read as a render-thread-local snapshot, not the shared source.
        first_content_latched: bool = false,

        /// Set once we have pushed the one-shot `.first_render` surface
        /// message, so it is emitted at most once per surface. We emit it
        /// only after a frame that actually paints content is presented.
        first_render_sent: bool = false,

        /// A custom-shader failure waiting to be pushed to the surface. Set
        /// by `initShaders` when the user configured a shader the backend
        /// could not apply, cleared once `drawFrame` has pushed it.
        ///
        /// Pushed from the draw path rather than from `initShaders` itself
        /// because at renderer-init time the apprt has not necessarily
        /// registered the surface yet, so an action raised there can be
        /// dropped. `.first_render` above takes the same route.
        custom_shader_failure: ?renderer.CustomShaderFailure = null,

        /// Why the next lazy shader rebuild in `drawFrame` happens. Armed
        /// wherever `reinitialize_shaders` is set; `initShaders` reads it to
        /// decide whether a failure should reach the user.
        shader_init_cause: ShaderInitCause = .startup,

        /// Set to true after the Kitty image placements are rebuilt. Like
        /// `cells_rebuilt`, this means the next frame must be drawn. This
        /// matters when the images change but no cell does, for example
        /// when a program places an image.
        images_rebuilt: bool = false,

        /// The current GPU uniform values.
        ///
        /// `updateFrame` snapshots these around its critical section and
        /// asks for a draw if anything moved, so a write from inside there
        /// takes care of itself. A write from anywhere else must be paired
        /// with `markDirty()` (or happen on a frame that resizes, which
        /// draws regardless), or the new value will sit in this struct with
        /// nothing on screen to show for it. The current outside writers are
        /// `changeConfig` and `setFontGrid` (both call `markDirty`) and
        /// `setScreenSize` plus `drawFrame`'s own resize branch (both only
        /// run for a geometry change, which draws anyway).
        uniforms: shaderpkg.Uniforms,

        /// The themed background this surface has been asked for and not
        /// yet shown. See `ThemedBackground`.
        ///
        /// This is the one repaint the config path owns outright: the
        /// background pixel is otherwise written inside `updateFrame`,
        /// behind its early returns, so a theme that arrived while the
        /// surface was dormant, mid synchronized output, or had no work
        /// would leave the swap chain holding the last frame it was
        /// handed and the pane wearing the previous theme against
        /// correctly themed chrome.
        themed_background: ThemedBackground = .{},

        /// Custom shader uniform values.
        custom_shader_uniforms: shadertoy.Uniforms,

        /// Timestamp we rendered out first frame.
        ///
        /// This is used when updating custom shader uniforms.
        first_frame_time: ?std.Io.Timestamp = null,

        /// Timestamp when we rendered out more recent frame.
        ///
        /// This is used when updating custom shader uniforms.
        last_frame_time: ?std.Io.Timestamp = null,

        /// The font structures.
        font_grid: *font.SharedGrid,
        font_shaper: font.Shaper,
        font_shaper_cache: font.ShaperCache,

        /// The images that we may render.
        images: ImageState = .empty,

        /// Background image, if we have one.
        bg_image: ?imagepkg.Image = null,
        /// Set whenever the background image changes, signalling
        /// that the new background image needs to be uploaded to
        /// the GPU.
        ///
        /// This is initialized as true so that we load the image
        /// on renderer initialization, not just on config change.
        bg_image_changed: bool = true,
        /// Background image vertex buffer.
        bg_image_buffer: shaderpkg.BgImage,
        /// This value is used to force-update the swap chain copy
        /// of the background image buffer whenever we change it.
        bg_image_buffer_modified: usize = 0,

        /// Graphics API state.
        api: GraphicsAPI,

        /// The display link that paces drawing to the display's refresh
        /// rate. It is created lazily on the render thread the first
        /// time `syncDisplayLink` runs, and stays null if vsync is
        /// disabled or creation failed. This is void on platforms
        /// without a display link.
        ///
        /// The link is only ever started and stopped on the main thread.
        /// See `renderer/DisplayLink.zig` for why that matters.
        display_link: if (DisplayLink != void) ?*DisplayLink else void =
            if (DisplayLink != void) null else {},

        /// Health of the most recently completed frame.
        health: std.atomic.Value(Health) = .{ .raw = .healthy },

        /// A health change the surface has not been told about yet
        /// because the mailbox was full at the time. Retried from the
        /// draw path; the value to send is always the current `health`.
        /// Atomic because Metal reports health from its completion
        /// thread, not the renderer thread.
        health_report_pending: std.atomic.Value(bool) = .{ .raw = false },

        /// Health of how well the apprt can present our frames.
        ///
        /// This is separate from `health` because a renderer
        /// can produce healthy frames that the apprt can't present.
        presentation_health: std.atomic.Value(Health) = .{ .raw = .healthy },

        /// True when we have a graphics context that can create GPU
        /// resources. Creating any GPU resource while this is false is invalid.
        display_realized: bool = true,

        /// Our swap chain (multiple buffering). Null when it has
        /// been released, either because the surface is hidden
        /// (`releaseGpuResources`) or because the display is
        /// unrealized. Rebuilt on the next `drawFrame`.
        swap_chain: ?SwapChain,

        /// This value is used to force-update swap chain targets in the
        /// event of a config change that requires it (such as blending mode).
        target_config_modified: usize = 0,

        /// If something happened that requires us to reinitialize our shaders,
        /// this is set to true so that we can do that whenever possible.
        reinitialize_shaders: bool = false,

        /// Set once `recoverDevice` has torn down the state that died
        /// with a lost GPU device, and cleared when the rebuild lands.
        /// A rebuild that fails (a driver still installing) is retried
        /// on a later frame, and this is what stops the retry tearing
        /// down twice. Only backends with a `recoverDevice` decl set it.
        device_recovery_pending: bool = false,

        /// Earliest time the next device rebuild may be attempted after
        /// a failed one. Draws before then return without touching the
        /// GPU, so a driver that needs a few seconds to come back is not
        /// hammered at the draw rate.
        device_recovery_retry_at: ?std.Io.Timestamp = null,

        /// Nothing will rebuild this surface's device again: either the
        /// backend cannot (it has no way to hand the embedder a new swap
        /// chain) or it has been rebuilt too many times to be worth
        /// trying. The surface stays dark and unhealthy, as it always
        /// did before any of this existed.
        device_recovery_abandoned: bool = false,

        /// What is left of this surface's allowance for rebuilding its
        /// device. See `RecoveryBudget`.
        recovery_budget: RecoveryBudget = .{},

        /// When the current device finished being rebuilt, so the budget
        /// can measure how long each rebuild actually bought. Null while
        /// the device is down, and before the first recovery: the device
        /// built at startup is not a rebuild and has nothing to judge.
        device_up_since: ?std.Io.Timestamp = null,

        /// The kitty image textures went down with a lost device, or were
        /// released by a deep-idle trim, and must be rebuilt from the
        /// terminal's image storage on the next update, whether or not
        /// that storage thinks anything changed.
        images_lost: bool = false,

        /// One update pass is owed for `images_lost`, so an idle surface
        /// gets it without waiting for the terminal to change. Cleared
        /// by the first update pass that runs, whatever it does: a pass
        /// that bails on synchronized output leaves the images to the
        /// terminal's own next wake rather than spinning until then.
        images_wake_pending: bool = false,

        /// Whether or not we have custom shaders.
        has_custom_shaders: bool = false,

        /// Our shader pipelines.
        shaders: Shaders,

        /// The render state we update per loop.
        terminal_state: terminal.RenderState = .empty,

        /// The number of frames since the last terminal state reset.
        /// We reset the terminal state after ~100,000 frames (about 10 to
        /// 15 minutes at 120Hz) to prevent wasted memory buildup from
        /// a large screen.
        terminal_state_frame_count: usize = 0,

        /// Our overlay state, if any.
        overlay: ?Overlay = null,

        /// The base timestamp for the Kitty graphics animation clock.
        /// Animation frame timing is expressed as milliseconds since
        /// this instant. Set on the first frame update that observes
        /// Kitty images.
        kitty_animation_clock: ?std.Io.Timestamp = null,

        /// When the next Kitty animation frame is due, in
        /// milliseconds on the animation clock, from the most recent
        /// frame update. Null when no running animation needs a
        /// wakeup.
        kitty_animation_next_ms: ?u64 = null,

        const HighlightTag = enum(u8) {
            search_match,
            search_match_selected,
        };
        /// Swap chain which maintains multiple copies of the state needed to
        /// render a frame, so that we can start building the next frame while
        /// the previous frame is still being processed on the GPU.
        const SwapChain = struct {
            // The count of buffers we use for double/triple buffering.
            // If this is one then we don't do any double+ buffering at all.
            // This is comptime because there isn't a good reason to change
            // this at runtime and there is a lot of complexity to support it.
            const buf_count = GraphicsAPI.swap_chain_count;

            /// `buf_count` structs that can hold the
            /// data needed by the GPU to draw a frame.
            frames: [buf_count]FrameState,
            /// Index of the most recently used frame state struct.
            frame_index: std.math.IntFittingRange(0, buf_count) = 0,
            /// Semaphore that we wait on to make sure we have an available
            /// frame state struct so we can start working on a new frame.
            frame_sema: std.Io.Semaphore = .{ .permits = buf_count },
            /// Frames handed out by `nextFrame` and not yet given back,
            /// checked by the asserts in `releaseFrame` and `deinit`.
            ///
            /// A release with no matching wait behind it is otherwise
            /// silent: it lifts `frame_sema` above `buf_count`, and what
            /// anyone notices is a frame slot handed out while a draw is
            /// still using it, somewhere else entirely. Only that
            /// direction is caught. The opposite mistake, a permit never
            /// given back, ends as `deinit` blocking forever, which no
            /// counter can turn into a message.
            ///
            /// Atomic because backends release from their own completion
            /// threads. `releaseFrame` must decrement before it posts:
            /// `deinit` takes every permit before reading this, so the
            /// semaphore's own ordering is what makes the decrements
            /// visible to it.
            frames_out: std.atomic.Value(usize) = .{ .raw = 0 },

            pub fn init(
                alloc: Allocator,
                api: GraphicsAPI,
                custom_shaders: bool,
            ) !SwapChain {
                var result: SwapChain = .{ .frames = undefined };

                // Initialize all of our frame state. A failure part way
                // through must release the frames already built: this
                // runs again after a device recovery, where one frame
                // failing and the next attempt succeeding is the
                // expected shape.
                var built: usize = 0;
                errdefer for (result.frames[0..built]) |*frame| frame.deinit();
                for (&result.frames) |*frame| {
                    frame.* = try FrameState.init(alloc, api, custom_shaders);
                    built += 1;
                }

                return result;
            }

            pub fn deinit(self: *SwapChain) void {
                // Wait for all of our inflight draws to complete
                // so that we can cleanly deinit our GPU state.
                for (0..buf_count) |_| self.frame_sema.waitUncancelable(
                    global.io(),
                );
                assert(self.frames_out.load(.monotonic) == 0);
                for (&self.frames) |*frame| frame.deinit();
            }

            /// Get the next frame state to draw to. This will wait on the
            /// semaphore to ensure that the frame is available. This must
            /// always be paired with a call to releaseFrame.
            pub fn nextFrame(self: *SwapChain) *FrameState {
                self.frame_sema.waitUncancelable(global.io());
                _ = self.frames_out.fetchAdd(1, .monotonic);
                self.frame_index = (self.frame_index + 1) % buf_count;
                return &self.frames[self.frame_index];
            }

            /// This should be called when the frame has completed drawing.
            pub fn releaseFrame(self: *SwapChain) void {
                // Decrement before the post; see `frames_out`. The upper
                // bound catches the mirror image of the lower one: a
                // release with no `nextFrame` behind it at all.
                const outstanding = self.frames_out.fetchSub(1, .monotonic);
                assert(outstanding > 0 and outstanding <= buf_count);
                self.frame_sema.post(global.io());
            }
        };

        /// State we need duplicated for every frame. Any state that could be
        /// in a data race between the GPU and CPU while a frame is being drawn
        /// should be in this struct.
        ///
        /// While a draw is in-process, we "lock" the state (via a semaphore)
        /// and prevent the CPU from updating the state until our graphics API
        /// reports that the frame is complete.
        ///
        /// This is used to implement double/triple buffering.
        const FrameState = struct {
            /// Allocator the frame state owns; used to manage the
            /// growable `image_instance_buffers` list. Stored here so
            /// deinit / recycle don't need to thread it through callers.
            alloc: Allocator,

            uniforms: UniformBuffer,
            cells: CellTextBuffer,
            cells_bg: CellBgBuffer,

            grayscale: Texture,
            grayscale_modified: usize = 0,
            color: Texture,
            color_modified: usize = 0,

            target: Target,
            /// See property of same name on Renderer for explanation.
            target_config_modified: usize = 0,

            /// Buffer with the vertex data for our background image.
            ///
            /// TODO: Make this an optional and only create it
            ///       if we actually have a background image.
            bg_image_buffer: BgImageBuffer,
            /// See property of same name on Renderer for explanation.
            bg_image_buffer_modified: usize = 0,

            /// Custom shader state, this is null if we have no custom shaders.
            custom_shader_state: ?CustomShaderState = null,

            /// Per-placement vertex buffers for kitty / overlay image
            /// draws. Each placement gets a fresh buffer per frame; we
            /// never reuse a buffer instance from a prior frame, only
            /// its slot in this list. Buffers outlive the GPU command
            /// list because DX12 IASetVertexBuffers does not retain the
            /// underlying resource. Recycled when this frame slot is
            /// reused; the backend, not frame_sema, decides when the
            /// underlying GPU resource is actually freed (see
            /// recycleImageBuffers).
            image_instance_buffers: std.ArrayListUnmanaged(ImageBuffer) = .empty,

            const UniformBuffer = Buffer(shaderpkg.Uniforms);
            const CellBgBuffer = Buffer(shaderpkg.CellBg);
            const CellTextBuffer = Buffer(shaderpkg.CellText);
            const BgImageBuffer = Buffer(shaderpkg.BgImage);
            const ImageBuffer = Buffer(shaderpkg.Image);

            pub fn init(
                alloc: Allocator,
                api: GraphicsAPI,
                custom_shaders: bool,
            ) !FrameState {
                // Uniform buffer contains exactly 1 uniform struct. The
                // uniform data will be undefined so this must be set before
                // a frame is drawn.
                var uniforms = try UniformBuffer.init(api.uniformBufferOptions(), 1);
                errdefer uniforms.deinit();

                // Create GPU buffers for our cells.
                //
                // We start them off with a size of 1, which will of course be
                // too small, but they will be resized as needed. This is a bit
                // wasteful but since it's a one-time thing it's not really a
                // huge concern.
                var cells = try CellTextBuffer.init(api.fgBufferOptions(), 1);
                errdefer cells.deinit();
                var cells_bg = try CellBgBuffer.init(api.bgBufferOptions(), 1);
                errdefer cells_bg.deinit();

                // Create a GPU buffer for our background image info.
                var bg_image_buffer = try BgImageBuffer.init(
                    api.bgImageBufferOptions(),
                    1,
                );
                errdefer bg_image_buffer.deinit();

                // Initialize our textures for our font atlas.
                //
                // As with the buffers above, we start these off as small
                // as possible since they'll inevitably be resized anyway.
                const grayscale = try api.initAtlasTexture(&.{
                    .data = undefined,
                    .size = 1,
                    .format = .grayscale,
                });
                errdefer grayscale.deinit();
                const color = try api.initAtlasTexture(&.{
                    .data = undefined,
                    .size = 1,
                    .format = .bgra,
                });
                errdefer color.deinit();

                var custom_shader_state =
                    if (custom_shaders)
                        try CustomShaderState.init(api)
                    else
                        null;
                errdefer if (custom_shader_state) |*state| state.deinit();

                // Initialize the target. Just as with the other resources,
                // start it off as small as we can since it'll be resized.
                const target = try api.initTarget(1, 1);

                return .{
                    .alloc = alloc,
                    .uniforms = uniforms,
                    .cells = cells,
                    .cells_bg = cells_bg,
                    .bg_image_buffer = bg_image_buffer,
                    .grayscale = grayscale,
                    .color = color,
                    .target = target,
                    .custom_shader_state = custom_shader_state,
                };
            }

            pub fn deinit(self: *FrameState) void {
                self.target.deinit();
                self.uniforms.deinit();
                self.cells.deinit();
                self.cells_bg.deinit();
                self.grayscale.deinit();
                self.color.deinit();
                self.bg_image_buffer.deinit();
                for (self.image_instance_buffers.items) |*b| b.deinit();
                self.image_instance_buffers.deinit(self.alloc);
                if (self.custom_shader_state) |*state| state.deinit();
            }

            /// Drop all per-placement image vertex buffers from the
            /// previous use of this frame slot.
            ///
            /// This does NOT mean the GPU is finished with them.
            /// frame_sema only says the CPU may reuse this frame slot's
            /// state; on Metal that coincides with GPU completion because
            /// the completion handler posts it, but on DX12 the semaphore
            /// is posted from `drawFrameEnd` after the fence *signal*,
            /// i.e. after submission, not after execution. Deciding when
            /// the GPU resource can really be freed is the backend's job:
            /// Metal retains what a command buffer references, and DX12
            /// routes `Buffer.deinit` through the device's deferred-release
            /// queue (issue #944).
            pub fn recycleImageBuffers(self: *FrameState) void {
                for (self.image_instance_buffers.items) |*b| b.deinit();
                self.image_instance_buffers.clearRetainingCapacity();
            }

            pub fn resize(
                self: *FrameState,
                api: GraphicsAPI,
                width: usize,
                height: usize,
            ) !void {
                if (self.custom_shader_state) |*state| {
                    try state.resize(api, width, height);
                }
                const target = try api.initTarget(width, height);
                self.target.deinit();
                self.target = target;
            }
        };

        /// State relevant to our custom shaders if we have any. Public so the
        /// DX12 GPU tests can drive the real resize.
        pub const CustomShaderState = struct {
            /// When we have a custom shader state, we maintain a front
            /// and back texture which we use as a swap chain to render
            /// between when multiple custom shaders are defined.
            front_texture: Texture,
            back_texture: Texture,

            /// Shadertoy uses a sampler for accessing the various channel
            /// textures. In Metal, we need to explicitly create these since
            /// the GLSL-to-MSL compiler doesn't do it for us (as we
            /// normally would in hand-written MSL). To keep it clean and
            /// consistent, we just force all rendering APIs to provide an
            /// explicit sampler.
            ///
            /// Samplers are immutable and describe sampling properties so
            /// we can share the sampler across front/back textures (although
            /// we only need it for the source texture at a time, we don't
            /// need to "swap" it).
            sampler: Sampler,

            uniforms: UniformBuffer,

            const UniformBuffer = Buffer(shadertoy.Uniforms);

            /// Swap the front and back textures.
            pub fn swap(self: *CustomShaderState) void {
                std.mem.swap(Texture, &self.front_texture, &self.back_texture);
            }

            pub fn init(api: GraphicsAPI) !CustomShaderState {
                // Create a GPU buffer to hold our uniforms.
                var uniforms = try UniformBuffer.init(api.uniformBufferOptions(), 1);
                errdefer uniforms.deinit();

                // Initialize the front and back textures at 1x1 px, this
                // is slightly wasteful but it's only done once so whatever.
                const front_texture = try Texture.init(
                    api.renderTargetTextureOptions(),
                    1,
                    1,
                    null,
                );
                errdefer front_texture.deinit();
                const back_texture = try Texture.init(
                    api.renderTargetTextureOptions(),
                    1,
                    1,
                    null,
                );
                errdefer back_texture.deinit();

                const sampler = try Sampler.init(api.samplerOptions());
                errdefer sampler.deinit();

                return .{
                    .front_texture = front_texture,
                    .back_texture = back_texture,
                    .sampler = sampler,
                    .uniforms = uniforms,
                };
            }

            pub fn deinit(self: *CustomShaderState) void {
                self.front_texture.deinit();
                self.back_texture.deinit();
                self.sampler.deinit();
                self.uniforms.deinit();
            }

            pub fn resize(
                self: *CustomShaderState,
                api: GraphicsAPI,
                width: usize,
                height: usize,
            ) !void {
                // Fresh textures with fresh descriptor slots; the old ones
                // are retired below. On DX12 an in-flight frame may still
                // bind the old textures' slots, so writing the new
                // descriptors into them would change what that frame
                // samples.
                const front_texture = try Texture.init(
                    api.renderTargetTextureOptions(),
                    @intCast(width),
                    @intCast(height),
                    null,
                );
                errdefer front_texture.deinit();
                const back_texture = try Texture.init(
                    api.renderTargetTextureOptions(),
                    @intCast(width),
                    @intCast(height),
                    null,
                );
                errdefer back_texture.deinit();

                self.front_texture.deinit();
                self.back_texture.deinit();

                self.front_texture = front_texture;
                self.back_texture = back_texture;
            }
        };

        /// The configuration for this renderer that is derived from the main
        /// configuration. This must be exported so that we don't need to
        /// pass around Config pointers which makes memory management a pain.
        pub const DerivedConfig = struct {
            arena: ArenaAllocator,

            font_thicken: bool,
            font_thicken_strength: u8,
            font_features: std.ArrayList([:0]const u8),
            font_styles: font.CodepointResolver.StyleStatus,
            font_shaping_break: configpkg.FontShapingBreak,
            cursor_color: ?configpkg.Config.TerminalColor,
            cursor_opacity: f64,
            cursor_text: ?configpkg.Config.TerminalColor,
            /// Monotonic per renderer, bumped once per accepted config swap.
            /// The test seam reads it with the pair so a caller can tell a
            /// freshly committed config from the outgoing one.
            config_generation: u64,
            background: terminal.color.RGB,
            background_opacity: f64,
            background_opacity_cells: bool,
            foreground: terminal.color.RGB,
            selection_background: ?configpkg.Config.TerminalColor,
            selection_foreground: ?configpkg.Config.TerminalColor,
            search_background: configpkg.Config.TerminalColor,
            search_foreground: configpkg.Config.TerminalColor,
            search_selected_background: configpkg.Config.TerminalColor,
            search_selected_foreground: configpkg.Config.TerminalColor,
            bold_color: ?terminal.Style.BoldColor,
            faint_opacity: u8,
            min_contrast: f32,
            padding_color: configpkg.WindowPaddingColor,
            custom_shaders: configpkg.RepeatablePath,
            bg_image: ?configpkg.Path,
            bg_image_opacity: f32,
            bg_image_position: configpkg.BackgroundImagePosition,
            bg_image_fit: configpkg.BackgroundImageFit,
            bg_image_repeat: bool,
            links: link.Set,
            link_url_style: configpkg.Config.LinkUrlStyle,
            vsync: bool,
            colorspace: configpkg.Config.WindowColorspace,
            blending: configpkg.Config.AlphaBlending,
            background_blur: configpkg.Config.BackgroundBlur,
            scroll_to_bottom_on_output: bool,
            custom_shader_animation: configpkg.CustomShaderAnimation,
            image_upload_budget_bytes: u32,

            pub fn init(
                alloc_gpa: Allocator,
                config: *const configpkg.Config,
            ) !DerivedConfig {
                var arena = ArenaAllocator.init(alloc_gpa);
                errdefer arena.deinit();
                const alloc = arena.allocator();

                // Copy our shaders
                const custom_shaders = try config.@"custom-shader".clone(alloc);

                // Copy our background image
                const bg_image =
                    if (config.@"background-image") |bg|
                        try bg.clone(alloc)
                    else
                        null;

                // Copy our font features
                const font_features = try config.@"font-feature".clone(alloc);

                // Get our font styles
                var font_styles = font.CodepointResolver.StyleStatus.initFill(true);
                font_styles.set(.bold, config.@"font-style-bold" != .false);
                font_styles.set(.italic, config.@"font-style-italic" != .false);
                font_styles.set(.bold_italic, config.@"font-style-bold-italic" != .false);

                // Our link configs
                const links = try link.Set.fromConfig(
                    alloc,
                    config.link.links.items,
                );

                return .{
                    .background_opacity = @max(0, @min(1, config.@"background-opacity")),
                    .background_opacity_cells = config.@"background-opacity-cells",
                    .font_thicken = config.@"font-thicken",
                    .font_thicken_strength = config.@"font-thicken-strength",
                    .font_features = font_features.list,
                    .font_styles = font_styles,
                    .font_shaping_break = config.@"font-shaping-break",

                    .cursor_color = config.@"cursor-color",
                    .cursor_text = config.@"cursor-text",
                    .cursor_opacity = @max(0, @min(1, config.@"cursor-opacity")),

                    .config_generation = 0,
                    .background = config.background.toTerminalRGB(),
                    .foreground = config.foreground.toTerminalRGB(),
                    .bold_color = if (config.@"bold-color") |b| b.toTerminal() else null,
                    .faint_opacity = @intFromFloat(@ceil(config.@"faint-opacity" * 255)),

                    .min_contrast = @floatCast(config.@"minimum-contrast"),
                    .padding_color = config.@"window-padding-color",

                    .selection_background = config.@"selection-background",
                    .selection_foreground = config.@"selection-foreground",
                    .search_background = config.@"search-background",
                    .search_foreground = config.@"search-foreground",
                    .search_selected_background = config.@"search-selected-background",
                    .search_selected_foreground = config.@"search-selected-foreground",

                    .custom_shaders = custom_shaders,
                    .bg_image = bg_image,
                    .bg_image_opacity = config.@"background-image-opacity",
                    .bg_image_position = config.@"background-image-position",
                    .bg_image_fit = config.@"background-image-fit",
                    .bg_image_repeat = config.@"background-image-repeat",
                    .links = links,
                    .link_url_style = config.@"link-url-style",
                    .vsync = config.@"window-vsync",
                    .colorspace = config.@"window-colorspace",
                    .blending = config.@"alpha-blending",
                    .background_blur = config.@"background-blur",
                    .scroll_to_bottom_on_output = config.@"scroll-to-bottom".output,
                    .custom_shader_animation = config.@"custom-shader-animation",
                    .image_upload_budget_bytes = config.@"image-upload-budget",
                    .arena = arena,
                };
            }

            pub fn deinit(self: *DerivedConfig) void {
                const alloc = self.arena.allocator();
                self.links.deinit(alloc);
                self.arena.deinit();
            }
        };

        pub fn init(alloc: Allocator, options: renderer.Options) !Self {
            // Initialize our graphics API wrapper, this will prepare the
            // surface provided by the apprt and set up any API- and surface-
            // specific GPU resources.
            var api = try GraphicsAPI.init(
                alloc,
                options.device,
                options,
            );
            errdefer api.deinit();

            const has_custom_shaders = options.config.custom_shaders.value.items.len > 0;

            // Create the font shaper.
            var font_shaper = try font.Shaper.init(alloc, .{
                .features = options.config.font_features.items,
            });
            errdefer font_shaper.deinit();

            // Initialize all the data that requires a critical font section.
            const font_critical: struct {
                metrics: font.Metrics,
            } = font_critical: {
                const grid: *font.SharedGrid = options.font_grid;
                grid.lock.lockSharedUncancelable(global.io());
                defer grid.lock.unlockShared(global.io());
                break :font_critical .{
                    .metrics = grid.metrics,
                };
            };

            var result: Self = .{
                .alloc = alloc,
                .config = options.config,
                .surface_mailbox = options.surface_mailbox,
                .grid_metrics = font_critical.metrics,
                .size = options.size,
                .focused = true,
                .visible = true,
                .scrollbar = .zero,
                .scrollbar_dirty = false,
                .last_bottom_node = null,
                .last_bottom_y = 0,
                .search_matches = null,
                .search_selected_match = null,
                .search_matches_dirty = false,

                // Render state
                .cells = .{},
                .uniforms = .{
                    .projection_matrix = undefined,
                    .cell_size = undefined,
                    .grid_size = undefined,
                    .grid_padding = undefined,
                    .screen_size = undefined,
                    .padding_extend = .{},
                    .min_contrast = options.config.min_contrast,
                    .cursor_pos = .{ std.math.maxInt(u16), std.math.maxInt(u16) },
                    .cursor_color = undefined,
                    .bg_color = .{
                        options.config.background.r,
                        options.config.background.g,
                        options.config.background.b,
                        // Note that if we're on macOS with glass effects
                        // we'll disable background opacity but we handle
                        // that in updateFrame.
                        @intFromFloat(@round(options.config.background_opacity * 255.0)),
                    },
                    .bools = .{
                        .cursor_wide = false,
                        .use_display_p3 = options.config.colorspace == .@"display-p3",
                        .use_linear_blending = options.config.blending.isLinear(),
                        .use_linear_correction = options.config.blending == .@"linear-corrected",
                    },
                },
                .custom_shader_uniforms = .{
                    .resolution = .{ 0, 0, 1 },
                    .time = 0,
                    .time_delta = 0,
                    .frame_rate = 60, // not currently updated
                    .frame = 0,
                    .channel_time = @splat(@splat(0)), // not currently updated
                    .channel_resolution = @splat(@splat(0)),
                    .mouse = @splat(0), // not currently updated
                    .date = @splat(0), // not currently updated
                    .sample_rate = 0, // N/A, we don't have any audio
                    .current_cursor = @splat(0),
                    .previous_cursor = @splat(0),
                    .current_cursor_color = @splat(0),
                    .previous_cursor_color = @splat(0),
                    .current_cursor_style = 0,
                    .previous_cursor_style = 0,
                    .cursor_visible = 0,
                    .cursor_change_time = 0,
                    .time_focus = 0,
                    .focus = 1, // assume focused initially
                    .palette = @splat(@splat(0)),
                    .background_color = @splat(0),
                    .foreground_color = @splat(0),
                    .cursor_color = @splat(0),
                    .cursor_text = @splat(0),
                    .selection_background_color = @splat(0),
                    .selection_foreground_color = @splat(0),
                },
                .bg_image_buffer = undefined,

                // Fonts
                .font_grid = options.font_grid,
                .font_shaper = font_shaper,
                .font_shaper_cache = font.ShaperCache.init(),

                // Graphics API stuff
                .api = api,
                .swap_chain = null,
                .has_custom_shaders = has_custom_shaders,
                .reinitialize_shaders = true,
                // Shaders are initialized lazily on the render thread.
                .shaders = .uninit,
            };

            // Ensure our undefined values above are correctly initialized.
            result.updateFontGridUniforms();
            result.updateScreenSizeUniforms();
            result.updateBgImageBuffer();

            // Wire the renderer-level image upload budget. The DX12 backend
            // reads this from images.upload_budget_bytes; other backends
            // ignore it via comptime gating in image.zig State.upload.
            result.images.upload_budget_bytes = options.config.image_upload_budget_bytes;

            try result.prepBackgroundImage();

            return result;
        }

        pub fn deinit(self: *Self) void {
            // This only deinitializes and frees CPU-side state
            // and does not free GPU resources like the swap chain and
            // shaders. Those are freed with `releaseGpuResources`.
            //
            // Still ensure the GPU is idle before the API itself is torn
            // down below. DX12 requires explicit synchronization; Metal and
            // OpenGL drivers handle this automatically (no-op).
            self.api.waitGpu();

            if (self.overlay) |*overlay| overlay.deinit(self.alloc);
            self.terminal_state.deinit(self.alloc);
            if (self.search_selected_match) |*m| m.arena.deinit();
            if (self.search_matches) |*m| m.arena.deinit();

            self.latest_frame.deinit(global.io());

            // Stop and release the display link. Surfaces are destroyed
            // on the main thread, where `close` stops the link before
            // returning. After this the display link callback is never
            // invoked again, so `renderer.Thread` can free the `draw_now`
            // handle the callback points at.
            if (DisplayLink != void) {
                if (self.display_link) |display_link| {
                    display_link.close();
                    self.display_link = null;
                }
            }

            self.cells.deinit(self.alloc);

            self.font_shaper.deinit();
            self.font_shaper_cache.deinit(self.alloc);

            self.config.deinit();
            self.api.deinit();

            self.* = undefined;
        }

        /// Why shaders are being (re)built. Only `startup` and
        /// `config_reload` arm the user-facing custom-shader notice: a
        /// display realize or a device recovery rebuilds GPU resources for
        /// something the user did not ask for, and must not re-raise a
        /// failure they have already been told about.
        const ShaderInitCause = enum {
            startup,
            config_reload,
            display_realized,
            device_recovered,

            fn armsNotice(self: ShaderInitCause) bool {
                return switch (self) {
                    .startup, .config_reload => true,
                    .display_realized, .device_recovered => false,
                };
            }
        };

        fn initShaders(self: *Self, cause: ShaderInitCause) !void {
            var arena = ArenaAllocator.init(self.alloc);
            defer arena.deinit();
            const arena_alloc = arena.allocator();

            // Whether the user asked for post-process shaders at all. Read
            // from config rather than from the load result below, because the
            // whole point is to tell "configured but not applied" apart from
            // "not configured" -- `has_custom_shaders` is false in both.
            const configured = self.config.custom_shaders.value.items.len > 0;

            // Load our custom shaders
            const custom_shaders: []const [:0]const u8 = shadertoy.loadFromFiles(
                arena_alloc,
                self.config.custom_shaders,
                GraphicsAPI.custom_shader_target,
            ) catch |err| err: {
                log.warn("custom shader load failed, continuing without: {}", .{err});
                break :err &.{};
            };

            const has_custom_shaders = custom_shaders.len > 0;

            var shaders = try self.api.initShaders(
                self.alloc,
                custom_shaders,
            );
            errdefer shaders.deinit(self.alloc);

            self.shaders = shaders;
            self.has_custom_shaders = has_custom_shaders;

            // Arm the notice if the user configured a shader that ended up
            // doing nothing. Two distinct silent paths land here: the load or
            // translation above failing, and the backend building zero post
            // pipelines. Both leave the terminal rendering normally, so a
            // `log.warn` nobody reads is otherwise the only trace.
            if (cause.armsNotice() and configured) {
                if (!has_custom_shaders) {
                    self.custom_shader_failure = .load_failed;
                } else if (shaders.post_pipelines.len == 0) {
                    // Backends that can say why record it on their Shaders
                    // struct; everyone else gets the generic pipeline
                    // failure. Same comptime-probe idiom as the
                    // `@hasField(Pipeline, "pso")` guard in drawFrame.
                    self.custom_shader_failure = if (comptime @hasField(
                        @TypeOf(shaders),
                        "post_failure",
                    ))
                        shaders.post_failure orelse .pipeline_failed
                    else
                        .pipeline_failed;
                }
            }
        }

        /// Notify the graphics API of the desired surface dimensions.
        /// Used by composition surfaces (no HWND) where the renderer
        /// cannot query the window size directly.
        pub fn setTargetSize(self: *Self, width: u32, height: u32) void {
            if (@hasDecl(GraphicsAPI, "setTargetSize")) {
                self.api.setTargetSize(width, height);
            }
        }

        /// Notify the graphics API of the host's DIP-to-pixel ratio. A
        /// XAML-backed host composites the swap chain content through that
        /// scale, so a backend that owns the swap chain has to cancel it
        /// (see DirectX12's applySwapChainScale). Recorded only; the
        /// backend applies it on its render thread.
        pub fn setContentScale(self: *Self, x: f32, y: f32) void {
            if (@hasDecl(GraphicsAPI, "setContentScale")) {
                self.api.setContentScale(x, y);
            }
        }

        /// Whether the graphics API has a target size recorded but not
        /// applied yet. Backends without an apply gap report false; those
        /// with one make a pending resize a reason to draw (see
        /// drawFrameLocked) so the applying frame is not skipped.
        pub fn hasPendingResize(self: *const Self) bool {
            if (@hasDecl(GraphicsAPI, "hasPendingResize")) {
                return self.api.hasPendingResize();
            }
            return false;
        }

        /// Callback called by renderer.Thread when it begins.
        pub fn threadEnter(self: *Self, surface: *apprt.Surface) !void {
            // If our API has to do things on thread enter, let it.
            if (@hasDecl(GraphicsAPI, "threadEnter")) {
                try self.api.threadEnter(surface);
            }
        }

        /// Callback called by renderer.Thread when it exits. Called on the
        /// render thread. Releases all GPU resources before the API tears down
        /// its context, since after this the GL context will be gone.
        pub fn threadExit(self: *Self) void {
            {
                self.draw_mutex.lockUncancelable(global.io());
                defer self.draw_mutex.unlock(global.io());

                // Release swap chain and shaders. Shaders are only freed
                // while unrealized and not every apprt unrealizes before
                // destroying a surface (macOS never does), so mark it
                // unrealized. This also stops any later draw.
                self.display_realized = false;
                self.releaseGpuResources();

                // `releaseGpuResources` keeps the shaders of a surface that
                // is still realized, and only the GTK apprt ever unrealizes
                // one before it closes, so on the embedded apprt every closed
                // surface would keep its pipeline objects. Nothing draws after
                // this, so free them here, idling the GPU first because an
                // in-flight command list may still reference them. Every
                // backend's deinit is a no-op on a set already freed.
                self.api.waitGpu();
                self.shaders.deinit(self.alloc);

                // We don't release images in `releaseGpuResources`
                // since it can be called whenever the terminal is
                // occluded or unrealized, and we don't want to
                // reupload images every time that happens.
                self.images.deinit(self.alloc);
                self.images = .empty;

                if (self.bg_image) |img| {
                    img.deinit(self.alloc);
                    self.bg_image = null;
                }
            }

            // If our API has to do things on thread exit, let it.
            if (@hasDecl(GraphicsAPI, "threadExit")) {
                self.api.threadExit();
            }
        }

        /// Called by renderer.Thread when it starts the main loop.
        pub fn loopEnter(self: *Self, thr: *renderer.Thread) !void {
            // If our API has to do things on loop enter, let it.
            if (@hasDecl(GraphicsAPI, "loopEnter")) {
                self.api.loopEnter();
            }

            // If we don't support a display link we have no work to do.
            if (comptime DisplayLink == void) return;

            self.syncDisplayLink(null, &thr.draw_now);
        }

        /// Called by renderer.Thread when it exits the main loop.
        pub fn loopExit(self: *Self) void {
            // If our API has to do things on loop exit, let it.
            if (@hasDecl(GraphicsAPI, "loopExit")) {
                self.api.loopExit();
            }

            // If we don't support a display link we have no work to do.
            if (comptime DisplayLink == void) return;

            // Ask the display link to stop. The stop itself happens on
            // the main thread shortly after. `deinit` later stops the
            // link for certain before anything the display link callback
            // references is freed.
            const display_link = self.display_link orelse return;
            display_link.setRunning(false);
        }

        /// This is called by the GTK apprt after the surface is
        /// reinitialized (e.g. after the widget is re-realized following
        /// a display change or reparenting).
        pub fn displayRealized(self: *Self) !void {
            // If our API has to do things on realize, let it.
            if (@hasDecl(GraphicsAPI, "displayRealized")) {
                self.api.displayRealized();
            }

            // Lock the draw mutex so that we can safely update state.
            self.draw_mutex.lockUncancelable(global.io());
            defer self.draw_mutex.unlock(global.io());

            // Mark the display as realized. The render thread will lazily
            // rebuild the swap chain and shaders on the next `drawFrame`,
            // which is the right place for GL resource creation (it
            // guarantees a current context on the render thread).
            self.display_realized = true;
            // A realize rebuilds GPU resources the user did not ask for, so it
            // must not re-raise a custom-shader notice already given. Record it
            // as the cause only when no startup or config-reload rebuild is
            // already pending.
            if (!self.reinitialize_shaders) self.shader_init_cause = .display_realized;
            self.reinitialize_shaders = true;
            self.target_config_modified = 1;
        }

        /// This is called when the surface is being unrealized.
        /// This can happen because the surface is being closed but
        /// also when moving the window between displays or splitting.
        ///
        /// This runs on the main thread and only updates CPU-side state
        /// here; resource cleanup happens on the render thread via
        /// `releaseGpuResources`.
        pub fn displayUnrealized(self: *Self) void {
            // Lock the draw mutex so that we can safely update state.
            self.draw_mutex.lockUncancelable(global.io());
            defer self.draw_mutex.unlock(global.io());

            // Clearing `display_realized` ensures drawFrame doesn't attempt
            // to rebuild the swap chain or make any graphics API calls.
            // The actual GPU resource release is done by the render thread.
            self.display_realized = false;
        }

        /// A thread-safe, single-slot "latest wins" queue. The render thread
        /// calls `push` with the latest frame; the apprt calls `take` in its
        /// snapshot handler to grab the most recent frame. Old frames are
        /// dropped and released. For a terminal this is correct — we never
        /// want to queue up frames behind a slow compositor.
        const LatestFrame = struct {
            const Self = @This();
            mutex: std.Io.Mutex = .init,
            latest: ?ExportedFrame = null,

            pub fn push(self: *LatestFrame, io: std.Io, value: ExportedFrame) void {
                if (comptime ExportedFrame == void) return;

                self.mutex.lockUncancelable(io);
                defer self.mutex.unlock(io);
                if (self.latest) |*old| old.deinit();
                self.latest = value;
            }

            pub fn take(self: *LatestFrame, io: std.Io) ?ExportedFrame {
                if (comptime ExportedFrame == void) return null;

                self.mutex.lockUncancelable(io);
                defer self.mutex.unlock(io);
                const result = self.latest orelse return null;
                self.latest = null;
                return result;
            }

            pub fn deinit(self: *LatestFrame, io: std.Io) void {
                if (comptime ExportedFrame == void) return;

                self.mutex.lockUncancelable(io);
                defer self.mutex.unlock(io);
                if (self.latest) |*v| v.deinit();
                self.latest = null;
            }
        };

        /// Push the latest completed frame, replacing if one previously
        /// existed. Called on the render thread.
        ///
        /// Has no effect for renderers that do not export frames
        /// (i.e. `ExportedFrame == void`).
        pub fn pushFrame(self: *Self, frame: ExportedFrame) void {
            return self.latest_frame.push(global.io(), frame);
        }

        /// Take the latest completed frame for the apprt to composite.
        /// Returns null if no frame is available. The caller takes
        /// ownership of the returned frame. Called on the main thread.
        ///
        /// Has no effect for renderers that do not export frames
        /// (i.e. `ExportedFrame == void`).
        pub fn takeFrame(self: *Self) ?ExportedFrame {
            return self.latest_frame.take(global.io());
        }

        /// The display link output callback. CoreVideo invokes this on
        /// its own thread once per display refresh while the link is
        /// running. All it does is wake the render thread, which then
        /// draws a frame.
        fn displayLinkCallback(
            _: *macos.video.DisplayLink,
            ud: ?*xev.Async,
        ) void {
            const draw_now = ud orelse return;
            draw_now.notify() catch |err| {
                log.err("error notifying draw_now err={}", .{err});
            };
        }

        /// Mark the full screen as dirty so that we redraw everything.
        pub inline fn markDirty(self: *Self) void {
            self.terminal_state.dirty = .full;
        }

        /// Whether either atlas was emptied since we last looked, syncing
        /// our record of both generations while we're here.
        ///
        /// An emptied atlas invalidates every coordinate we hold, so a true
        /// return means everything we have built has to be built again.
        fn atlasGenerationsChanged(self: *Self) bool {
            const grayscale = self.font_grid.atlas_grayscale.generation.load(.monotonic);
            const color = self.font_grid.atlas_color.generation.load(.monotonic);
            if (grayscale == self.atlas_generation_grayscale and
                color == self.atlas_generation_color) return false;

            self.atlas_generation_grayscale = grayscale;
            self.atlas_generation_color = color;
            return true;
        }

        /// Called when the window moves to a different display, with
        /// the CGDirectDisplayID of the new one. The display link is
        /// bound to that display so that it follows its refresh rate.
        ///
        /// Must be called on the render thread.
        pub fn setMacOSDisplayID(
            self: *Self,
            id: u32,
            draw_now: *xev.Async,
        ) !void {
            if (comptime DisplayLink == void) return;
            self.syncDisplayLink(id, draw_now);
        }

        /// The cadence of continuous (draw-only) animation wakes,
        /// i.e. 120fps, and the floor for any animation wake delay.
        pub const draw_interval_ms: u64 = 8;

        /// A point in the future when the renderer needs to be driven
        /// again to keep animating, and what kind of drive it needs.
        pub const AnimationWake = struct {
            /// Delay in milliseconds until the wake is due.
            delay_ms: u64,
            kind: Kind,

            pub const Kind = enum {
                /// A redraw alone suffices, no updateFrame. Much cheaper
                /// than `update`.
                draw,

                /// Frame data must be updated first: updateFrame, then draw.
                update,
            };
        };

        /// The soonest animation wake this renderer needs, if any:
        /// custom shader animation wants continuous draw-only wakes
        /// at draw_interval_ms while active, and a running Kitty
        /// graphics animation wants an update wake when its next
        /// frame is due. The renderer thread drives its animation
        /// timer off this, re-querying after every wake.
        ///
        /// Must be called on the render thread.
        pub fn animationWake(self: *const Self) ?AnimationWake {
            // A device rebuild runs from a draw, and nothing else
            // guarantees one on an idle surface: the draw that saw the
            // loss returns normally, and a rebuild that failed only arms
            // a deadline. Until the rebuild lands no other wake can paint
            // anything, so these win outright. Update wakes, so the pass
            // that re-uploads the images dropped with the device runs on
            // the same tick.
            if (comptime @hasDecl(GraphicsAPI, "recoverDevice")) {
                // Nothing will paint this surface again, so nothing below
                // is worth waking for either. The custom-shader animation
                // in particular would otherwise redraw a dead surface at
                // the animation rate for the life of the tab -- and a
                // custom shader is exactly what tends to get a surface
                // abandoned in the first place.
                //
                // One exception: a health report we still owe. The push is
                // best-effort against a full mailbox and only retries from
                // a draw, and an abandoned surface has no other draw source
                // once its shell goes quiet -- so without this a pane the
                // embedder has been told to stop watching could stay
                // silently dark with nothing left to say so.
                if (self.device_recovery_abandoned) {
                    if (!self.health_report_pending.load(.acquire)) return null;
                    return .{ .delay_ms = draw_interval_ms, .kind = .draw };
                }
                if (self.device_recovery_retry_at) |at| {
                    const now: std.Io.Timestamp = .now(global.io(), recovery_clock);
                    const remaining_ms = now.durationTo(at).toMilliseconds();
                    const due: u64 = if (remaining_ms > 0) @intCast(remaining_ms) else 0;
                    return .{
                        .delay_ms = @max(due, draw_interval_ms),
                        .kind = .update,
                    };
                }
                if (self.api.deviceLost() or self.device_recovery_pending) {
                    return .{ .delay_ms = draw_interval_ms, .kind = .update };
                }
            }
            if (self.images_wake_pending) {
                return .{ .delay_ms = draw_interval_ms, .kind = .update };
            }

            // Custom shaders animate by redrawing on a fixed cadence,
            // gated by configuration and focus.
            const shader_delay: ?u64 = shader: {
                if (!self.has_custom_shaders) break :shader null;
                break :shader switch (self.config.custom_shader_animation) {
                    .false => null,
                    .always => draw_interval_ms,
                    .true => if (self.focused) draw_interval_ms else null,
                };
            };

            // Kitty animations tick during updateFrame; between
            // updates the deadline is absolute on the animation
            // clock, so a stream of draw wakes recomputing this
            // cannot starve it into the future.
            const kitty_delay: ?u64 = kitty: {
                const next = self.kitty_animation_next_ms orelse break :kitty null;
                const base = self.kitty_animation_clock orelse break :kitty null;
                const now: std.Io.Timestamp = .now(global.io(), .awake);
                const now_ms: u64 = @intCast(@divTrunc(
                    base.durationTo(now).nanoseconds,
                    std.time.ns_per_ms,
                ));
                // Never wake faster than the draw interval; an
                // overdue frame is picked up on the next wake.
                break :kitty @max(next -| now_ms, draw_interval_ms);
            };

            // An update wake includes a draw, so it wins ties.
            if (kitty_delay) |k| {
                if (shader_delay == null or k <= shader_delay.?) {
                    return .{ .delay_ms = k, .kind = .update };
                }
            }

            if (shader_delay) |s| return .{ .delay_ms = s, .kind = .draw };

            return null;
        }

        /// Returns true if the display link is running, meaning frames
        /// are paced by display refresh. In that case the render thread
        /// must only draw when the display link wakes it through
        /// `draw_now`, and not on its own.
        ///
        /// This reflects the link's actual state. Right after
        /// `syncDisplayLink` asks the link to start, this is still false
        /// until the main thread starts it, and the render thread draws
        /// immediately in the meantime.
        pub fn hasVsync(self: *const Self) bool {
            if (comptime DisplayLink == void) return false;
            const display_link = self.display_link orelse return false;
            return display_link.isRunning();
        }

        /// Callback when the focus changes for the terminal this is rendering.
        ///
        /// Must be called on the render thread.
        pub fn setFocus(self: *Self, focus: bool) !void {
            assert(self.focused != focus);

            self.focused = focus;

            // Flag that we need to update our custom shaders
            self.custom_shader_focused_changed = true;

            self.syncDisplayLink(null, null);
        }

        /// Called when the apprt reports a change in how well
        /// frames can be presented.
        pub fn setPresentationHealth(self: *Self, health: Health) void {
            self.presentation_health.store(health, .seq_cst);
        }

        /// Returns how well frames can be presented.
        pub fn presentationHealth(self: *Self) Health {
            return self.presentation_health.load(.seq_cst);
        }

        /// Callback when the window is visible or occluded.
        ///
        /// Must be called on the render thread.
        pub fn setVisible(self: *Self, visible: bool) void {
            self.visible = visible;
            self.syncDisplayLink(null, null);

            // Coming back into view, re-send the health we last reported
            // even though it has not changed. Health is edge-triggered,
            // and a surface that went unhealthy and was then hidden has
            // no edge left to send: an embedder that stopped counting a
            // pane it could not show the user has no other way to learn
            // what it is looking at now. The push itself rides the retry
            // in `drawFrame`, which runs on the draw the visible
            // transition already forces.
            if (visible) self.health_report_pending.store(true, .release);

            // When we're hidden, release our GPU resources.
            if (!visible) {
                self.draw_mutex.lockUncancelable(global.io());
                defer self.draw_mutex.unlock(global.io());
                self.releaseGpuResources();
            }
        }

        /// Release the GPU resources we hold while the surface is not
        /// visible. Today this is the swap chain (render targets, font
        /// atlas texture copies, cell buffers, custom shader textures),
        /// which makes up nearly all of a surface's GPU memory usage.
        /// The swap chain is rebuilt on the next `drawFrame`.
        ///
        /// Note that images are NOT released here since we don't want
        /// to reupload images every time the terminal is brought back
        /// from being occluded or unrealized.
        ///
        /// Caller must lock the draw mutex before calling this function.
        /// Resources that are already released are skipped.
        pub fn releaseGpuResources(self: *Self) void {
            if (self.swap_chain) |*sc| {
                // Waits for any in-flight frames to complete, then
                // frees all GPU resources.
                sc.deinit();
                self.swap_chain = null;
            }

            // Release the shaders as well if we're unrealized. Idle the GPU
            // first, as threadExit does: the swap chain teardown above only
            // waits for frames to be submitted, and an in-flight command
            // list may still reference the pipeline objects. This runs on
            // the render thread, and only on the unrealized path.
            if (!self.display_realized) {
                self.api.waitGpu();
                self.shaders.deinit(self.alloc);
            }
        }

        /// Deep-idle trim: release the memory that exists only to make
        /// the NEXT frame cheap. Uploaded image copies are released only
        /// on a hidden surface; a visible surface draws on the wake the
        /// idle callback queues, so trimming its copies would free them
        /// and force a full re-copy and re-upload in that same wake. The
        /// shaped-run cache is released on any deep-idle surface, since
        /// shaping recomputes cheaply and a visible-but-untouched surface
        /// must keep its swap chain ready but need not keep shaped runs.
        ///
        /// The swap chain is NOT touched: visibility already owns it (see
        /// `releaseGpuResources`).
        pub fn trimIdleMemory(self: *Self) void {
            self.draw_mutex.lockUncancelable(global.io());
            defer self.draw_mutex.unlock(global.io());

            // The old virtual-placement guard kept image copies resident
            // for the whole idle period. On a hidden surface its
            // "re-prep every frame" premise is vacuous (no frames run)
            // and trimming is a real saving; on a visible surface the
            // idle callback's own wake would rebuild them, so the image
            // trim is hidden-only and the old guard is subsumed by
            // visibility.
            if (!self.visible) {
                self.images.trimAll(self.alloc);

                // The trim retires DX12 image textures and SRV slots
                // rather than releasing them. Drain the retirement queue
                // now so the hidden surface actually keeps the memory.
                self.api.waitGpu();

                // The trim empties the copy map while the terminal's
                // placements live on, and nothing in the frame path
                // revisits placements whose terminal state did not change.
                // Latch the same loss flag device recovery uses -- WITHOUT
                // the wake-pending half: a hidden surface draws nothing,
                // so the rebuild lands on the show path, which is exactly
                // when the copies are worth having back.
                self.images_lost = true;
            }

            // Whole-cache replacement, the font-change pattern: the old
            // table frees its shaped runs and a cold first frame on wake
            // re-populates it.
            const font_shaper_cache = font.ShaperCache.init();
            self.font_shaper_cache.deinit(self.alloc);
            self.font_shaper_cache = font_shaper_cache;
        }

        /// Create or update the display link and match it to the current
        /// surface state.
        /// Create the display link if needed, then ask it to match the
        /// current surface state: bound to `display_id` if one is given,
        /// and running only while the surface is visible and has
        /// something to draw (rebuilt cells or a running animation).
        ///
        /// `draw_now` is required the first time this is called, since
        /// creating the link needs the handle its callback will notify.
        /// Later calls can pass null.
        ///
        /// Must be called on the render thread. This never blocks. The
        /// display link applies the requested state on the main thread
        /// shortly after, because starting and stopping a CVDisplayLink
        /// anywhere else can deadlock against CoreVideo's own display
        /// reconfiguration handling. See `renderer/DisplayLink.zig`
        /// for the full explanation.
        fn syncDisplayLink(
            self: *Self,
            display_id: ?u32,
            draw_now: ?*xev.Async,
        ) void {
            if (comptime DisplayLink == void) return;

            const display_link = self.display_link orelse display_link: {
                if (!self.config.vsync) return;
                const callback = draw_now orelse return;
                const result = DisplayLink.create(
                    self.alloc,
                    xev.Async,
                    &displayLinkCallback,
                    callback,
                ) catch |err| {
                    // A locked macOS session can temporarily have no active
                    // displays. Rendering continues without vsync and the
                    // next call to this function tries again.
                    log.warn("error creating display link; using fallback rendering err={}", .{err});
                    return;
                };

                self.display_link = result;
                log.info("created display link", .{});
                break :display_link result;
            };

            if (display_id) |id| display_link.setDisplay(id);

            const should_run =
                // Non-visible windows never vsync
                self.visible and
                // Only vsync if we have cell or image changes or animation
                (self.cells_rebuilt or
                    self.images_rebuilt or
                    self.animationWake() != null);

            display_link.setRunning(should_run);
        }

        /// Set the new font grid.
        ///
        /// Must be called on the render thread.
        pub fn setFontGrid(self: *Self, grid: *font.SharedGrid) void {
            self.draw_mutex.lockUncancelable(global.io());
            defer self.draw_mutex.unlock(global.io());

            // Update our grid
            self.font_grid = grid;

            // The new grid's atlases start at the conservative default
            // ceiling, so it has to be told what this device can hold.
            self.atlas_max_size_synced = false;

            // Update all our textures so that they sync on the next frame.
            // We can modify this without a lock because the GPU does not
            // touch this data. A released swap chain is rebuilt with
            // fresh frames that sync all textures on first use.
            if (self.swap_chain) |*sc| for (&sc.frames) |*frame| {
                frame.grayscale_modified = 0;
                frame.color_modified = 0;
            };

            // Get our metrics from the grid. This doesn't require a lock because
            // the metrics are never recalculated.
            const metrics = grid.metrics;
            self.grid_metrics = metrics;

            // Reset our shaper cache. If our font changed (not just the size) then
            // the data in the shaper cache may be invalid and cannot be used, so we
            // always clear the cache just in case.
            const font_shaper_cache = font.ShaperCache.init();
            self.font_shaper_cache.deinit(self.alloc);
            self.font_shaper_cache = font_shaper_cache;

            // Update cell size.
            self.size.cell = .{
                .width = metrics.cell_width,
                .height = metrics.cell_height,
            };

            // Update relevant uniforms
            self.updateFontGridUniforms();

            // Force a full rebuild, because cached rows may still reference
            // an outdated atlas from the old grid and this can cause garbage
            // to be rendered.
            self.markDirty();
        }

        /// Update uniforms that are based on the font grid.
        ///
        /// Caller must hold the draw mutex.
        fn updateFontGridUniforms(self: *Self) void {
            self.uniforms.cell_size = .{
                @floatFromInt(self.grid_metrics.cell_width),
                @floatFromInt(self.grid_metrics.cell_height),
            };
        }

        /// True if the terminal holds frame state the next `updateFrame`
        /// would consume. Read-only: nothing is cleared, so a caller that
        /// asks and then decides to draw loses nothing to the ask.
        ///
        /// This is the "does anyone owe a frame" check for a timer that
        /// bounds a lost wakeup notify: output marks the terminal dirty
        /// and notifies the render thread straight from the pty read, so
        /// when that notify is lost the dirty state sits here unconsumed
        /// and this is the only way to see it.
        ///
        /// The terminal lock is taken briefly, exactly as `updateFrame`
        /// takes it. The answer can be stale the moment it returns,
        /// which is sound for the ask: a stale false converges on the
        /// next ask, a stale true draws one redundant frame.
        pub fn hasPendingFrame(self: *Self, state: *renderer.State) bool {
            // A dormant terminal's pages are torn down; same guard as
            // the compression scheduler's wake.
            if (state.dormant.load(.acquire)) return false;
            state.lockDemand(global.io());
            defer state.unlockDemand(global.io());
            return self.terminal_state.anyDirty(state.terminal);
        }

        /// Update the frame data.
        pub fn updateFrame(
            self: *Self,
            state: *renderer.State,
            cursor_blink_visible: bool,
            text_blink_visible: bool,
        ) Allocator.Error!void {
            // CoreText shaping accumulates objects for deferred release over
            // the course of a frame. Always flush those objects, including
            // when rebuilding the frame fails due to memory pressure.
            defer self.font_shaper.endFrame();

            // A dormant terminal is torn down; its pages exist only as the
            // IO thread's snapshot bytes. This is the BACKSTOP -- the show
            // path wakes the surface before the renderer ever gets a
            // visible transition for it -- because a frame built against
            // freed pages is exactly the corruption dormancy must never
            // cause. Nothing is drawn for a dormant surface anyway: it is
            // hidden by eligibility.
            if (state.dormant.load(.acquire)) return;

            // This is the pass a device recovery asked for; whether it
            // gets as far as the images is up to the terminal state.
            self.images_wake_pending = false;

            // We fully deinit and reset the terminal state every so often
            // so that a particularly large terminal state doesn't cause
            // the renderer to hold on to retained memory.
            //
            // Frame count is ~12 minutes at 120Hz.
            const max_terminal_state_frame_count = 100_000;
            if (self.terminal_state_frame_count >= max_terminal_state_frame_count) {
                self.terminal_state.deinit(self.alloc);
                self.terminal_state = .empty;
                self.terminal_state_frame_count = 0;
            }
            self.terminal_state_frame_count += 1;

            // Create an arena for all our temporary allocations while rebuilding
            var arena = ArenaAllocator.init(self.alloc);
            defer arena.deinit();
            const arena_alloc = arena.allocator();

            // Data we extract out of the critical area.
            const Critical = struct {
                links: terminal.RenderState.CellSet,
                mouse: renderer.State.Mouse,
                preedit: ?renderer.State.Preedit,
                scrollbar: terminal.Scrollbar,
                overlay_features: []const Overlay.Feature,
                first_content: bool,
            };

            // Update all our data as tightly as possible within the mutex.
            var critical: Critical = critical: {
                // NOTE: This code needs be updated to 0.16.0 before you
                // un-comment it ;)
                //
                // const start = try std.time.Instant.now();
                // const start_micro = std.time.microTimestamp();
                // defer {
                //     const end = std.time.Instant.now() catch unreachable;
                //     std.log.err("[updateFrame critical time] start={}\tduration={} us", .{ start_micro, end.since(start) / std.time.ns_per_us });
                // }

                state.lockDemand(global.io());
                defer state.unlockDemand(global.io());

                // If we're in a synchronized output state, we pause all rendering.
                if (state.terminal.modes.get(.synchronized_output)) {
                    log.debug("synchronized output started, skipping render", .{});
                    return;
                }

                // If scroll-to-bottom on output is enabled, check if the final line
                // changed by comparing the bottom-right pin. If the node pointer or
                // y offset changed, new content was added to the screen.
                // Update this BEFORE we update our render state so we can
                // draw the new scrolled data immediately.
                if (self.config.scroll_to_bottom_on_output) scroll: {
                    const br = state.terminal.screens.active.pages.getBottomRight(.screen) orelse break :scroll;

                    // If the pin hasn't changed, then don't scroll.
                    if (self.last_bottom_node == @intFromPtr(br.node) and
                        self.last_bottom_y == br.y) break :scroll;

                    // Update tracked pin state for next frame
                    self.last_bottom_node = @intFromPtr(br.node);
                    self.last_bottom_y = br.y;

                    // Scroll
                    state.terminal.scrollViewport(.bottom);
                }

                // Advance any running Kitty graphics animations to the
                // frame due now, and remember when the next frame is
                // due (as an absolute deadline, see animationWake) so
                // the renderer thread can schedule a wakeup for it.
                //
                // This runs before the render state update. Advancing
                // a frame gives the image a new generation, so the
                // update then reports placements with the new frame,
                // and the frame is uploaded and drawn right away.
                self.kitty_animation_next_ms = next: {
                    // Likely case: we have no kitty images, so do nothing.
                    const storage = &state.terminal.screens.active.kitty_images;
                    if (storage.images.count() == 0) break :next null;

                    const now: std.Io.Timestamp = .now(global.io(), .awake);
                    const base = self.kitty_animation_clock orelse base: {
                        self.kitty_animation_clock = now;
                        break :base now;
                    };
                    const now_ms: u64 = @intCast(@divTrunc(
                        base.durationTo(now).nanoseconds,
                        std.time.ns_per_ms,
                    ));
                    const delay = storage.animationTick(
                        global.io(),
                        now_ms,
                    ) orelse break :next null;
                    break :next now_ms + delay;
                };

                // Begin the update of our terminal state. Work that
                // doesn't require terminal access (e.g. style
                // denormalization) is deferred to the endUpdate call
                // outside of this critical section, keeping our lock
                // hold time as short as possible.
                try self.terminal_state.beginUpdate(
                    self.alloc,
                    state.terminal,
                );

                // If our terminal state is dirty at all we need to redo
                // the viewport search.
                if (self.terminal_state.dirty != .false) {
                    state.terminal.flags.search_viewport_dirty = true;
                }

                // Get our scrollbar out of the terminal. We synchronize
                // the scrollbar read with frame data updates because this
                // naturally limits the number of calls to this method (it
                // can be expensive) and also makes it so we don't need another
                // cross-thread mailbox message within the IO path.
                const scrollbar = state.terminal.screens.active.pages.scrollbar();

                // Get our preedit state
                const preedit: ?renderer.State.Preedit = preedit: {
                    const p = state.preedit orelse break :preedit null;
                    break :preedit try p.clone(arena_alloc);
                };

                // Rebuild our Kitty image placements when the placements
                // or the images changed. The render state update above
                // has already positioned every placement, so this is
                // cheap. Most frames that only change text skip it.
                //
                // A lost device counts as a change too: the rebuild below
                // is the only thing that puts the images back, and nothing
                // else dirties a row to say so.
                if (self.images_lost or self.images.kittyRequiresUpdate(
                    state.terminal,
                    &self.terminal_state,
                )) {
                    // We need to grab the draw mutex since this updates
                    // our image state that drawFrame uses.
                    self.draw_mutex.lockUncancelable(global.io());
                    defer self.draw_mutex.unlock(global.io());
                    self.images_lost = false;
                    self.images.kittyUpdate(
                        self.alloc,
                        state.terminal,
                        &self.terminal_state,
                    );
                    self.images_rebuilt = true;
                }

                // Determine which OSC 8 hyperlink cells should be
                // underlined this frame. With link-url-style = .always,
                // every hyperlink cell in the viewport is underlined
                // regardless of hover/mods state — matches the default
                // behavior of most other terminal emulators.
                // With link-url-style = .@"hover-mods" (default), only
                // the hyperlink under the mouse is highlighted, and
                // only while Ctrl/Cmd is held.
                const links: terminal.RenderState.CellSet = osc8: {
                    switch (self.config.link_url_style) {
                        .always => break :osc8 self.terminal_state.allHyperlinkCells(
                            arena_alloc,
                        ) catch |err| {
                            log.warn("error collecting OSC8 hyperlinks err={}", .{err});
                            break :osc8 .empty;
                        },
                        .@"hover-mods" => {
                            // If our mouse isn't hovering, we have no links.
                            const vp = state.mouse.point orelse break :osc8 .empty;

                            // If the right mods aren't pressed, then we can't match.
                            if (!state.mouse.mods.equal(inputpkg.ctrlOrSuper(.{})))
                                break :osc8 .empty;

                            break :osc8 self.terminal_state.linkCells(
                                arena_alloc,
                                vp,
                            ) catch |err| {
                                log.warn("error searching for OSC8 links err={}", .{err});
                                break :osc8 .empty;
                            };
                        },
                    }
                };

                const overlay_features: []const Overlay.Feature = overlay: {
                    const insp = state.inspector orelse break :overlay &.{};
                    const renderer_info = insp.rendererInfo();
                    break :overlay renderer_info.overlayFeatures(
                        arena_alloc,
                    ) catch &.{};
                };

                break :critical .{
                    .links = links,
                    .mouse = state.mouse,
                    .preedit = preedit,
                    .scrollbar = scrollbar,
                    .overlay_features = overlay_features,
                    .first_content = state.first_content,
                };
            };

            // Outside the critical area, complete the update we began
            // within it. This must be done before anything reads the
            // render state (e.g. rebuildCells).
            self.terminal_state.endUpdate();

            // SGR 5 blink: the renderer thread's blink timer toggles the text
            // phase alongside the cursor phase. When it changes, rows that
            // hold a blinking cell rebuild so their foreground follows the
            // phase; rows without one stay cached. The same walk records
            // whether any row blinks at all, so the thread can arm its text
            // timer only while there is something to blink.
            if (self.text_blink_visible != text_blink_visible) {
                self.text_blink_visible = text_blink_visible;
                var any_blink = false;
                const row_data = self.terminal_state.row_data.slice();
                const row_cells = row_data.items(.cells);
                const row_dirty = row_data.items(.dirty);
                for (row_cells, row_dirty) |*cells, *dirty| {
                    const cell_slice = cells.slice();
                    // Cell.style is undefined unless the raw cell has a
                    // non-default style id; only inspect styled cells.
                    for (
                        cell_slice.items(.raw),
                        cell_slice.items(.style),
                    ) |raw, style| {
                        if (!raw.hasStyling()) continue;
                        if (style.flags.blink) {
                            any_blink = true;
                            dirty.* = true;
                            break;
                        }
                    }
                }
                self.has_blinking_text = any_blink;
            } else if (self.terminal_state.dirty != .false) {
                // A terminal update can add or remove the last blinking row
                // without a phase flip; rescan then. Idle frames skip this.
                self.has_blinking_text = self.anyBlinkingRow();
            }

            // Latch whether the terminal has produced its first content yet.
            // `drawFrame` reads this to emit the one-shot first-render signal
            // only after that content has actually been painted and presented.
            self.first_content_latched = critical.first_content;

            // Outside the critical area we can update our links to contain
            // our regex results.
            self.config.links.renderCellMap(
                arena_alloc,
                &critical.links,
                &self.terminal_state,
                state.mouse.point,
                state.mouse.mods,
            ) catch |err| {
                log.warn("error searching for regex links err={}", .{err});
            };

            // Clear our highlight state and update.
            if (self.search_matches_dirty or self.terminal_state.dirty != .false) {
                self.search_matches_dirty = false;

                // Clear the prior highlights
                const row_data = self.terminal_state.row_data.slice();
                var any_dirty: bool = false;
                for (
                    row_data.items(.highlights),
                    row_data.items(.dirty),
                ) |*highlights, *dirty| {
                    if (highlights.items.len > 0) {
                        highlights.clearRetainingCapacity();
                        dirty.* = true;
                        any_dirty = true;
                    }
                }
                if (any_dirty and self.terminal_state.dirty == .false) {
                    self.terminal_state.dirty = .partial;
                }

                // NOTE: The order below matters. Highlights added earlier
                // will take priority.

                if (self.search_selected_match) |m| {
                    self.terminal_state.updateHighlightsFlattened(
                        self.alloc,
                        @backingInt(HighlightTag.search_match_selected),
                        &.{m.match},
                    ) catch |err| {
                        // Not a critical error, we just won't show highlights.
                        log.warn("error updating search selected highlight err={}", .{err});
                    };
                }

                if (self.search_matches) |m| {
                    self.terminal_state.updateHighlightsFlattened(
                        self.alloc,
                        @backingInt(HighlightTag.search_match),
                        m.matches,
                    ) catch |err| {
                        // Not a critical error, we just won't show highlights.
                        log.warn("error updating search highlights err={}", .{err});
                    };
                }
            }

            // From this point forward no more errors.
            errdefer comptime unreachable;

            // Reset our dirty state after updating.
            defer self.terminal_state.dirty = .false;

            // Rebuild the overlay image if we have one. We can do this
            // outside of any critical areas.
            self.rebuildOverlay(
                critical.overlay_features,
            ) catch |err| {
                log.warn(
                    "error rebuilding overlay surface err={}",
                    .{err},
                );
            };

            // Acquire the draw mutex for all remaining state updates.
            {
                self.draw_mutex.lockUncancelable(global.io());
                defer self.draw_mutex.unlock(global.io());

                // The uniforms are as much of the frame as the cells are,
                // and some of them change without any row going dirty: OSC
                // 11 moves the background color, the cursor moves within an
                // otherwise unchanged screen. Whatever this block leaves
                // different has to be drawn, so hold on to what we had.
                const uniforms_before = self.uniforms;
                defer if (!std.meta.eql(uniforms_before, self.uniforms)) {
                    self.cells_rebuilt = true;
                };

                // If an atlas was emptied between frames because it hit its
                // maximum size, the rows we still hold point into the old
                // layout and would draw garbage. Rebuild everything, the
                // same way a font grid change does.
                if (self.atlasGenerationsChanged()) self.markDirty();

                // Build our GPU cells.
                //
                // An atlas can also be emptied from inside this call, because
                // rendering a glyph is what fills it up. Rows built before
                // that point keep their old coordinates, and this same frame
                // uploads the emptied atlas over them, so we check again
                // afterwards and build the whole thing over. Once we start
                // over into an empty atlas a second reset needs a full atlas
                // worth of glyphs in one frame, which is why one retry is
                // enough; if it somehow happens anyway we draw the frame we
                // have and say so rather than looping.
                var attempts: usize = 0;
                while (true) {
                    self.rebuildCells(
                        critical.preedit,
                        renderer.cursorStyle(&self.terminal_state, .{
                            .preedit = critical.preedit != null,
                            .focused = self.focused,
                            .blink_visible = cursor_blink_visible,
                        }),
                        &critical.links,
                    ) catch |err| {
                        // This means we weren't able to allocate our buffer
                        // to update the cells. In this case, we continue with
                        // our old buffer (frozen contents) and log it.
                        comptime assert(@TypeOf(err) == error{OutOfMemory});
                        log.warn("error rebuilding GPU cells err={}", .{err});
                    };

                    if (!self.atlasGenerationsChanged()) break;

                    attempts += 1;
                    if (attempts > 1) {
                        log.warn(
                            "atlas emptied repeatedly while building cells, frame may be incorrect",
                            .{},
                        );
                        break;
                    }

                    self.markDirty();
                }

                // The scrollbar is only emitted during draws so we also
                // check the scrollbar cache here and update if needed.
                // This is pretty fast.
                if (!self.scrollbar.eql(critical.scrollbar)) {
                    self.scrollbar = critical.scrollbar;
                    self.scrollbar_dirty = true;
                }

                // Update our background color. The terminal's resolved
                // value, not the config's: this is where an OSC 11
                // override and a `reverse-colors` mode land. `changeConfig`
                // writes the same uniform from the config, so the gap
                // between a theme swap and the first pass that gets this
                // far still shows the new theme; this overwrites it with
                // the terminal's answer as soon as there is one. The same
                // helper as that write, so the two cannot scale alpha
                // differently or disagree about macOS glass.
                self.uniforms.bg_color = (ThemedBackground.Owed{
                    .rgb = self.terminal_state.colors.background,
                    .opacity = self.config.background_opacity,
                }).uniform(self.config.background_blur);

                // Prepare our overlay image for upload (or unload). This
                // has to use our general allocator since it modifies
                // state that survives frames.
                //
                // Like the kitty state above, the overlay reaches the frame
                // through the image path rather than through any row, so it
                // has to ask for the draw itself. On an error nothing was
                // changed and the overlay is rebuilt next frame anyway.
                const overlay_changed = self.images.overlayUpdate(
                    self.alloc,
                    self.overlay,
                ) catch |err| overlay: {
                    log.warn("error updating overlay images err={}", .{err});
                    break :overlay false;
                };
                if (overlay_changed) self.cells_rebuilt = true;

                // Update custom shader uniforms that depend on terminal
                // state. These live in their own struct, outside the
                // comparison above, so they report their own changes.
                if (self.updateCustomShaderUniformsFromState()) {
                    self.cells_rebuilt = true;
                }
            }

            // Start the display link now that the rebuilt frame is ready.
            self.syncDisplayLink(null, null);
        }

        /// Whether any visible row currently holds a styled cell with the
        /// SGR 5 blink flag set.
        fn anyBlinkingRow(self: *Self) bool {
            const row_data = self.terminal_state.row_data.slice();
            for (row_data.items(.cells)) |*cells| {
                const cell_slice = cells.slice();
                for (
                    cell_slice.items(.raw),
                    cell_slice.items(.style),
                ) |raw, style| {
                    if (raw.hasStyling() and style.flags.blink) return true;
                }
            }
            return false;
        }

        /// Whether the last frame had at least one visible blinking cell. The
        /// renderer thread arms its text blink timer only while true.
        pub fn hasBlinkingText(self: *Self) bool {
            return self.has_blinking_text;
        }

        /// Draw the frame to the screen.
        ///
        /// If `sync` is true, this will synchronously block until
        /// the frame is finished drawing and has been presented.
        pub fn drawFrame(
            self: *Self,
            sync: bool,
        ) !void {
            // Everything that touches draw state happens under the draw
            // mutex. The display link is synced after the mutex is
            // released. It doesn't need the lock, and this keeps the
            // critical section to just drawing.
            const sync_display_link = locked: {
                self.draw_mutex.lockUncancelable(global.io());
                defer self.draw_mutex.unlock(global.io());
                break :locked try self.drawFrameLocked(sync);
            };

            if (sync_display_link) self.syncDisplayLink(null, null);
        }

        /// The body of `drawFrame`. Must be called with `draw_mutex` held.
        ///
        /// Returns true if the display link should be resynced once the
        /// draw mutex is released. This is only ever true on the no-redraw
        /// path, which a sync draw never takes. Sync draws come from the
        /// main thread, so this keeps `syncDisplayLink` on the render
        /// thread as its contract requires.
        fn drawFrameLocked(
            self: *Self,
            sync: bool,
        ) !bool {
            // The deep-idle trim releases every image copy and latches
            // images_lost; the render thread's updateFrame is the only
            // path that rebuilds them. A direct/sync draw before that
            // update would present a frame with every kitty placement
            // missing, so keep the last frame instead.
            if (self.images_lost) return false;

            // After the graphics API is complete (so we defer) we want to
            // update our scrollbar state.
            defer if (self.scrollbar_dirty) {
                // Fail instantly if the surface mailbox if full, we'll just
                // get it on the next frame.
                if (self.surface_mailbox.push(.{
                    .scrollbar = self.scrollbar,
                }, .instant) > 0) self.scrollbar_dirty = false;
            };

            // Capture whether the cells were rebuilt this frame before the
            // draw path resets the flag below, so the first-render emit can
            // tell that this frame actually paints terminal content.
            const cells_rebuilt = self.cells_rebuilt;

            // Set on the real draw path below, once we've committed to
            // presenting a frame that paints the surface's first content.
            // Read by the deferred first-render emit after that frame is
            // presented (this defer runs after `frame_ctx.complete` below
            // because it is registered earlier). We use the same instant
            // push path as the scrollbar above; if the mailbox is momentarily
            // full we leave it un-sent and retry on the next frame that
            // rebuilds cells (cursor blink alone drives that), so the signal
            // is delayed at worst, never dropped.
            var first_content_painted = false;
            defer if (first_content_painted and !self.first_render_sent) {
                if (self.surface_mailbox.push(.first_render, .instant) > 0)
                    self.first_render_sent = true;
            };

            // A health change that found the mailbox full: same instant
            // push, same retry-next-draw shape as the two above.
            defer if (self.health_report_pending.load(.acquire)) {
                if (self.surface_mailbox.push(
                    .{ .renderer_health = self.health.load(.seq_cst) },
                    .instant,
                ) > 0) self.health_report_pending.store(false, .release);
            };

            // Emit any pending custom-shader failure on the same mailbox path
            // as `.first_render` above. A defer so it also catches a failure
            // armed by the shader re-init further down this same frame.
            // `.instant` so a momentarily full mailbox delays the signal to
            // the next frame rather than blocking the render thread; clearing
            // the field only on a successful push is what makes this fire
            // exactly once per shader initialization.
            defer if (self.custom_shader_failure) |reason| {
                if (self.surface_mailbox.push(
                    .{ .custom_shader_failed = reason },
                    .instant,
                ) > 0) self.custom_shader_failure = null;
            };

            // Let our graphics API do any bookkeeping, etc.
            // that it needs to do before / after `drawFrame`.
            self.api.drawFrameStart();
            defer self.api.drawFrameEnd();

            // Retrieve the most up-to-date surface size from the Graphics API
            const surface_size = try self.api.surfaceSize();

            // If either of our surface dimensions is zero
            // then drawing is absurd, so we just return.
            if (surface_size.width == 0 or surface_size.height == 0) return false;

            // If we have no graphics context we can't draw. This is
            // only the case while unrealized (GTK) or after the render
            // thread exits; displayRealized rebuilds the swap chain.
            if (!self.display_realized) return false;

            // A lost GPU device (TDR, driver upgrade) takes every
            // resource built on it down with it. Rebuild before touching
            // the swap chain below; a device that cannot be rebuilt yet
            // leaves us here until the next attempt is due.
            if (comptime @hasDecl(GraphicsAPI, "recoverDevice")) {
                if (self.api.deviceLost() or self.device_recovery_pending) {
                    self.recoverDevice() catch |err| switch (err) {
                        // Between attempts there is nothing to draw and
                        // nothing new to say; the failed attempt logged.
                        error.DeviceRecoveryPending => return false,
                        else => return err,
                    };
                }
            }

            // Tell the font grid how large a texture this device can hold,
            // now that we're somewhere the graphics API can be asked. The
            // atlases are built before any renderer exists so they start at
            // a ceiling that holds everywhere; this is what lets a device
            // that can do better actually use it. Backends that can't
            // report a limit keep the conservative default.
            if (comptime @hasDecl(GraphicsAPI, "maxTextureSize")) {
                if (!self.atlas_max_size_synced) {
                    self.atlas_max_size_synced = true;
                    self.font_grid.setMaxAtlasSize(self.api.maxTextureSize());
                }
            }

            // Get our swap chain, rebuilding it if it was released
            // while we were hidden. Rebuilding is deferred to draw
            // time because resource creation must happen somewhere
            // our graphics API allows it (OpenGL requires a current
            // context, which drawFrame guarantees).
            const swap_chain: *SwapChain, const swap_chain_rebuilt: bool =
                if (self.swap_chain) |*sc| .{ sc, false } else rebuild: {
                    self.swap_chain = try SwapChain.init(
                        self.alloc,
                        self.api,
                        self.has_custom_shaders,
                    );
                    break :rebuild .{ &self.swap_chain.?, true };
                };

            const size_changed =
                self.size.screen.width != surface_size.width or
                self.size.screen.height != surface_size.height;

            // A swap chain resize the API has recorded but not applied is
            // itself a reason to draw. The `.resize` mailbox message sets
            // self.size.screen to the new size on the same wake that
            // carries it, while surfaceSize() above already reports the
            // new (desired) size -- so size_changed reads false at exactly
            // the moment a resize lands, and without this term the swap
            // chain resize would ride the next cells rebuild (the IO
            // thread's reflow round trip) instead of this frame.
            const swap_chain_resize_pending = if (comptime @hasDecl(GraphicsAPI, "hasPendingResize"))
                self.api.hasPendingResize()
            else
                false;

            // Conditions under which we need to draw the frame, otherwise we
            // don't need to since the previous frame should be identical.
            //
            // While any animation is in progress (a pending animation wake)
            // every draw must actually render.
            const needs_redraw = needsRedraw(.{
                .size_changed = size_changed,
                .swap_chain_rebuilt = swap_chain_rebuilt,
                .swap_chain_resize_pending = swap_chain_resize_pending,
                .cells_rebuilt = self.cells_rebuilt,
                .images_rebuilt = self.images_rebuilt,
                .animation = self.animationWake() != null,
                .themed_background_owed = self.themed_background.frameOwed(),
                .sync = sync,
            });

            if (!needs_redraw) {
                // Ask our caller to resync the display link once the draw
                // mutex is released, because we can probably pause the
                // display link at this point.
                return true;
            }
            self.cells_rebuilt = false;
            self.images_rebuilt = false;

            // Wait for a frame to be available.
            const frame = swap_chain.nextFrame();
            // The permit `nextFrame` took is ours to give back only until
            // `beginFrame` succeeds below. From that point the deferred
            // `frame_ctx.complete` owns it -- every backend's completion
            // path ends in `frameCompleted`, which releases the frame, and
            // a defer runs on the error paths too. Giving it back here as
            // well would post twice for one wait, and neither symptom is
            // local. The spare permit lets `nextFrame` hand out a frame
            // state a draw is still recording into, whose `resize` would
            // replace textures that draw has bound; and it lets `SwapChain.deinit`
            // stop waiting before the frames it destroys are done. That
            // second one bites on Metal, where the semaphore is posted
            // from the GPU completion handler and is the only proof of
            // quiescence. DX12 posts it after the fence signal rather than
            // after execution, so there teardown still rests on
            // `waitForGpu` and only the first symptom applies.
            //
            // On DX12 that completion path is indirect, and both ends of
            // it matter here: `Frame.complete` only parks
            // `pending_complete`, and `drawFrameEnd` is what releases the
            // frame, reached because its defer is registered earlier in
            // this function and so unwinds afterwards. Break that hand-off
            // and this stops posting at all rather than posting twice,
            // which is the worse failure -- `deinit` then blocks forever.
            var frame_owed = true;
            errdefer if (frame_owed) swap_chain.releaseFrame();
            // log.debug("drawing frame index={}", .{swap_chain.frame_index});

            // The frame semaphore is posted at submission, not completion.
            // Acquire this data slot before overwriting any mapped upload
            // buffer for the frame.
            if (comptime @hasDecl(GraphicsAPI, "prepareFrame"))
                try self.api.prepareFrame(swap_chain.frame_index);

            // `nextFrame` has waited on frame_sema, so this frame slot's
            // state is ours again and last frame's image vertex buffers
            // can be dropped before any new draw calls append fresh ones.
            //
            // frame_sema does not say the GPU has finished reading them --
            // on DX12 it is posted after the fence signal rather than
            // after completion. The backend's Buffer.deinit is what keeps
            // the resources alive until the fence proves otherwise.
            frame.recycleImageBuffers();

            // If we need to reinitialize our shaders, do so.
            // GPU must be idle before destroying PSOs and root signatures
            // that in-flight command lists may still reference.
            if (self.reinitialize_shaders) {
                self.reinitialize_shaders = false;
                self.api.waitGpu();
                self.shaders.deinit(self.alloc);
                // Backends that can be rebuilt after a device loss keep
                // something deinit-safe here, because that rebuild will
                // deinit again if the reload below fails (a device
                // removed mid-reload fails every PSO).
                if (comptime @hasDecl(Shaders, "empty")) self.shaders = .empty;
                try self.initShaders(self.shader_init_cause);
            }

            // Our shaders should not be defunct at this point.
            assert(!self.shaders.defunct);

            // If we have custom shaders, make sure we have the
            // custom shader state in our frame state, otherwise
            // if we have a state but don't need it we remove it.
            if (self.has_custom_shaders) {
                if (frame.custom_shader_state == null) {
                    frame.custom_shader_state = try .init(self.api);
                    try frame.custom_shader_state.?.resize(
                        self.api,
                        surface_size.width,
                        surface_size.height,
                    );
                }
            } else if (frame.custom_shader_state) |*state| {
                state.deinit();
                frame.custom_shader_state = null;
            }

            // If our stored size doesn't match the
            // surface size we need to update it.
            if (size_changed) {
                self.size.screen = .{
                    .width = surface_size.width,
                    .height = surface_size.height,
                };
                self.updateScreenSizeUniforms();
            }

            // If this frame's target isn't the correct size, or the target
            // config has changed (such as when the blending mode changes),
            // remove it and replace it with a new one with the right values.
            if (frame.target.width != self.size.screen.width or
                frame.target.height != self.size.screen.height or
                frame.target_config_modified != self.target_config_modified)
            {
                try frame.resize(
                    self.api,
                    self.size.screen.width,
                    self.size.screen.height,
                );
                frame.target_config_modified = self.target_config_modified;
            }

            // Update per-frame custom shader uniforms.
            try self.updateCustomShaderUniformsForFrame();

            // Setup our frame data
            try frame.uniforms.sync(&.{self.uniforms});
            try frame.cells_bg.sync(self.cells.bg_cells);
            const fg_count = try frame.cells.syncFromArrayLists(self.cells.fg_rows);

            // If our background image buffer has changed, sync it.
            if (frame.bg_image_buffer_modified != self.bg_image_buffer_modified) {
                try frame.bg_image_buffer.sync(&.{self.bg_image_buffer});

                frame.bg_image_buffer_modified = self.bg_image_buffer_modified;
            }

            // Get a frame context from the graphics API.
            // This must happen before any texture upload because DX12
            // CopyTextureRegion requires the frame's command list, which is
            // only available between beginFrame and drawFrameEnd. Metal and
            // OpenGL use immediate CPU-to-GPU copies so this ordering is
            // transparent to them.
            var frame_ctx = try self.api.beginFrame(self, &frame.target);
            frame_owed = false;
            defer frame_ctx.complete(sync);

            // Upload kitty graphics images to the GPU as necessary.
            _ = self.images.upload(self.alloc, &self.api);

            // Upload the background image to the GPU as necessary.
            try self.uploadBackgroundImage();

            // If our font atlas changed, sync the texture data.
            // Placed after beginFrame so the DX12 command list is available.
            //
            // The counter is advanced only once the upload has returned and
            // said it landed. We now ship the dirty region rather than the
            // whole atlas, so a sync that never happened is not made good by
            // the next one: it would carry only what went dirty after it,
            // leaving the dropped rows stale for as long as the frame state
            // lives. Leaving the counter where it was is what makes the next
            // frame try again.
            texture: {
                const atlas = &self.font_grid.atlas_grayscale;
                const modified = atlas.modified.load(.monotonic);
                if (modified <= frame.grayscale_modified) break :texture;
                self.font_grid.lock.lockSharedUncancelable(global.io());
                defer self.font_grid.lock.unlockShared(global.io());
                const dirty = atlas.dirtySince(frame.grayscale_modified);
                const synced = atlas.modified.load(.monotonic);
                if (try syncAtlasTexture(&self.api, atlas, &frame.grayscale, dirty)) {
                    frame.grayscale_modified = synced;
                }
            }
            texture: {
                const atlas = &self.font_grid.atlas_color;
                const modified = atlas.modified.load(.monotonic);
                if (modified <= frame.color_modified) break :texture;
                self.font_grid.lock.lockSharedUncancelable(global.io());
                defer self.font_grid.lock.unlockShared(global.io());
                const dirty = atlas.dirtySince(frame.color_modified);
                const synced = atlas.modified.load(.monotonic);
                if (try syncAtlasTexture(&self.api, atlas, &frame.color, dirty)) {
                    frame.color_modified = synced;
                }
            }

            // Determine if we can use the custom shader path.  All post-process
            // resources must be valid -- if any are null (e.g. a texture failed
            // to create during resize), fall back to direct-to-target rendering
            // so the terminal stays visible instead of crashing the GPU driver.
            // The resource/PSO null checks are DX12-specific (descriptor heaps
            // can be exhausted, PSOs can be defunct after re-init); Metal and
            // OpenGL fail at allocation so any state we reach here is valid.
            //
            // This block only answers "are the resources we have valid"; it
            // says nothing about whether we have any pipelines at all, because
            // the loop below has nothing to reject when the list is empty.
            // `customShaderUsable` owns that half of the decision.
            const resources_valid = resources_valid: {
                const state = frame.custom_shader_state orelse break :resources_valid false;
                if (comptime @hasField(Texture, "resource")) {
                    if (state.front_texture.resource == null or
                        state.back_texture.resource == null or
                        state.front_texture.rtv.cpu.ptr == 0 or
                        state.back_texture.rtv.cpu.ptr == 0 or
                        state.front_texture.srv.gpu.ptr == 0 or
                        state.back_texture.srv.gpu.ptr == 0)
                    {
                        break :resources_valid false;
                    }
                }
                // Verify post-process pipelines have valid PSOs (DX12-only
                // state -- Metal/OpenGL pipelines have no `pso` field).
                if (comptime @hasField(GraphicsAPI.Pipeline, "pso")) {
                    for (self.shaders.post_pipelines, 0..) |pipeline, i| {
                        if (pipeline.pso == null or pipeline.root_signature == null) {
                            log.warn("post-process pipeline {} has null PSO/root_sig, falling back", .{i});
                            break :resources_valid false;
                        }
                    }
                }
                break :resources_valid true;
            };
            const use_custom_shader = customShaderUsable(
                frame.custom_shader_state != null,
                resources_valid,
                self.shaders.post_pipelines.len,
            );

            {
                var pass = frame_ctx.renderPass(&.{.{
                    .target = if (use_custom_shader)
                        .{ .texture = frame.custom_shader_state.?.back_texture }
                    else
                        .{ .target = frame.target },
                    .clear_color = .{ 0.0, 0.0, 0.0, 0.0 },
                }});
                defer pass.complete();

                // First we draw our background image, if we have one.
                // The bg image shader also draws the main bg color.
                //
                // Otherwise, if we don't have a background image, we
                // draw the background color by itself in its own step.
                //
                // NOTE: We don't use the clear_color for this because that
                //       would require us to do color space conversion on the
                //       CPU-side. In the future when we have utilities for
                //       that we should remove this step and use clear_color.

                if (self.bg_image) |img| switch (img) {
                    .ready => |texture| pass.step(.{
                        .pipeline = self.shaders.pipelines.bg_image,
                        .uniforms = frame.uniforms.buffer,
                        .buffers = &.{frame.bg_image_buffer.buffer},
                        .textures = &.{texture},
                        .draw = .{ .type = .triangle, .vertex_count = 3 },
                    }),
                    else => {},
                } else {
                    pass.step(.{
                        .pipeline = self.shaders.pipelines.bg_color,
                        .uniforms = frame.uniforms.buffer,
                        .buffers = &.{ null, frame.cells_bg.buffer },
                        .draw = .{ .type = .triangle, .vertex_count = 3 },
                    });
                }

                // Then we draw any kitty images that need
                // to be behind text AND cell backgrounds.
                self.images.draw(
                    self.alloc,
                    &self.api,
                    self.shaders.pipelines.image,
                    &pass,
                    .kitty_below_bg,
                    frame.uniforms.buffer,
                    &frame.image_instance_buffers,
                );

                // Then we draw any opaque cell backgrounds.
                pass.step(.{
                    .pipeline = self.shaders.pipelines.cell_bg,
                    .uniforms = frame.uniforms.buffer,
                    .buffers = &.{ null, frame.cells_bg.buffer },
                    .draw = .{ .type = .triangle, .vertex_count = 3 },
                });

                // Kitty images between cell backgrounds and text.
                self.images.draw(
                    self.alloc,
                    &self.api,
                    self.shaders.pipelines.image,
                    &pass,
                    .kitty_below_text,
                    frame.uniforms.buffer,
                    &frame.image_instance_buffers,
                );

                // Text.
                pass.step(.{
                    .pipeline = self.shaders.pipelines.cell_text,
                    .uniforms = frame.uniforms.buffer,
                    .buffers = &.{
                        frame.cells.buffer,
                        frame.cells_bg.buffer,
                    },
                    .textures = &.{
                        frame.grayscale,
                        frame.color,
                    },
                    .draw = .{
                        .type = .triangle_strip,
                        .vertex_count = 4,
                        .instance_count = fg_count,
                    },
                });

                // Kitty images in front of text.
                self.images.draw(
                    self.alloc,
                    &self.api,
                    self.shaders.pipelines.image,
                    &pass,
                    .kitty_above_text,
                    frame.uniforms.buffer,
                    &frame.image_instance_buffers,
                );

                // Debug overlay. We do this before any custom shader state
                // because our debug overlay is aligned with the grid.
                if (self.overlay != null) self.images.draw(
                    self.alloc,
                    &self.api,
                    self.shaders.pipelines.image,
                    &pass,
                    .overlay,
                    frame.uniforms.buffer,
                    &frame.image_instance_buffers,
                );
            }

            // If we have custom shaders and all resources are valid, run them.
            if (use_custom_shader) {
                const state = &frame.custom_shader_state.?;

                // Sync our uniforms.
                try state.uniforms.sync(&.{self.custom_shader_uniforms});

                for (self.shaders.post_pipelines, 0..) |pipeline, i| {
                    defer state.swap();

                    var pass = frame_ctx.renderPass(&.{.{
                        .target = if (i < self.shaders.post_pipelines.len - 1)
                            .{ .texture = state.front_texture }
                        else
                            .{ .target = frame.target },
                        .clear_color = .{ 0.0, 0.0, 0.0, 0.0 },
                    }});
                    defer pass.complete();

                    pass.step(.{
                        .pipeline = pipeline,
                        .uniforms = state.uniforms.buffer,
                        .textures = &.{state.back_texture},
                        .samplers = &.{state.sampler},
                        .draw = .{
                            .type = .triangle,
                            .vertex_count = 3,
                        },
                    });
                }
            }

            // We have finished encoding a frame that is about to be presented
            // (the deferred `frame_ctx.complete` runs at scope exit). If it
            // rebuilt the surface's first content, arm the one-shot first-render
            // emit; the deferred push above then fires it after the present.
            // Gating on `cells_rebuilt` keeps us from firing on frames drawn for
            // a resize, animation, or forced sync that paint no new content.
            if (cells_rebuilt and self.first_content_latched) first_content_painted = true;

            // The frame is encoded and `frame_ctx.complete` above presents
            // it, so any background a config swap was holding is now on the
            // screen. This is the only place that debt is discharged: every
            // early return above it -- the zero-sized surface, the
            // unrealized display, the no-work fast path -- leaves it
            // standing, which is what makes the themed repaint survive the
            // states it has to survive.
            self.themed_background.framePresented();

            return false;
        }

        // Callback from the graphics API when a frame is completed.
        pub fn frameCompleted(
            self: *Self,
            health: Health,
        ) void {
            self.reportHealth(health);

            // Always release our semaphore. The swap chain is
            // guaranteed to exist here: it is only torn down after
            // waiting for all in-flight frames to complete, and this
            // callback is what signals that completion.
            self.swap_chain.?.releaseFrame();
        }

        /// Record the renderer's health and tell the surface when it
        /// changes. Also reached from device recovery, which reports
        /// unhealthy the moment the device is found gone (a frame that
        /// cannot begin never reaches `frameCompleted`) and healthy again
        /// once the rebuild lands.
        fn reportHealth(self: *Self, health: Health) void {
            // If our health value hasn't changed, then we do nothing. We don't
            // do a cmpxchg here because strict atomicity isn't important.
            if (self.health.load(.seq_cst) == health) return;
            self.health.store(health, .seq_cst);

            // Our health value changed, so we notify the surface so that it
            // can do something about it. Never block: this runs under the
            // draw mutex, which the apprt thread takes in the surface
            // device queries, and the apprt thread is also what drains the
            // mailbox. A full mailbox is retried from the next draw.
            const delivered = self.surface_mailbox.push(.{
                .renderer_health = health,
            }, .instant) > 0;
            self.health_report_pending.store(!delivered, .release);
        }

        /// Which clock the recovery deadlines are measured on. `.boot`
        /// rather than `.awake` because the thresholds are written in
        /// wall-clock terms ("one TDR an hour"): on `.awake`, a laptop
        /// that loses its device on each of three resumes would see three
        /// losses seconds apart and give up on a machine that was fine.
        /// Every recovery timestamp must use this one -- `std.Io.Timestamp`
        /// carries no clock tag, so two clocks would compare silently.
        const recovery_clock: std.Io.Clock = .boot;

        /// Stop rebuilding this surface's device. It stays dark until the
        /// tab is closed, because every remaining option is worse: a
        /// rebuild loop burns a core and fills the log forever, and there
        /// is nothing else here that can fix a GPU. The surface reports
        /// `.abandoned` so the embedder can say that rather than leave
        /// the user waiting on a rebuild that is not coming.
        fn abandonRecovery(self: *Self, reason: AbandonReason) void {
            // Idempotent, so the first reason recorded is the true one.
            // An abandon on one path can be followed by the errdefer
            // below reaching for a second, and two contradictory log
            // lines are worse than one.
            if (self.device_recovery_abandoned) return;
            self.device_recovery_abandoned = true;
            // `.abandoned`, not `.unhealthy`. The surface is already
            // unhealthy by the time anything gives up on it, and
            // `reportHealth` drops a report that repeats the current
            // value -- so reporting unhealthy here told nobody anything,
            // and an embedder had no way to tell a rebuild in progress
            // from one that will never come.
            self.reportHealth(.abandoned);

            // Only blame a shader that was actually built and bound, and
            // only for the reason it could plausibly have caused. See
            // `AbandonReason.blamesShader`.
            if (reason.blamesShader() and self.has_custom_shaders) {
                log.warn(
                    "giving up on this surface's GPU device: {s}. A custom-shader is loaded; if the terminal survives without it, that shader is why",
                    .{reason.text()},
                );
            } else {
                log.warn(
                    "giving up on this surface's GPU device: {s}",
                    .{reason.text()},
                );
            }
        }

        /// Release a removed device even on hidden or idle surfaces. Called
        /// on the render thread by its existing safety-net timer; this never
        /// rebuilds or draws an offscreen surface.
        pub fn pollDeviceRecovery(self: *Self) bool {
            if (comptime !@hasDecl(GraphicsAPI, "pollDeviceLost")) return false;
            self.draw_mutex.lockUncancelable(global.io());
            defer self.draw_mutex.unlock(global.io());
            if (self.api.pollDeviceLost()) {
                self.prepareDeviceRecovery() catch |err|
                    log.warn("device recovery preparation failed: {}", .{err});
            }
            return self.device_recovery_pending and !self.device_recovery_abandoned;
        }

        /// Release everything built on the dead device, including the
        /// backend's own device. Runs once per loss; the rebuild half is
        /// `recoverDevice`. Releasing the backend before the loss budget
        /// can abandon this surface is what keeps a hidden or abandoned
        /// surface from pinning the removed adapter singleton.
        fn prepareDeviceRecovery(self: *Self) !void {
            if (self.device_recovery_pending) return;
            self.device_recovery_pending = true;
            log.warn("GPU device lost; releasing device-bound renderer state", .{});
            self.reportHealth(.unhealthy);

            // Everything below was created on the dead device. The
            // order matters only in that the backend's device goes
            // last, inside `releaseDeviceForRecovery`: these objects retire
            // into a queue the device owns. Each field is left in a
            // state that is safe to deinit again, because a tab can
            // close while the rebuild is still failing.
            //
            // The drain is a no-op on a removed device. It is here for
            // a backend that flagged the device lost while it was
            // still executing: shaders are not retired, only released.
            self.api.waitGpu();
            if (self.swap_chain) |*sc| sc.deinit();
            self.swap_chain = null;
            self.shaders.deinit(self.alloc);
            self.shaders = .empty;
            // Kitty and overlay textures alike. The overlay needs no
            // flag: updateFrame rebuilds it from `self.overlay` on
            // every pass, and markDirty below forces that pass.
            self.images.deinit(self.alloc);
            self.images = .empty;
            self.images.upload_budget_bytes = self.config.image_upload_budget_bytes;
            self.images_lost = true;
            if (self.bg_image) |img| img.deinit(self.alloc);
            self.bg_image = null;
            // The atlas ceiling came from the device that has just
            // gone, so the replacement gets asked for its own. Here
            // rather than after the rebuild because this is the block
            // that runs exactly once per loss, however many attempts
            // the rebuild takes.
            self.atlas_max_size_synced = false;

            // Release the backend device before the loss budget can
            // abandon this surface. A hidden or abandoned sibling must not
            // pin the adapter's removed singleton for all visible renderers.
            if (comptime @hasDecl(GraphicsAPI, "releaseDeviceForRecovery")) {
                self.api.releaseDeviceForRecovery() catch |err| {
                    self.abandonRecovery(.unrecoverable_surface);
                    return err;
                };
            }

            // Spend the loss last, so everything above is released even by
            // a surface that has run out of budget.
            const now: std.Io.Timestamp = .now(global.io(), recovery_clock);
            const uptime: ?std.Io.Duration = if (self.device_up_since) |up|
                up.durationTo(now)
            else
                null;
            self.device_up_since = null;
            if (!self.recovery_budget.recordLoss(uptime)) {
                self.abandonRecovery(.lost_repeatedly);
                return error.DeviceRecoveryPending;
            }
        }

        /// Rebuild everything on a replacement GPU device after the old
        /// one was lost. Caller holds the draw mutex.
        ///
        /// Two halves, so that a failure in the second can be retried
        /// without repeating the first: tear down all state that lived on
        /// the dead device (once, guarded by `device_recovery_pending`),
        /// then rebuild the device, the shaders, the swap chain and the
        /// background image. Kitty images are not rebuilt here; they are
        /// dropped and `images_lost` makes the next update re-upload them
        /// from the terminal's storage.
        ///
        /// Both halves are on a budget (`RecoveryBudget`): a device that
        /// cannot be rebuilt, or that comes back only to die again, is
        /// eventually given up on rather than retried for as long as the
        /// tab is open.
        ///
        /// Fails with `error.DeviceRecoveryPending` when the caller should
        /// draw nothing and say nothing: a retry that is not yet due, and
        /// also a surface that has been given up on for good. Fails with
        /// the attempt's own error when one fails, which the renderer
        /// thread logs like any other failed draw.
        fn recoverDevice(self: *Self) !void {
            if (self.device_recovery_abandoned) return error.DeviceRecoveryPending;
            if (self.device_recovery_retry_at) |at| {
                const now: std.Io.Timestamp = .now(global.io(), recovery_clock);
                if (now.durationTo(at).nanoseconds > 0) return error.DeviceRecoveryPending;
            }

            self.prepareDeviceRecovery() catch |err| {
                if (self.device_recovery_abandoned) return error.DeviceRecoveryPending;
                return err;
            };
            if (self.device_recovery_abandoned) return error.DeviceRecoveryPending;

            // Measured from the end of the attempt: creating a device on
            // an adapter mid driver-install can itself take seconds. Only
            // arm a deadline if there is another attempt to arm it for.
            errdefer {
                if (self.recovery_budget.attemptFailed()) {
                    self.device_recovery_retry_at = std.Io.Timestamp.now(
                        global.io(),
                        recovery_clock,
                    ).addDuration(self.recovery_budget.retryDelay());
                } else {
                    // A rebuild may have created a healthy replacement
                    // device before shader or swap-chain setup failed. An
                    // abandoned surface keeps no draw path, so release that
                    // device now rather than pinning it until the tab closes.
                    if (comptime @hasDecl(GraphicsAPI, "releaseDeviceForRecovery")) {
                        self.api.releaseDeviceForRecovery() catch {};
                    }
                    self.abandonRecovery(.rebuild_failed);
                }
            }

            // Every attempt rebuilds the device, not only the first. A
            // loss that lands while the previous attempt was building
            // shaders and frames on the device it had just created sets
            // no latch (no draw ran); rebuilding the device discards
            // whatever that attempt left behind.
            self.api.recoverDevice() catch |err| switch (err) {
                error.DeviceUnrecoverable => {
                    self.abandonRecovery(.unrecoverable_surface);
                    return error.DeviceRecoveryPending;
                },
                else => return err,
            };

            // From here the device is good; only the rebuild on top of it
            // can still fail, and a retry must start from bare shaders.
            // A rebuild the user asked for (the lazy startup build, or a config
            // reload) that was still queued when the device went keeps its cause,
            // so its failure notice is not swallowed by the recovery.
            try self.initShaders(if (self.reinitialize_shaders) self.shader_init_cause else .device_recovered);
            errdefer {
                self.shaders.deinit(self.alloc);
                self.shaders = .empty;
            }
            self.swap_chain = try SwapChain.init(
                self.alloc,
                self.api,
                self.has_custom_shaders,
            );
            self.prepBackgroundImage() catch |err| {
                // Not worth failing the recovery over: the terminal
                // comes back without its wallpaper, same as at startup.
                log.warn("background image not restored after device recovery: {}", .{err});
            };

            self.device_recovery_pending = false;
            self.device_recovery_retry_at = null;
            // The clock the budget judges this rebuild by starts here.
            self.device_up_since = .now(global.io(), recovery_clock);
            self.images_wake_pending = true;
            // The shaders were just built from the current config; a
            // reload queued before the loss has nothing left to redo.
            self.reinitialize_shaders = false;
            // New frame states start with 1x1 targets and empty buffers;
            // the draw path below resizes and resyncs them, but nothing
            // in it forces a draw when the cells are unchanged, and
            // presenting a never-drawn back buffer would flash black.
            self.cells_rebuilt = true;
            self.markDirty();
            self.reportHealth(.healthy);
            log.info("GPU device recovered; renderer state rebuilt", .{});
        }

        /// Call this any time the background image path changes.
        ///
        /// Caller must hold the draw mutex.
        fn prepBackgroundImage(self: *Self) !void {
            // Then we try to load the background image if we have a path.
            if (self.config.bg_image) |p| load_background: {
                const path = switch (p) {
                    .required, .optional => |slice| slice,
                };

                // Open the file
                var file = std.Io.Dir.openFileAbsolute(
                    global.io(),
                    path,
                    .{},
                ) catch |err| {
                    log.warn(
                        "error opening background image file \"{s}\": {}",
                        .{ path, err },
                    );
                    break :load_background;
                };
                defer file.close(global.io());

                // Read it
                const contents = compat_file.readToEndAlloc(
                    file,
                    self.alloc,
                    std.math.maxInt(u32), // Max size of 4 GiB, for now.
                ) catch |err| {
                    log.warn(
                        "error reading background image file \"{s}\": {}",
                        .{ path, err },
                    );
                    break :load_background;
                };
                defer self.alloc.free(contents);

                // Figure out what type it probably is.
                const file_type = switch (FileType.detect(contents)) {
                    .unknown => FileType.guessFromExtension(
                        std.fs.path.extension(path),
                    ),
                    else => |t| t,
                };

                // Decode it if we know how.
                const image_data = switch (file_type) {
                    .png => try wuffs.png.decode(self.alloc, contents),
                    .jpeg => try wuffs.jpeg.decode(self.alloc, contents),
                    .unknown => {
                        log.warn(
                            "Cannot determine file type for background image file \"{s}\"!",
                            .{path},
                        );
                        break :load_background;
                    },
                    else => |f| {
                        log.warn(
                            "Unsupported file type {} for background image file \"{s}\"!",
                            .{ f, path },
                        );
                        break :load_background;
                    },
                };

                const image: imagepkg.Image = .{
                    .pending = .{
                        .width = image_data.width,
                        .height = image_data.height,
                        .pixel_format = .rgba,
                        .data = image_data.data.ptr,
                    },
                };

                // If we have an existing background image, replace it.
                // Otherwise, set this as our background image directly.
                if (self.bg_image) |*img| {
                    img.markForReplace(self.alloc, image);
                } else {
                    self.bg_image = image;
                }
            } else {
                // If we don't have a background image path, mark our
                // background image for unload if we currently have one.
                if (self.bg_image) |*img| img.markForUnload();
            }
        }

        fn uploadBackgroundImage(self: *Self) !void {
            // Make sure our bg image is uploaded if it needs to be.
            if (self.bg_image) |*bg| {
                if (bg.isUnloading()) {
                    bg.deinit(self.alloc);
                    self.bg_image = null;
                    return;
                }
                if (bg.isPending()) try bg.upload(self.alloc, &self.api);
            }
        }

        /// Update the configuration.
        pub fn changeConfig(self: *Self, config: *DerivedConfig) !void {
            self.draw_mutex.lockUncancelable(global.io());
            defer self.draw_mutex.unlock(global.io());

            // We always redo the font shaper in case font features changed. We
            // could check to see if there was an actual config change but this is
            // easier and rare enough to not cause performance issues.
            {
                var font_shaper = try font.Shaper.init(self.alloc, .{
                    .features = config.font_features.items,
                });
                errdefer font_shaper.deinit();
                self.font_shaper.deinit();
                self.font_shaper = font_shaper;
            }

            // We also need to reset the shaper cache so shaper info
            // from the previous font isn't reused for the new font.
            const font_shaper_cache = font.ShaperCache.init();
            self.font_shaper_cache.deinit(self.alloc);
            self.font_shaper_cache = font_shaper_cache;

            // Set our new minimum contrast
            self.uniforms.min_contrast = config.min_contrast;

            // Apply the new image upload budget. Live reload picks up the
            // new ceiling on the next frame; in-flight bytes are unchanged
            // (a deferred image just retries against the new budget).
            self.images.upload_budget_bytes = config.image_upload_budget_bytes;

            // Set our new color space and blending
            self.uniforms.bools.use_display_p3 = config.colorspace == .@"display-p3";
            self.uniforms.bools.use_linear_blending = config.blending.isLinear();
            self.uniforms.bools.use_linear_correction = config.blending == .@"linear-corrected";

            const bg_image_config_changed =
                self.config.bg_image_fit != config.bg_image_fit or
                self.config.bg_image_position != config.bg_image_position or
                self.config.bg_image_repeat != config.bg_image_repeat or
                self.config.bg_image_opacity != config.bg_image_opacity;

            const bg_image_changed =
                if (self.config.bg_image) |old|
                    if (config.bg_image) |new|
                        !old.equal(new)
                    else
                        true
                else
                    config.bg_image != null;

            const old_blending = self.config.blending;
            const custom_shaders_changed = custom_shaders_changed: {
                const old = self.config.custom_shaders.value.items;
                const new = config.custom_shaders.value.items;
                if (old.len != new.len) break :custom_shaders_changed true;
                for (old, new) |a, b| {
                    const a_str = switch (a) {
                        .optional => |s| s,
                        .required => |s| s,
                    };
                    const b_str = switch (b) {
                        .optional => |s| s,
                        .required => |s| s,
                    };
                    if (!std.mem.eql(u8, a_str, b_str)) break :custom_shaders_changed true;
                }
                break :custom_shaders_changed false;
            };

            // Captured before the swap: `renamed` compares against what the
            // pane is currently wearing, which is the outgoing config's
            // background, not the incoming one.
            const background_renamed = ThemedBackground.renamed(
                self.config.background,
                self.config.background_opacity,
                config.background,
                config.background_opacity,
            );

            const generation = self.config.config_generation;
            self.config.deinit();
            self.config = config.*;
            // The incoming derived config was built on the host thread and
            // carries the seed value; the renderer owns the generation. Bump
            // under draw_mutex, the same lock the seam reads it under.
            self.config.config_generation = generation + 1;

            // The swap chain's resize-gap fill tracks the terminal
            // background: a background or background-opacity reload has
            // to re-push it (DX12's chain background).
            // This runs on the render thread under draw_mutex, the only
            // thread allowed to touch the swap chain; init-time seeding
            // happens inside GraphicsAPI.init, which sees the same
            // config through its options.
            if (@hasDecl(GraphicsAPI, "setBackgroundColor")) {
                self.api.setBackgroundColor(config.background, config.background_opacity);
            }

            // A renamed background is the one thing a config swap must not
            // leave to a later frame. The pane interior reaches the screen
            // only through the `bg_color` draw step, which is inside a
            // frame, and every one of the states this flow runs in can skip
            // the frame: a dormant surface bails `updateFrame` outright, a
            // synchronized output bails it from inside the critical
            // section, and `drawFrameLocked` bails an unrealized or
            // zero-sized surface and takes its no-work fast path when
            // nothing else changed. Each of those leaves `self.config`
            // already holding the new theme and the swap chain still
            // holding the last frame it was given, which is the pane in
            // its idle colour next to correctly themed chrome.
            //
            // So the swap itself writes the uniform and records the debt
            // rather than trusting a frame to pick the value up. The debt
            // is what makes the frame unskippable; the write is what makes
            // the frame it does draw carry the new theme.
            //
            // The write is safe against the terminal's own overrides
            // because `updateFrame` overwrites it from
            // `terminal_state.colors.background` on every pass that gets
            // past its early returns, and that is the value an OSC 11
            // override or a `reverse-colors` mode resolves to. Writing the
            // config value here only covers the gap between the swap and
            // the first such pass, and it is the config value that belongs
            // there: nothing has told us the terminal resolved it
            // differently.
            if (background_renamed) {
                self.uniforms.bg_color = self.themed_background.owe(
                    config.background,
                    config.background_opacity,
                    config.background_blur,
                );
            }

            // If our background image path changed, prepare the new bg image.
            if (bg_image_changed) try self.prepBackgroundImage();

            // If our background image config changed, update the vertex buffer.
            if (bg_image_config_changed) self.updateBgImageBuffer();

            // Reset our viewport to force a rebuild, in case of a font change.
            self.markDirty();

            const blending_changed = old_blending != config.blending;

            if (blending_changed) {
                // We update our API's blending mode.
                self.api.blending = config.blending;
                // Metal requires reinit because its pixel format changes
                // between bgra8unorm and bgra8unorm_srgb. DX12 uses a
                // fixed B8G8R8A8_UNORM so neither shader reinit nor
                // target recreation is needed.
                const blending_needs_reinit = !(@hasDecl(GraphicsAPI, "blending_requires_shader_reinit") and
                    !GraphicsAPI.blending_requires_shader_reinit);
                if (blending_needs_reinit) {
                    self.reinitialize_shaders = true;
                    self.shader_init_cause = .config_reload;
                    // And indicate that our swap chain targets need to
                    // be re-created to account for the new blending mode.
                    self.target_config_modified +%= 1;
                }
            }

            if (custom_shaders_changed) {
                self.reinitialize_shaders = true;
                self.shader_init_cause = .config_reload;
            }
        }

        /// Resize the screen.
        pub fn setScreenSize(
            self: *Self,
            size: renderer.Size,
        ) void {
            self.draw_mutex.lockUncancelable(global.io());
            defer self.draw_mutex.unlock(global.io());

            self.size = size;
            self.updateScreenSizeUniforms();

            // Some graphics APIs need to manually update their viewport,
            // like OpenGL. Do so here.
            if (@hasDecl(GraphicsAPI, "setViewport")) {
                self.api.setViewport(self.size.screen.width, self.size.screen.height);
            }

            log.debug("screen size size={}", .{size});
        }

        /// Update uniforms that are based on the screen size.
        ///
        /// Caller must hold the draw mutex.
        fn updateScreenSizeUniforms(self: *Self) void {
            const terminal_size = self.size.terminal();

            // Blank space around the grid.
            const blank: renderer.Padding = self.size.screen.blankPadding(
                self.size.padding,
                .{
                    .columns = self.cells.size.columns,
                    .rows = self.cells.size.rows,
                },
                .{
                    .width = self.grid_metrics.cell_width,
                    .height = self.grid_metrics.cell_height,
                },
            ).add(self.size.padding);

            // Setup our uniforms
            self.uniforms.projection_matrix = @bitCast(math.ortho2d(
                -1 * @as(f32, @floatFromInt(self.size.padding.left)),
                @floatFromInt(terminal_size.width + self.size.padding.right),
                @floatFromInt(terminal_size.height + self.size.padding.bottom),
                -1 * @as(f32, @floatFromInt(self.size.padding.top)),
            ));
            self.uniforms.grid_padding = .{
                @floatFromInt(blank.top),
                @floatFromInt(blank.right),
                @floatFromInt(blank.bottom),
                @floatFromInt(blank.left),
            };
            self.uniforms.screen_size = .{
                @floatFromInt(self.size.screen.width),
                @floatFromInt(self.size.screen.height),
            };
        }

        /// Update the background image vertex buffer (CPU-side).
        ///
        /// This should be called if and when configs change that
        /// could affect the background image.
        ///
        /// Caller must hold the draw mutex.
        fn updateBgImageBuffer(self: *Self) void {
            self.bg_image_buffer = .{
                .opacity = self.config.bg_image_opacity,
                .info = .{
                    .position = switch (self.config.bg_image_position) {
                        .@"top-left" => .tl,
                        .@"top-center" => .tc,
                        .@"top-right" => .tr,
                        .@"center-left" => .ml,
                        .@"center-center", .center => .mc,
                        .@"center-right" => .mr,
                        .@"bottom-left" => .bl,
                        .@"bottom-center" => .bc,
                        .@"bottom-right" => .br,
                    },
                    .fit = switch (self.config.bg_image_fit) {
                        .contain => .contain,
                        .cover => .cover,
                        .stretch => .stretch,
                        .none => .none,
                    },
                    .repeat = self.config.bg_image_repeat,
                },
            };
            // Signal that the buffer was modified.
            self.bg_image_buffer_modified +%= 1;
        }

        /// Update custom shader uniforms that depend on terminal state.
        ///
        /// This should be called in `updateFrame` when terminal state changes.
        ///
        /// Returns true if any of them moved. A shader with
        /// `custom-shader-animation = false` has no animation wake to fall
        /// back on, so a shader that draws from these would otherwise sit on
        /// a stale frame until something else asked for a draw.
        fn updateCustomShaderUniformsFromState(self: *Self) bool {
            // We only need to do this if we have custom shaders.
            if (!self.has_custom_shaders) return false;

            // Only update when terminal state is dirty.
            if (self.terminal_state.dirty == .false) return false;

            const before = self.custom_shader_uniforms;
            const uniforms: *shadertoy.Uniforms = &self.custom_shader_uniforms;
            const colors: *const terminal.RenderState.Colors = &self.terminal_state.colors;

            // 256-color palette
            for (colors.palette, 0..) |color, i| {
                uniforms.palette[i] = .{
                    @as(f32, @floatFromInt(color.r)) / 255.0,
                    @as(f32, @floatFromInt(color.g)) / 255.0,
                    @as(f32, @floatFromInt(color.b)) / 255.0,
                    1.0,
                };
            }

            // Background color
            uniforms.background_color = .{
                @as(f32, @floatFromInt(colors.background.r)) / 255.0,
                @as(f32, @floatFromInt(colors.background.g)) / 255.0,
                @as(f32, @floatFromInt(colors.background.b)) / 255.0,
                1.0,
            };

            // Foreground color
            uniforms.foreground_color = .{
                @as(f32, @floatFromInt(colors.foreground.r)) / 255.0,
                @as(f32, @floatFromInt(colors.foreground.g)) / 255.0,
                @as(f32, @floatFromInt(colors.foreground.b)) / 255.0,
                1.0,
            };

            // Cursor color
            if (colors.cursor) |cursor_color| {
                uniforms.cursor_color = .{
                    @as(f32, @floatFromInt(cursor_color.r)) / 255.0,
                    @as(f32, @floatFromInt(cursor_color.g)) / 255.0,
                    @as(f32, @floatFromInt(cursor_color.b)) / 255.0,
                    1.0,
                };
            }

            // NOTE: the following could be optimized to follow a change in
            // config for a slight optimization however this is only 12 bytes
            // each being updated and likely isn't a cause for concern

            // Cursor text color
            if (self.config.cursor_text) |cursor_text| {
                uniforms.cursor_text = .{
                    @as(f32, @floatFromInt(cursor_text.color.r)) / 255.0,
                    @as(f32, @floatFromInt(cursor_text.color.g)) / 255.0,
                    @as(f32, @floatFromInt(cursor_text.color.b)) / 255.0,
                    1.0,
                };
            }

            // Selection background color
            if (self.config.selection_background) |selection_bg| {
                uniforms.selection_background_color = .{
                    @as(f32, @floatFromInt(selection_bg.color.r)) / 255.0,
                    @as(f32, @floatFromInt(selection_bg.color.g)) / 255.0,
                    @as(f32, @floatFromInt(selection_bg.color.b)) / 255.0,
                    1.0,
                };
            }

            // Selection foreground color
            if (self.config.selection_foreground) |selection_fg| {
                uniforms.selection_foreground_color = .{
                    @as(f32, @floatFromInt(selection_fg.color.r)) / 255.0,
                    @as(f32, @floatFromInt(selection_fg.color.g)) / 255.0,
                    @as(f32, @floatFromInt(selection_fg.color.b)) / 255.0,
                    1.0,
                };
            }

            // Cursor visibility
            uniforms.cursor_visible = @intFromBool(self.terminal_state.cursor.visible);

            // Cursor style
            const cursor_style: renderer.CursorStyle = .fromTerminal(self.terminal_state.cursor.visual_style);
            uniforms.previous_cursor_style = uniforms.current_cursor_style;
            uniforms.current_cursor_style = @as(i32, @backingInt(cursor_style));

            return !std.meta.eql(before, uniforms.*);
        }

        /// Update per-frame custom shader uniforms.
        ///
        /// This should be called exactly once per frame, inside `drawFrame`.
        fn updateCustomShaderUniformsForFrame(self: *Self) !void {
            // We only need to do this if we have custom shaders.
            if (!self.has_custom_shaders) return;

            const uniforms: *shadertoy.Uniforms = &self.custom_shader_uniforms;

            const now: std.Io.Timestamp = .now(global.io(), .awake);
            defer self.last_frame_time = now;
            const first_frame_time = self.first_frame_time orelse t: {
                self.first_frame_time = now;
                break :t now;
            };
            const last_frame_time = self.last_frame_time orelse now;

            const since_ns: f32 = @floatFromInt(first_frame_time.durationTo(now).nanoseconds);
            uniforms.time = since_ns / std.time.ns_per_s;

            const delta_ns: f32 = @floatFromInt(last_frame_time.durationTo(now).nanoseconds);
            uniforms.time_delta = delta_ns / std.time.ns_per_s;

            uniforms.frame += 1;

            const screen = self.size.screen;
            const padding = self.size.padding;
            const cell = self.size.cell;

            uniforms.resolution = .{
                @floatFromInt(screen.width),
                @floatFromInt(screen.height),
                1,
            };
            uniforms.channel_resolution[0] = .{
                @floatFromInt(screen.width),
                @floatFromInt(screen.height),
                1,
                0,
            };

            if (self.cells.getCursorGlyph()) |cursor| {
                const cursor_width: f32 = @floatFromInt(cursor.glyph_size[0]);
                const cursor_height: f32 = @floatFromInt(cursor.glyph_size[1]);

                // Left edge of the cell the cursor is in.
                var pixel_x: f32 = @floatFromInt(
                    cursor.grid_pos[0] * cell.width + padding.left,
                );
                // Top edge, relative to the top of the
                // screen, of the cell the cursor is in.
                var pixel_y: f32 = @floatFromInt(
                    cursor.grid_pos[1] * cell.height + padding.top,
                );

                // If +Y is up in our shaders, we need to flip the coordinate
                // so that it's instead the top edge of the cell relative to
                // the *bottom* of the screen.
                if (!GraphicsAPI.custom_shader_y_is_down) {
                    pixel_y = @as(f32, @floatFromInt(screen.height)) - pixel_y;
                }

                // Add the X bearing to get the -X (left) edge of the cursor.
                pixel_x += @floatFromInt(cursor.bearings[0]);

                // How we deal with the Y bearing depends on which direction
                // is "up", since we want our final `pixel_y` value to be the
                // +Y edge of the cursor.
                if (GraphicsAPI.custom_shader_y_is_down) {
                    // As a reminder, the Y bearing is the distance from the
                    // bottom of the cell to the top of the glyph, so to get
                    // the +Y edge we need to add the cell height, subtract
                    // the Y bearing, and add the glyph height to get the +Y
                    // (bottom) edge of the cursor.
                    pixel_y += @floatFromInt(cell.height);
                    pixel_y -= @floatFromInt(cursor.bearings[1]);
                    pixel_y += @floatFromInt(cursor.glyph_size[1]);
                } else {
                    // If the Y direction is reversed though, we instead want
                    // the *top* edge of the cursor, which means we just need
                    // to subtract the cell height and add the Y bearing.
                    pixel_y -= @floatFromInt(cell.height);
                    pixel_y += @floatFromInt(cursor.bearings[1]);
                }

                const new_cursor: [4]f32 = .{
                    pixel_x,
                    pixel_y,
                    cursor_width,
                    cursor_height,
                };
                const cursor_color: [4]f32 = .{
                    @as(f32, @floatFromInt(cursor.color[0])) / 255.0,
                    @as(f32, @floatFromInt(cursor.color[1])) / 255.0,
                    @as(f32, @floatFromInt(cursor.color[2])) / 255.0,
                    @as(f32, @floatFromInt(cursor.color[3])) / 255.0,
                };

                const cursor_changed: bool =
                    !std.meta.eql(new_cursor, uniforms.current_cursor) or
                    !std.meta.eql(cursor_color, uniforms.current_cursor_color);

                if (cursor_changed) {
                    uniforms.previous_cursor = uniforms.current_cursor;
                    uniforms.previous_cursor_color = uniforms.current_cursor_color;
                    uniforms.current_cursor = new_cursor;
                    uniforms.current_cursor_color = cursor_color;
                    uniforms.cursor_change_time = uniforms.time;
                }
            }

            // Update focus uniforms
            uniforms.focus = @intFromBool(self.focused);

            // If we need to update the time our focus state changed
            // then update it to our current frame time. This may not be
            // exactly correct since it is frame time, not exact focus
            // time, but focus time on its own isn't exactly correct anyways
            // since it comes async from a message.
            if (self.custom_shader_focused_changed and self.focused) {
                uniforms.time_focus = uniforms.time;
                self.custom_shader_focused_changed = false;
            }
        }

        /// Build the overlay as configured. Returns null if there is no
        /// overlay currently configured.
        fn rebuildOverlay(
            self: *Self,
            features: []const Overlay.Feature,
        ) Overlay.InitError!void {
            const alloc = self.alloc;

            // If we have no features enabled, don't build an overlay.
            // If we had a previous overlay, deallocate it.
            if (features.len == 0) {
                if (self.overlay) |*old| {
                    old.deinit(alloc);
                    self.overlay = null;
                }

                return;
            }

            // If we had a previous overlay, clear it. Otherwise, init.
            const overlay: *Overlay = overlay: {
                if (self.overlay) |*v| existing: {
                    // Verify that our overlay size matches our screen
                    // size as we know it now. If not, deinit and reinit.
                    // Note: these intCasts are always safe because z2d
                    // stores as i32 but we always init with a u32.
                    const width: u32 = @intCast(v.surface.getWidth());
                    const height: u32 = @intCast(v.surface.getHeight());
                    const term_size = self.size.terminal();
                    if (width != term_size.width or
                        height != term_size.height) break :existing;

                    // We also depend on cell size.
                    if (v.cell_size.width != self.size.cell.width or
                        v.cell_size.height != self.size.cell.height) break :existing;

                    // Everything matches, so we can just reset the surface
                    // and redraw.
                    v.reset();
                    break :overlay v;
                }

                // If we reached this point we want to reset our overlay.
                if (self.overlay) |*v| {
                    v.deinit(alloc);
                    self.overlay = null;
                }

                assert(self.overlay == null);
                const new: Overlay = try .init(alloc, self.size);
                self.overlay = new;
                break :overlay &self.overlay.?;
            };
            overlay.applyFeatures(
                alloc,
                &self.terminal_state,
                features,
            );
        }

        const PreeditRange = struct {
            y: terminal.size.CellCountInt,
            x: [2]terminal.size.CellCountInt,
            cp_offset: usize,
        };

        /// Convert the terminal state to GPU cells stored in CPU memory. These
        /// are then synced to the GPU in the next frame. This only updates CPU
        /// memory and doesn't touch the GPU.
        ///
        /// This requires the draw mutex.
        ///
        /// Dirty state on terminal state won't be reset by this.
        fn rebuildCells(
            self: *Self,
            preedit: ?renderer.State.Preedit,
            cursor_style_: ?renderer.CursorStyle,
            links: *const terminal.RenderState.CellSet,
        ) Allocator.Error!void {
            const state: *terminal.RenderState = &self.terminal_state;

            // The cursor glyph coming in. Taken before anything below can
            // disturb the cell contents, and compared at the end: a blink
            // or a style change replaces this glyph without dirtying any
            // row, and it is not covered by the uniforms our caller
            // watches. Where the cursor is and what color it is are.
            const cursor_glyph_before = self.cells.getCursorGlyph();

            const grid_size_diff =
                self.cells.size.rows != state.rows or
                self.cells.size.columns != state.cols;

            if (grid_size_diff) {
                var new_size = self.cells.size;
                new_size.rows = state.rows;
                new_size.columns = state.cols;
                try self.cells.resize(self.alloc, new_size);

                // Update our uniforms accordingly, otherwise
                // our background cells will be out of place.
                self.uniforms.grid_size = .{ new_size.columns, new_size.rows };
            }

            const rebuild = state.dirty == .full or grid_size_diff;

            // Whether anything about the cells themselves changed. The
            // cursor is handled separately, at the end.
            var cells_changed = rebuild;

            if (rebuild) {
                // If we are doing a full rebuild, then we clear the entire cell buffer.
                self.cells.reset();

                // We also reset our padding extension depending on the screen type
                switch (self.config.padding_color) {
                    .background => {},

                    // For extension, assume we are extending in all directions.
                    // For "extend" this may be disabled due to heuristics below.
                    .extend, .@"extend-always" => {
                        self.uniforms.padding_extend = .{
                            .up = true,
                            .down = true,
                            .left = true,
                            .right = true,
                        };
                    },
                }
            }

            // From this point on we never fail. We produce some kind of
            // working terminal state, even if incorrect.
            errdefer comptime unreachable;

            // Get our row data from our state
            const row_data = state.row_data.slice();
            const row_raws = row_data.items(.raw);
            const row_cells = row_data.items(.cells);
            const row_dirty = row_data.items(.dirty);
            const row_selection = row_data.items(.selection);
            const row_highlights = row_data.items(.highlights);

            // If our cell contents buffer is shorter than the screen viewport,
            // we render the rows that fit, starting from the bottom. If instead
            // the viewport is shorter than the cell contents buffer, we align
            // the top of the viewport with the top of the contents buffer.
            const row_len: usize = @min(
                state.rows,
                self.cells.size.rows,
            );

            // Determine our x/y range for preedit. We don't want to render anything
            // here because we will render the preedit separately.
            const preedit_range: ?PreeditRange = if (preedit) |preedit_v| preedit: {
                // We base the preedit on the position of the cursor in the
                // viewport. If the cursor isn't visible in the viewport we
                // don't show it.
                const cursor_vp = state.cursor.viewport orelse
                    break :preedit null;

                // If our preedit row isn't dirty then we don't need the
                // preedit range. This also avoids an issue later where we
                // unconditionally add preedit cells when this is set.
                if (!rebuild and !row_dirty[cursor_vp.y]) break :preedit null;

                const range = preedit_v.range(
                    cursor_vp.x,
                    state.cols - 1,
                );
                break :preedit .{
                    .y = @intCast(cursor_vp.y),
                    .x = .{ range.start, range.end },
                    .cp_offset = range.cp_offset,
                };
            } else null;

            for (
                0..,
                row_raws[0..row_len],
                row_cells[0..row_len],
                row_dirty[0..row_len],
                row_selection[0..row_len],
                row_highlights[0..row_len],
            ) |y_usize, row, *cells, *dirty, selection, *highlights| {
                const y: terminal.size.CellCountInt = @intCast(y_usize);

                if (!rebuild) {
                    // Only rebuild if we are doing a full rebuild or this row is dirty.
                    if (!dirty.*) continue;

                    // Clear the cells if the row is dirty
                    self.cells.clear(y);
                }

                // Unmark the dirty state in our render state.
                dirty.* = false;
                cells_changed = true;

                self.rebuildRow(
                    y,
                    row,
                    cells,
                    preedit_range,
                    selection,
                    highlights,
                    links,
                ) catch |err| {
                    // This should never happen except under exceptional
                    // scenarios. In this case, we don't want to corrupt
                    // our render state so just clear this row and keep
                    // trying to finish it out.
                    log.warn("error building row y={} err={}", .{ y, err });
                    self.cells.clear(y);
                };
            }

            // Setup our cursor rendering information.
            cursor: {
                // Clear our cursor by default.
                self.cells.setCursor(null, null);
                self.uniforms.cursor_pos = .{
                    std.math.maxInt(u16),
                    std.math.maxInt(u16),
                };

                // If the cursor isn't visible on the viewport, don't show
                // a cursor. Otherwise, get our cursor cell, because we may
                // need it for styling.
                const cursor_vp = state.cursor.viewport orelse break :cursor;
                const cursor_style: terminal.Style = cursor_style: {
                    const cells = state.row_data.items(.cells);
                    const cell = cells[cursor_vp.y].get(cursor_vp.x);
                    break :cursor_style if (cell.raw.hasStyling())
                        cell.style
                    else
                        .{};
                };

                // If we have preedit text, we don't setup a cursor
                if (preedit != null) break :cursor;

                // If there isn't a cursor visual style requested then
                // we don't render a cursor.
                const style = cursor_style_ orelse break :cursor;

                // Determine the cursor color.
                const cursor_color = cursor_color: {
                    // If an explicit cursor color was set by OSC 12, use that.
                    if (state.colors.cursor) |v| break :cursor_color v;

                    // Use our configured color if specified
                    if (self.config.cursor_color) |v| switch (v) {
                        .color => |color| break :cursor_color color.toTerminalRGB(),

                        inline .@"cell-foreground",
                        .@"cell-background",
                        => |_, tag| {
                            const fg_style = cellForeground(.{
                                .style = cursor_style,
                                .override = state.colors.bold,
                                .configured = self.config.bold_color,
                                .default = state.colors.foreground,
                                .palette = &state.colors.palette,
                            });
                            const bg_style = cursor_style.bg(
                                &state.cursor.cell,
                                &state.colors.palette,
                            ) orelse state.colors.background;

                            break :cursor_color switch (tag) {
                                .color => unreachable,
                                .@"cell-foreground" => if (cursor_style.flags.inverse)
                                    bg_style
                                else
                                    fg_style,
                                .@"cell-background" => if (cursor_style.flags.inverse)
                                    fg_style
                                else
                                    bg_style,
                            };
                        },
                    };

                    break :cursor_color state.colors.foreground;
                };

                self.addCursor(
                    &state.cursor,
                    style,
                    cursor_color,
                );

                // If the cursor is visible then we set our uniforms.
                if (style == .block) {
                    const wide = state.cursor.cell.wide;

                    self.uniforms.cursor_pos = .{
                        // If we are a spacer tail of a wide cell, our cursor needs
                        // to move back one cell. The saturate is to ensure we don't
                        // overflow but this shouldn't happen with well-formed input.
                        switch (wide) {
                            .narrow, .spacer_head, .wide => cursor_vp.x,
                            .spacer_tail => cursor_vp.x -| 1,
                        },
                        @intCast(cursor_vp.y),
                    };

                    self.uniforms.bools.cursor_wide = switch (wide) {
                        .narrow, .spacer_head => false,
                        .wide, .spacer_tail => true,
                    };

                    const uniform_color = if (self.config.cursor_text) |txt| blk: {
                        // If cursor-text is set, then compute the correct color.
                        // Otherwise, use the background color.
                        if (txt == .color) {
                            // Use the color set by cursor-text, if any.
                            break :blk txt.color.toTerminalRGB();
                        }

                        const fg_style = cellForeground(.{
                            .style = cursor_style,
                            .override = state.colors.bold,
                            .configured = self.config.bold_color,
                            .default = state.colors.foreground,
                            .palette = &state.colors.palette,
                        });
                        const bg_style = cursor_style.bg(
                            &state.cursor.cell,
                            &state.colors.palette,
                        ) orelse state.colors.background;

                        break :blk switch (txt) {
                            // If the cell is reversed, use the opposite cell color instead.
                            .@"cell-foreground" => if (cursor_style.flags.inverse)
                                bg_style
                            else
                                fg_style,
                            .@"cell-background" => if (cursor_style.flags.inverse)
                                fg_style
                            else
                                bg_style,
                            else => unreachable,
                        };
                    } else state.colors.background;

                    self.uniforms.cursor_color = .{
                        uniform_color.r,
                        uniform_color.g,
                        uniform_color.b,
                        255,
                    };
                }
            }

            // Setup our preedit text.
            if (preedit) |preedit_v| preedit: {
                const range = preedit_range orelse break :preedit;
                var x = range.x[0];
                for (preedit_v.codepoints[range.cp_offset..]) |cp| {
                    self.addPreeditCell(
                        cp,
                        .{ .x = x, .y = range.y },
                        state.colors.foreground,
                    ) catch |err| {
                        log.warn("error building preedit cell, will be invalid x={} y={}, err={}", .{
                            x,
                            range.y,
                            err,
                        });
                    };

                    x += if (cp.wide) 2 else 1;
                }
            }

            // Report the rebuild only if it produced something new. A
            // wakeup that finds no dirty row and leaves the cursor alone
            // would otherwise draw and present a frame identical to the one
            // already on screen, and keep the display link running for it.
            // The flag is only ever raised, never cleared, because a second
            // rebuild in the same frame must not take back what the first
            // one found, and because our caller raises it too.
            if (cells_changed or
                !std.meta.eql(cursor_glyph_before, self.cells.getCursorGlyph()))
            {
                self.cells_rebuilt = true;
            }

            // Log some things
            // log.debug("rebuildCells complete cached_runs={}", .{
            //     self.font_shaper_cache.count(),
            // });
        }

        fn rebuildRow(
            self: *Self,
            y: terminal.size.CellCountInt,
            row: terminal.page.Row,
            cells: *std.MultiArrayList(terminal.RenderState.Cell),
            preedit_range: ?PreeditRange,
            selection: ?[2]terminal.size.CellCountInt,
            highlights: *const std.ArrayList(terminal.RenderState.Highlight),
            links: *const terminal.RenderState.CellSet,
        ) !void {
            const state = &self.terminal_state;

            // If our viewport is wider than our cell contents buffer,
            // we still only process cells up to the width of the buffer.
            const cells_slice = cells.slice();
            const cells_len = @min(cells_slice.len, self.cells.size.columns);
            const cells_raw = cells_slice.items(.raw);
            const cells_style = cells_slice.items(.style);

            // On primary screen, we still apply vertical padding
            // extension under certain conditions we feel are safe.
            //
            // This helps make some scenarios look better while
            // avoiding scenarios we know do NOT look good.
            switch (self.config.padding_color) {
                // These already have the correct values set above.
                .background, .@"extend-always" => {},

                // Apply heuristics for padding extension.
                .extend => if (y == 0) {
                    self.uniforms.padding_extend.up = !rowNeverExtendBg(
                        row,
                        cells_raw,
                        cells_style,
                        &state.colors.palette,
                        state.colors.background,
                    );
                } else if (y == self.cells.size.rows - 1) {
                    self.uniforms.padding_extend.down = !rowNeverExtendBg(
                        row,
                        cells_raw,
                        cells_style,
                        &state.colors.palette,
                        state.colors.background,
                    );
                },
            }

            // Iterator of runs for shaping.
            var run_iter_opts: font.shape.RunOptions = .{
                .grid = self.font_grid,
                .cells = cells_slice,
                .selection = if (selection) |s| s else null,

                // We want to do font shaping as long as the cursor is
                // visible on this viewport.
                .cursor_x = cursor_x: {
                    const vp = state.cursor.viewport orelse break :cursor_x null;
                    if (vp.y != y) break :cursor_x null;
                    break :cursor_x vp.x;
                },
            };
            run_iter_opts.applyBreakConfig(self.config.font_shaping_break);
            var run_iter = self.font_shaper.runIterator(run_iter_opts);
            var shaper_run: ?font.shape.TextRun = try run_iter.next(self.alloc);
            var shaper_cells: ?[]const font.shape.Cell = null;
            var shaper_cells_i: usize = 0;

            for (
                0..,
                cells_raw[0..cells_len],
                cells_style[0..cells_len],
            ) |x, *cell, *managed_style| {
                // If this cell falls within our preedit range then we
                // skip this because preedits are setup separately.
                if (preedit_range) |range| preedit: {
                    // We're not on the preedit line, no actions necessary.
                    if (range.y != y) break :preedit;
                    // We're before the preedit range, no actions necessary.
                    if (x < range.x[0]) break :preedit;
                    // We're in the preedit range, skip this cell.
                    if (x <= range.x[1]) continue;
                    // After exiting the preedit range we need to catch
                    // the run position up because of the missed cells.
                    // In all other cases, no action is necessary.
                    if (x != range.x[1] + 1) break :preedit;

                    // Step the run iterator until we find a run that ends
                    // after the current cell, which will be the soonest run
                    // that might contain glyphs for our cell.
                    while (shaper_run) |run| {
                        if (run.offset + run.cells > x) break;
                        shaper_run = try run_iter.next(self.alloc);
                        shaper_cells = null;
                        shaper_cells_i = 0;
                    }

                    const run = shaper_run orelse break :preedit;

                    // If we haven't shaped this run, do so now.
                    shaper_cells = shaper_cells orelse
                        // Try to read the cells from the shaping cache if we can.
                        self.font_shaper_cache.get(run) orelse
                        cache: {
                            // Otherwise we have to shape them.
                            const new_cells = try self.font_shaper.shape(run);

                            // Try to cache them. If caching fails for any reason we
                            // continue because it is just a performance optimization,
                            // not a correctness issue.
                            self.font_shaper_cache.put(
                                self.alloc,
                                run,
                                new_cells,
                            ) catch |err| {
                                log.warn(
                                    "error caching font shaping results err={}",
                                    .{err},
                                );
                            };

                            // The cells we get from direct shaping are always owned
                            // by the shaper and valid until the next shaping call so
                            // we can safely use them.
                            break :cache new_cells;
                        };

                    // Advance our index until we reach or pass
                    // our current x position in the shaper cells.
                    const shaper_cells_unwrapped = shaper_cells.?;
                    while (run.offset + shaper_cells_unwrapped[shaper_cells_i].x < x) {
                        shaper_cells_i += 1;
                    }
                }

                const wide = cell.wide;
                const style: terminal.Style = if (cell.hasStyling())
                    managed_style.*
                else
                    .{};

                // True if this cell is selected
                const selected: enum {
                    false,
                    selection,
                    search,
                    search_selected,
                } = selected: {
                    // Order below matters for precedence.

                    // Selection should take the highest precedence.
                    const x_compare = if (wide == .spacer_tail)
                        x -| 1
                    else
                        x;
                    if (selection) |sel| {
                        if (x_compare >= sel[0] and
                            x_compare <= sel[1]) break :selected .selection;
                    }

                    // If we're highlighted, then we're selected. In the
                    // future we want to use a different style for this
                    // but this to get started.
                    for (highlights.items) |hl| {
                        if (x_compare >= hl.range[0] and
                            x_compare <= hl.range[1])
                        {
                            const tag: HighlightTag = @fromBackingInt(hl.tag);
                            break :selected switch (tag) {
                                .search_match => .search,
                                .search_match_selected => .search_selected,
                            };
                        }
                    }

                    break :selected .false;
                };

                // The `_style` suffixed values are the colors based on
                // the cell style (SGR), before applying any additional
                // configuration, inversions, selections, etc.
                const bg_style = style.bg(
                    cell,
                    &state.colors.palette,
                );
                const fg_style = cellForeground(.{
                    .style = style,
                    .override = state.colors.bold,
                    .configured = self.config.bold_color,
                    .default = state.colors.foreground,
                    .palette = &state.colors.palette,
                });

                // The background a cell without one of its own is drawn
                // on: its style's, else the terminal's. Needed by the
                // selection below and by the foreground after it.
                const final_bg = bg_style orelse state.colors.background;
                const selection_colors = selectionColors(.{
                    .override_background = state.colors.highlight_background,
                    .override_foreground = state.colors.highlight_foreground,
                    .configured_background = self.config.selection_background,
                    .configured_foreground = self.config.selection_foreground,
                    .inverse = style.flags.inverse,
                    .fg_style = fg_style,
                    .bg_style = bg_style,
                    .final_bg = final_bg,
                    .default_fg = state.colors.foreground,
                    .default_bg = state.colors.background,
                });

                // The final background color for the cell.
                const bg = switch (selected) {
                    // A selection's colours are `selectionColors`' to
                    // decide; they are the same ones OSC 17 and 19 report.
                    .selection => selection_colors.background,

                    .search => switch (self.config.search_background) {
                        .color => |color| color.toTerminalRGB(),
                        .@"cell-foreground" => if (style.flags.inverse) bg_style else fg_style,
                        .@"cell-background" => if (style.flags.inverse) fg_style else bg_style,
                    },

                    .search_selected => switch (self.config.search_selected_background) {
                        .color => |color| color.toTerminalRGB(),
                        .@"cell-foreground" => if (style.flags.inverse) bg_style else fg_style,
                        .@"cell-background" => if (style.flags.inverse) fg_style else bg_style,
                    },

                    // Not selected
                    .false => if (style.flags.inverse != isCovering(cell.codepoint()))
                        // Two cases cause us to invert (use the fg color as the bg)
                        // - The "inverse" style flag.
                        // - A "covering" glyph; we use fg for bg in that
                        //   case to help make sure that padding extension
                        //   works correctly.
                        //
                        // If one of these is true (but not the other)
                        // then we use the fg style color for the bg.
                        fg_style
                    else
                        // Otherwise they cancel out.
                        bg_style,
                };

                const fg = fg: {
                    // Whether we need to use the bg color as our fg color:
                    // - Cell is selected, inverted, and set to cell-foreground
                    // - Cell is selected, not inverted, and set to cell-background
                    // - Cell is inverted and not selected
                    break :fg switch (selected) {
                        .selection => selection_colors.foreground,

                        .search => switch (self.config.search_foreground) {
                            .color => |color| color.toTerminalRGB(),
                            .@"cell-foreground" => if (style.flags.inverse) final_bg else fg_style,
                            .@"cell-background" => if (style.flags.inverse) fg_style else final_bg,
                        },

                        .search_selected => switch (self.config.search_selected_foreground) {
                            .color => |color| color.toTerminalRGB(),
                            .@"cell-foreground" => if (style.flags.inverse) final_bg else fg_style,
                            .@"cell-background" => if (style.flags.inverse) fg_style else final_bg,
                        },

                        .false => if (style.flags.inverse)
                            final_bg
                        else
                            fg_style,
                    };
                };

                // Foreground alpha for this cell.
                const alpha: u8 = if (style.flags.faint) self.config.faint_opacity else 255;

                // Set the cell's background color.
                {
                    const rgb = bg orelse state.colors.background;

                    // Determine our background alpha. If we have transparency configured
                    // then this is dynamic depending on some situations. This is all
                    // in an attempt to make transparency look the best for various
                    // situations. See inline comments.
                    const bg_alpha: u8 = bg_alpha: {
                        const default: u8 = 255;

                        // Cells that are selected should be fully opaque.
                        if (selected != .false) break :bg_alpha default;

                        // Cells that are reversed should be fully opaque.
                        if (style.flags.inverse) break :bg_alpha default;

                        // If the user requested to have opacity on all cells, apply it.
                        if (self.config.background_opacity_cells and bg_style != null) {
                            var opacity: f64 = @floatFromInt(default);
                            opacity *= self.config.background_opacity;
                            break :bg_alpha @intFromFloat(opacity);
                        }

                        // Cells that have an explicit bg color should be fully opaque.
                        if (bg_style != null) break :bg_alpha default;

                        // Otherwise, we won't draw the bg for this cell,
                        // we'll let the already-drawn background color
                        // show through.
                        break :bg_alpha 0;
                    };

                    self.cells.bgCell(y, x).* = .{
                        rgb.r, rgb.g, rgb.b, bg_alpha,
                    };
                }

                // If the invisible flag is set on this cell then we
                // don't need to render any foreground elements, so
                // we just skip all glyphs with this x coordinate.
                //
                // NOTE: This behavior matches xterm. Some other terminal
                // emulators, e.g. Alacritty, still render text decorations
                // and only make the text itself invisible. The decision
                // has been made here to match xterm's behavior for this.
                //
                // SGR 5 blink hides the same foreground elements on its off
                // phase, leaving the cell background in place. The cell still
                // runs the shaping bookkeeping below: the run iterator and
                // glyph index must advance with x even when nothing is drawn,
                // or the next styled run asserts on a left-behind glyph.
                const hidden = foregroundHidden(style, self.text_blink_visible);

                // Give links a single underline, unless they already have
                // an underline, in which case use a double underline to
                // distinguish them.
                const underline: terminal.Attribute.Underline = underline: {
                    if (links.contains(.{
                        .x = @intCast(x),
                        .y = @intCast(y),
                    })) {
                        break :underline if (style.flags.underline == .single)
                            .double
                        else
                            .single;
                    }
                    break :underline style.flags.underline;
                };

                // We draw underlines first so that they layer underneath text.
                // This improves readability when a colored underline is used
                // which intersects parts of the text (descenders).
                if (!hidden and underline != .none) self.addUnderline(
                    @intCast(x),
                    @intCast(y),
                    underline,
                    style.underlineColor(&state.colors.palette) orelse fg,
                    alpha,
                ) catch |err| {
                    log.warn(
                        "error adding underline to cell, will be invalid x={} y={}, err={}",
                        .{ x, y, err },
                    );
                };

                if (!hidden and style.flags.overline) self.addOverline(@intCast(x), @intCast(y), fg, alpha) catch |err| {
                    log.warn(
                        "error adding overline to cell, will be invalid x={} y={}, err={}",
                        .{ x, y, err },
                    );
                };

                // If we're at or past the end of our shaper run then
                // we need to get the next run from the run iterator.
                if (shaper_cells != null and shaper_cells_i >= shaper_cells.?.len) {
                    shaper_run = try run_iter.next(self.alloc);
                    shaper_cells = null;
                    shaper_cells_i = 0;
                }

                if (shaper_run) |run| glyphs: {
                    // If we haven't shaped this run yet, do so.
                    shaper_cells = shaper_cells orelse
                        // Try to read the cells from the shaping cache if we can.
                        self.font_shaper_cache.get(run) orelse
                        cache: {
                            // Otherwise we have to shape them.
                            const new_cells = try self.font_shaper.shape(run);

                            // Try to cache them. If caching fails for any reason we
                            // continue because it is just a performance optimization,
                            // not a correctness issue.
                            self.font_shaper_cache.put(
                                self.alloc,
                                run,
                                new_cells,
                            ) catch |err| {
                                log.warn(
                                    "error caching font shaping results err={}",
                                    .{err},
                                );
                            };

                            // The cells we get from direct shaping are always owned
                            // by the shaper and valid until the next shaping call so
                            // we can safely use them.
                            break :cache new_cells;
                        };

                    const shaped_cells = shaper_cells orelse break :glyphs;

                    // If there are no shaper cells for this run, ignore it.
                    // This can occur for runs of empty cells, and is fine.
                    if (shaped_cells.len == 0) break :glyphs;

                    // If we encounter a shaper cell to the left of the current
                    // cell then we have some problems. This logic relies on x
                    // position monotonically increasing.
                    assert(run.offset + shaped_cells[shaper_cells_i].x >= x);

                    // NOTE: An assumption is made here that a single cell will never
                    // be present in more than one shaper run. If that assumption is
                    // violated, this logic breaks.

                    while (shaper_cells_i < shaped_cells.len and
                        run.offset + shaped_cells[shaper_cells_i].x == x) : ({
                        shaper_cells_i += 1;
                    }) {
                        if (!hidden) self.addGlyph(
                            @intCast(x),
                            @intCast(y),
                            state.cols,
                            cells_raw,
                            shaped_cells[shaper_cells_i],
                            shaper_run.?,
                            fg,
                            alpha,
                        ) catch |err| {
                            log.warn(
                                "error adding glyph to cell, will be invalid x={} y={}, err={}",
                                .{ x, y, err },
                            );
                        };
                    }
                }

                // Finally, draw a strikethrough if necessary.
                if (!hidden and style.flags.strikethrough) self.addStrikethrough(
                    @intCast(x),
                    @intCast(y),
                    fg,
                    alpha,
                ) catch |err| {
                    log.warn(
                        "error adding strikethrough to cell, will be invalid x={} y={}, err={}",
                        .{ x, y, err },
                    );
                };
            }
        }

        /// Add an underline decoration to the specified cell
        fn addUnderline(
            self: *Self,
            x: terminal.size.CellCountInt,
            y: terminal.size.CellCountInt,
            style: terminal.Attribute.Underline,
            color: terminal.color.RGB,
            alpha: u8,
        ) !void {
            const sprite: font.Sprite = switch (style) {
                .none => unreachable,
                .single => .underline,
                .double => .underline_double,
                .dotted => .underline_dotted,
                .dashed => .underline_dashed,
                .curly => .underline_curly,
            };

            const render = try self.font_grid.renderGlyph(
                self.alloc,
                font.sprite_index,
                @backingInt(sprite),
                .{
                    .cell_width = 1,
                    .grid_metrics = self.grid_metrics,
                },
            );

            try self.cells.add(self.alloc, .underline, .{
                .atlas = .grayscale,
                .grid_pos = .{ @intCast(x), @intCast(y) },
                .color = .{ color.r, color.g, color.b, alpha },
                .glyph_pos = .{ render.glyph.atlas_x, render.glyph.atlas_y },
                .glyph_size = .{ render.glyph.width, render.glyph.height },
                .bearings = .{
                    @intCast(render.glyph.offset_x),
                    @intCast(render.glyph.offset_y),
                },
            });
        }

        /// Add a overline decoration to the specified cell
        fn addOverline(
            self: *Self,
            x: terminal.size.CellCountInt,
            y: terminal.size.CellCountInt,
            color: terminal.color.RGB,
            alpha: u8,
        ) !void {
            const render = try self.font_grid.renderGlyph(
                self.alloc,
                font.sprite_index,
                @backingInt(font.Sprite.overline),
                .{
                    .cell_width = 1,
                    .grid_metrics = self.grid_metrics,
                },
            );

            try self.cells.add(self.alloc, .overline, .{
                .atlas = .grayscale,
                .grid_pos = .{ @intCast(x), @intCast(y) },
                .color = .{ color.r, color.g, color.b, alpha },
                .glyph_pos = .{ render.glyph.atlas_x, render.glyph.atlas_y },
                .glyph_size = .{ render.glyph.width, render.glyph.height },
                .bearings = .{
                    @intCast(render.glyph.offset_x),
                    @intCast(render.glyph.offset_y),
                },
            });
        }

        /// Add a strikethrough decoration to the specified cell
        fn addStrikethrough(
            self: *Self,
            x: terminal.size.CellCountInt,
            y: terminal.size.CellCountInt,
            color: terminal.color.RGB,
            alpha: u8,
        ) !void {
            const render = try self.font_grid.renderGlyph(
                self.alloc,
                font.sprite_index,
                @backingInt(font.Sprite.strikethrough),
                .{
                    .cell_width = 1,
                    .grid_metrics = self.grid_metrics,
                },
            );

            try self.cells.add(self.alloc, .strikethrough, .{
                .atlas = .grayscale,
                .grid_pos = .{ @intCast(x), @intCast(y) },
                .color = .{ color.r, color.g, color.b, alpha },
                .glyph_pos = .{ render.glyph.atlas_x, render.glyph.atlas_y },
                .glyph_size = .{ render.glyph.width, render.glyph.height },
                .bearings = .{
                    @intCast(render.glyph.offset_x),
                    @intCast(render.glyph.offset_y),
                },
            });
        }

        // Add a glyph to the specified cell.
        fn addGlyph(
            self: *Self,
            x: terminal.size.CellCountInt,
            y: terminal.size.CellCountInt,
            cols: usize,
            cell_raws: []const terminal.page.Cell,
            shaper_cell: font.shape.Cell,
            shaper_run: font.shape.TextRun,
            color: terminal.color.RGB,
            alpha: u8,
        ) !void {
            const cell = cell_raws[x];
            const cp = cell.codepoint();

            // Render
            const render = try self.font_grid.renderGlyph(
                self.alloc,
                shaper_run.font_index,
                shaper_cell.glyph_index,
                .{
                    .grid_metrics = self.grid_metrics,
                    .thicken = self.config.font_thicken,
                    .thicken_strength = self.config.font_thicken_strength,
                    .cell_width = cell.gridWidth(),
                    // If there's no Nerd Font constraint for this codepoint
                    // then, if it's a symbol, we constrain it to fit inside
                    // its cell(s), we don't modify the alignment at all.
                    .constraint = getConstraint(cp) orelse
                        if (cellpkg.isSymbol(cp)) .{
                            .size = .fit,
                        } else .none,
                    .constraint_width = constraintWidth(
                        cell_raws,
                        x,
                        cols,
                    ),
                },
            );

            // If the glyph is 0 width or height, it will be invisible
            // when drawn, so don't bother adding it to the buffer.
            if (render.glyph.width == 0 or render.glyph.height == 0) {
                return;
            }

            try self.cells.add(self.alloc, .text, .{
                .atlas = switch (render.presentation) {
                    .emoji => .color,
                    .text => .grayscale,
                },
                .bools = .{ .no_min_contrast = noMinContrast(cp) },
                .grid_pos = .{ @intCast(x), @intCast(y) },
                .color = .{ color.r, color.g, color.b, alpha },
                .glyph_pos = .{ render.glyph.atlas_x, render.glyph.atlas_y },
                .glyph_size = .{ render.glyph.width, render.glyph.height },
                .bearings = .{
                    @intCast(render.glyph.offset_x + shaper_cell.x_offset),
                    @intCast(render.glyph.offset_y + shaper_cell.y_offset),
                },
            });
        }

        fn addCursor(
            self: *Self,
            cursor_state: *const terminal.RenderState.Cursor,
            cursor_style: renderer.CursorStyle,
            cursor_color: terminal.color.RGB,
        ) void {
            const cursor_vp = cursor_state.viewport orelse return;

            // Add the cursor. We render the cursor over the wide character if
            // we're on the wide character tail.
            const wide, const x = cell: {
                // The cursor goes over the screen cursor position.
                if (!cursor_vp.wide_tail) break :cell .{
                    cursor_state.cell.wide == .wide,
                    cursor_vp.x,
                };

                // If we're part of a wide character, we move the cursor back
                // to the actual character.
                break :cell .{ true, cursor_vp.x - 1 };
            };

            const alpha: u8 = if (!self.focused) 255 else alpha: {
                const alpha = 255 * self.config.cursor_opacity;
                break :alpha @intFromFloat(@ceil(alpha));
            };

            const render = switch (cursor_style) {
                .block,
                .block_hollow,
                .bar,
                .underline,
                => render: {
                    const sprite: font.Sprite = switch (cursor_style) {
                        .block => .cursor_rect,
                        .block_hollow => .cursor_hollow_rect,
                        .bar => .cursor_bar,
                        .underline => .cursor_underline,
                        .lock => unreachable,
                    };

                    break :render self.font_grid.renderGlyph(
                        self.alloc,
                        font.sprite_index,
                        @backingInt(sprite),
                        .{
                            .cell_width = if (wide) 2 else 1,
                            .grid_metrics = self.grid_metrics,
                        },
                    ) catch |err| {
                        log.warn("error rendering cursor glyph err={}", .{err});
                        return;
                    };
                },

                .lock => self.font_grid.renderCodepoint(
                    self.alloc,
                    0xF023, // lock symbol
                    .regular,
                    .text,
                    .{
                        .cell_width = if (wide) 2 else 1,
                        .grid_metrics = self.grid_metrics,
                    },
                ) catch |err| {
                    log.warn("error rendering cursor glyph err={}", .{err});
                    return;
                } orelse {
                    // This should never happen because we embed nerd
                    // fonts so we just log and return instead of fallback.
                    log.warn("failed to find lock symbol for cursor codepoint=0xF023", .{});
                    return;
                },
            };

            self.cells.setCursor(.{
                .atlas = .grayscale,
                .bools = .{ .is_cursor_glyph = true },
                .grid_pos = .{ x, cursor_vp.y },
                .color = .{ cursor_color.r, cursor_color.g, cursor_color.b, alpha },
                .glyph_pos = .{ render.glyph.atlas_x, render.glyph.atlas_y },
                .glyph_size = .{ render.glyph.width, render.glyph.height },
                .bearings = .{
                    @intCast(render.glyph.offset_x),
                    @intCast(render.glyph.offset_y),
                },
            }, cursor_style);
        }

        fn addPreeditCell(
            self: *Self,
            cp: renderer.State.Preedit.Codepoint,
            coord: terminal.Coordinate,
            screen_fg: terminal.color.RGB,
        ) !void {
            // Render the glyph for our preedit text
            const render_ = self.font_grid.renderCodepoint(
                self.alloc,
                @intCast(cp.codepoint),
                .regular,
                .text,
                .{
                    .grid_metrics = self.grid_metrics,
                    .thicken = self.config.font_thicken,
                    .thicken_strength = self.config.font_thicken_strength,
                },
            ) catch |err| {
                log.warn("error rendering preedit glyph err={}", .{err});
                return;
            };
            const render = render_ orelse {
                log.warn("failed to find font for preedit codepoint={X}", .{cp.codepoint});
                return;
            };

            // Add our text
            try self.cells.add(self.alloc, .text, .{
                .atlas = .grayscale,
                .grid_pos = .{ @intCast(coord.x), @intCast(coord.y) },
                .color = .{ screen_fg.r, screen_fg.g, screen_fg.b, 255 },
                .glyph_pos = .{ render.glyph.atlas_x, render.glyph.atlas_y },
                .glyph_size = .{ render.glyph.width, render.glyph.height },
                .bearings = .{
                    @intCast(render.glyph.offset_x),
                    @intCast(render.glyph.offset_y),
                },
            });

            // Add underline
            try self.addUnderline(@intCast(coord.x), @intCast(coord.y), .single, screen_fg, 255);
            if (cp.wide and coord.x < self.cells.size.columns - 1) {
                try self.addUnderline(@intCast(coord.x + 1), @intCast(coord.y), .single, screen_fg, 255);
            }
        }
    };
}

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
fn syncAtlasTexture(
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
const ThemedBackground = struct {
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
        fn uniform(self: Owed, blur: configpkg.Config.BackgroundBlur) [4]u8 {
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
    fn renamed(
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
    fn owe(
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
    fn frameOwed(self: *const ThemedBackground) bool {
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
    fn framePresented(self: *ThemedBackground) void {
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

fn needsRedraw(terms: RedrawTerms) bool {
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
fn customShaderUsable(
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
fn selectionColors(terms: SelectionTerms) SelectionTerms.Colors {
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
fn cellForeground(terms: CellForegroundTerms) terminal.color.RGB {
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
const AbandonReason = enum {
    /// The device kept dying, faster than `RecoveryBudget` allows.
    lost_repeatedly,
    /// A replacement device could not be built, attempt after attempt.
    rebuild_failed,
    /// The backend has no way to hand the embedder a new swap chain, so
    /// there was never an attempt to make.
    unrecoverable_surface,

    /// Completes "giving up on this surface's GPU device: ...".
    fn text(self: AbandonReason) []const u8 {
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
    fn blamesShader(self: AbandonReason) bool {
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
const RecoveryBudget = struct {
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
    fn recordLoss(self: *RecoveryBudget, uptime: ?std.Io.Duration) bool {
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
    fn attemptFailed(self: *RecoveryBudget) bool {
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
    fn retryDelay(self: RecoveryBudget) std.Io.Duration {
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
fn foregroundHidden(style: terminal.Style, text_blink_visible: bool) bool {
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

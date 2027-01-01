//! OSC (Operating System Command) related functions and types.
//!
//! OSC is another set of control sequences for terminal programs that start with
//! "ESC ]". Unlike CSI or standard ESC sequences, they may contain strings
//! and other irregular formatting so a dedicated parser is created to handle it.
const osc = @This();

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("terminal_options");
const mem = std.mem;
const assert = @import("../quirks.zig").inlineAssert;
const Allocator = mem.Allocator;
const lib = @import("lib.zig");
const LibEnum = lib.Enum;
const kitty_color = @import("kitty/color.zig");
const parsers = @import("osc/parsers.zig");
const encoding = @import("osc/encoding.zig");

pub const color = parsers.color;
pub const semantic_prompt = parsers.semantic_prompt;
pub const program_status = parsers.program_status;
pub const program_resume = parsers.program_resume;
pub const hierarchical_context = parsers.hierarchical_context;

/// A query whose answer is a fact about the app rather than the terminal
/// state. It names which fact was asked for; the surface answers it.
///
/// A struct with a `kind`, not a bare enum: a bare payload on `Command`
/// is a struct or union, and the inspector encodes one by walking its
/// fields.
///
/// The reply ends the way the request did, like every other reply in
/// this terminal (see `Terminator`), so the request's last byte rides
/// along: a program that ends with BEL may be reading for BEL.
pub const AppReport = struct {
    kind: Kind,
    terminator: Terminator = .st,

    pub const Kind = enum {
        /// OSC 776: cell size in pixels, and the font ascent.
        cell_size,
        /// OSC 7770: font size in points.
        font_size,
        /// OSC 702: application name and version.
        version,

        pub const C = LibEnum(.c, &.{ "cell_size", "font_size", "version" });

        pub fn cval(self: Kind) Kind.C {
            return @fromBackingInt(@intCast(@backingInt(self)));
        }
    };

    /// The same payload across the C ABI. The stream action that carries
    /// this is an `extern union` under the C target, which can hold only
    /// extern-compatible types; a payload with slices could not be one,
    /// so it names a `C` that can. Naming one is a choice, not a rule:
    /// the layout helper lays a payload out as its own type when it has
    /// none, which is what a payload of plain integers needs.
    pub const C = extern struct {
        kind: Kind.C,
        terminator: Terminator.C,
    };

    pub fn cval(self: AppReport) C {
        return .{ .kind = self.kind.cval(), .terminator = self.terminator.cval() };
    }
};

/// OSC 701: rxvt-unicode's locale query. The parser only records that it
/// was asked; the surface answers with the locale it runs under.
pub const Locale = struct {
    terminator: Terminator = .st,

    /// The same payload across the C ABI. The stream action that carries
    /// this is an `extern union` under the C target, which can hold only
    /// extern-compatible types.
    pub const C = extern struct {
        terminator: Terminator.C,
    };

    pub fn cval(self: Locale) C {
        return .{ .terminator = self.terminator.cval() };
    }
};

/// OSC 7777: mintty's font and window size query. The number is also
/// this build's private prompt report, so only the body `?` reaches this
/// command; the surface answers with the font size.
pub const FontWindowSize = struct {
    terminator: Terminator = .st,

    /// The same payload across the C ABI; see `Locale.C`.
    pub const C = extern struct {
        terminator: Terminator.C,
    };

    pub fn cval(self: FontWindowSize) C {
        return .{ .terminator = self.terminator.cval() };
    }
};

/// An OSC 1337 Capabilities query, with the terminator the request used.
///
/// The reply ends the way the request did: a program that ends with ST
/// may be reading for ST and never consume a BEL. That is already this
/// terminal's rule for the colour queries and OSC 99 (see `Terminator`),
/// and the request's last byte is the only place it can be learned from.
pub const Iterm2ReportCapabilities = struct {
    terminator: Terminator = .st,

    /// Across the C ABI. The stream action that carries this is an
    /// `extern union` under the C target, which can hold only
    /// extern-compatible types, so the payload names a `C` that can be.
    pub const C = extern struct {
        terminator: Terminator.C,
    };

    pub fn cval(self: Iterm2ReportCapabilities) C {
        return .{ .terminator = self.terminator.cval() };
    }
};

/// The parser that recognises these queries and the encoder that writes
/// their replies. Pub for the surface, which encodes the reply.
pub const app_report = parsers.app_report;
pub const locale = parsers.locale;
pub const font_window = parsers.font_window;

const log = std.log.scoped(.osc);

pub const Command = union(Key) {
    /// This generally shouldn't ever be set except as an initial zero value.
    /// Ignore it.
    invalid,

    /// Set the window title of the terminal
    ///
    /// If title mode 0 is set text is expect to be hex encoded (i.e. utf-8
    /// with each code unit further encoded with two hex digits).
    ///
    /// If title mode 2 is set or the terminal is setup for unconditional
    /// utf-8 titles text is interpreted as utf-8. Else text is interpreted
    /// as latin1.
    change_window_title: [:0]const u8,

    /// Set the icon of the terminal window. The name of the icon is not
    /// well defined, so this is currently ignored by Ghostty at the time
    /// of writing this. We just parse it so that we don't get parse errors
    /// in the log.
    change_window_icon: [:0]const u8,

    /// Semantic prompt command: https://gitlab.freedesktop.org/Per_Bothner/specifications/blob/master/proposals/semantic-prompts.md
    semantic_prompt: SemanticPrompt,

    /// Set or get clipboard contents. If data is "?", then the current
    /// clipboard contents are sent to the pty. Otherwise, the contents
    /// are set on the clipboard.
    clipboard_contents: struct {
        kind: u8,
        data: [:0]const u8,
        terminator: Terminator = .st,
    },

    /// OSC 7. Reports the current working directory of the shell. This is
    /// a moderately flawed escape sequence but one that many major terminals
    /// support so we also support it. To understand the flaws, read through
    /// this terminal-wg issue: https://gitlab.freedesktop.org/terminal-wg/specifications/-/issues/20
    report_pwd: struct {
        /// The reported pwd value. This is not checked for validity. It should
        /// be a file URL but it is up to the caller to utilize this value.
        value: [:0]const u8,
    },

    /// OSC 22. Set the mouse shape. There doesn't seem to be a standard
    /// naming scheme for cursors but it looks like terminals such as Foot
    /// are moving towards using the W3C CSS cursor names. For OSC parsing,
    /// we just parse whatever string is given.
    mouse_shape: struct {
        value: [:0]const u8,
    },

    /// OSC color operations to set, reset, or report color settings. Some OSCs
    /// allow multiple operations to be specified in a single OSC so we need a
    /// list-like datastructure to manage them. We use std.SegmentedList because
    /// it minimizes the number of allocations and copies because a large
    /// majority of the time there will be only one operation per OSC.
    ///
    /// Currently, these OSCs are handled by `color_operation`:
    ///
    /// 4, 5, 10-19, 104, 105, 110-119
    color_operation: struct {
        op: color.Operation,
        requests: color.List = .{},
        terminator: Terminator = .st,
    },

    /// Kitty color protocol, OSC 21
    /// https://sw.kovidgoyal.net/kitty/color-stack/#id1
    kitty_color_protocol: kitty_color.OSC,

    /// Show a desktop notification (OSC 9 or OSC 777)
    show_desktop_notification: struct {
        title: [:0]const u8,
        body: [:0]const u8,
    },

    /// Start a hyperlink (OSC 8)
    hyperlink_start: struct {
        id: ?[:0]const u8 = null,
        uri: [:0]const u8,
    },

    /// End a hyperlink (OSC 8)
    hyperlink_end: void,

    /// ConEmu sleep (OSC 9;1)
    conemu_sleep: struct {
        duration_ms: u16,
    },

    /// ConEmu show GUI message box (OSC 9;2)
    conemu_show_message_box: [:0]const u8,

    /// ConEmu change tab title (OSC 9;3)
    conemu_change_tab_title: union(enum) {
        reset,
        value: [:0]const u8,
    },

    /// ConEmu progress report (OSC 9;4)
    conemu_progress_report: ProgressReport,

    /// ConEmu wait input (OSC 9;5)
    conemu_wait_input,

    /// ConEmu GUI macro (OSC 9;6)
    conemu_guimacro: [:0]const u8,

    /// ConEmu run process (OSC 9;7)
    conemu_run_process: [:0]const u8,

    /// ConEmu output environment variable (OSC 9;8)
    conemu_output_environment_variable: [:0]const u8,

    /// ConEmu XTerm keyboard and output emulation (OSC 9;10)
    /// https://conemu.github.io/en/TerminalModes.html
    conemu_xterm_emulation: struct {
        /// null => do not change
        /// false => turn off
        /// true => turn on
        keyboard: ?bool,
        /// null => do not change
        /// false => turn off
        /// true => turn on
        output: ?bool,
    },

    /// ConEmu comment (OSC 9;11)
    conemu_comment: [:0]const u8,

    /// Kitty text sizing protocol (OSC 66)
    kitty_text_sizing: parsers.kitty_text_sizing.OSC,

    kitty_clipboard_protocol: KittyClipboardProtocol,

    /// Kitty drag and drop protocol (OSC 72)
    kitty_dnd_protocol: KittyDndProtocol,

    /// OSC 3008. Hierarchical context signalling (UAPI spec).
    /// https://uapi-group.org/specifications/specs/osc_context/
    hierarchical_context: parsers.hierarchical_context.Command,

    /// Kitty desktop notifications (OSC 99)
    kitty_desktop_notification: KittyDesktopNotification,

    /// iTerm2 OSC 1337 File= inline image transmission.
    /// https://iterm2.com/documentation-images.html
    iterm2_image_transmit: Iterm2ImageTransmit,

    /// iTerm2 OSC 1337 multipart inline image transmission. The wire
    /// format is a sequence of three OSC kinds (MultipartFile, FilePart
    /// repeated, FileEnd); the parser emits one event per OSC and the
    /// consumer (a multipart assembler in the stream handler) stitches
    /// them. iTerm2 has no session identifier, so transfers are
    /// strictly serialized.
    iterm2_multipart_image: Iterm2MultipartEvent,

    /// iTerm2 OSC 1337 ReportCellSize query. The terminal replies with
    /// `OSC 1337;ReportCellSize=H;W;scale ST` where H and W are cell
    /// pixel height and width. iTerm2's bare-key query carries no
    /// payload; the parser rejects any `=value` form because it would
    /// collide with the response wire format.
    iterm2_report_cell_size,

    /// OSC 7777. One structured, versioned report of the shell's state, sent
    /// once per prompt. The pointer is into the parser's buffer, like every
    /// other payload here, so it is only valid until the next call into the
    /// parser. It is a pointer rather than the record itself because the
    /// record is wider than this union's size budget.
    prompt_report: *const parsers.prompt_report.Report,

    /// An OSC sequence whose number this parser does not implement. Only
    /// produced when `Parser.unknown_max_bytes` is nonzero.
    unknown: Unknown,

    /// Program status protocol (OSC 7501). A program reports what it is
    /// doing, such as working or waiting on the user, or asks whether the
    /// terminal supports the protocol. See `ProgramStatus`.
    program_status: ProgramStatus,

    /// iTerm2 OSC 1337 Capabilities query. Bare key, no payload; the
    /// terminal replies with `OSC 1337;Capabilities=<list>`. The reply
    /// ends the way the request did, so the request's terminator rides
    /// along.
    ///
    /// New payloads go last. A tag's number across the C ABI is its
    /// index in the `Key` list below, and `union(Key)` requires this
    /// union's fields in the list's order: Zig refuses a union whose
    /// field order differs from its tag enum's, at compile time. So the
    /// two cannot drift apart. What nothing else guards is the list
    /// itself: a key added anywhere but its end renumbers every key
    /// after it, and the pin below turns that into a compile error on
    /// every target rather than a silently shifted ABI.
    iterm2_report_capabilities: Iterm2ReportCapabilities,

    /// A query whose answer is a fact about the app, not the terminal
    /// state: cell metrics, font size, or the app version. The parser
    /// only names which one was asked for; the surface answers it.
    app_report: AppReport,

    /// rxvt-unicode's locale query (OSC 701). The surface answers it.
    locale: Locale,

    /// mintty's font and window size query (OSC 7777). The surface
    /// answers it.
    font_window_size: FontWindowSize,

    /// kitty's colour stack push (OSC 30001). No payload: the sequence itself
    /// saves the current dynamic colours and the whole ANSI table.
    kitty_color_stack_push: void,

    /// kitty's colour stack pop (OSC 30101). No payload: restores the most
    /// recently pushed colours. The same stack XTPUSHCOLORS uses.
    kitty_color_stack_pop: void,

    /// Program resume protocol (OSC 7577). A program reports the command
    /// that brings it back after the terminal restarts. Nothing has
    /// checked the report yet, so use `ProgramResume.verify` to read it.
    program_resume: ProgramResume,

    pub const SemanticPrompt = parsers.semantic_prompt.Command;
    pub const HierarchicalContext = parsers.hierarchical_context.Command;

    /// iTerm2 OSC 1337 File= inline image payload + parsed geometry hints.
    pub const Iterm2ImageTransmit = struct {
        /// Raw base64-encoded image bytes. The consumer is responsible
        /// for decode + format sniff. The slice is not null-terminated;
        /// the multipart assembler produces it from heap concatenation
        /// and the single-shot parser produces it as an interior slice
        /// of its capture buffer.
        payload: []const u8,

        /// Geometry hints parsed from the options block. Defaults
        /// preserve the image's native sizing.
        hints: Iterm2ImageHints = .{},

        /// C ABI representation. The Zig slice is split into a nested
        /// `payload: { ptr, len }` because slices aren't extern-compat.
        ///
        /// LIFETIME: `payload.ptr` is borrowed -- it points into the
        /// parser's capture buffer (single-shot dispatch) or the
        /// multipart assembler's heap concatenation. Consumers must
        /// copy before returning from the dispatch callback.
        // Sync with: ghostty_osc_iterm2_image_transmit_s
        pub const C = extern struct {
            payload: extern struct {
                ptr: [*]const u8,
                len: usize,
            },
            hints: Iterm2ImageHints,
        };

        pub fn cval(self: Iterm2ImageTransmit) C {
            return .{
                .payload = .{ .ptr = self.payload.ptr, .len = self.payload.len },
                .hints = self.hints,
            };
        }
    };

    /// Subset of iTerm2 File= options that can be expressed in the
    /// Kitty graphics Display struct. Unsupported iTerm2 forms
    /// (pixel and percent sizing) are dropped by the parser with a
    /// log.warn.
    ///
    /// Declared `extern struct` so it can be embedded in the C ABI
    /// CValue union directly: every field (u32, u32, bool) is
    /// extern-compatible, but a plain Zig struct doesn't carry a
    /// layout guarantee that the extern union requires.
    pub const Iterm2ImageHints = extern struct {
        /// Display width in terminal cells. 0 = no preference; the
        /// renderer falls back to the image's native sizing.
        columns: u32 = 0,

        /// Display height in terminal cells. 0 = no preference.
        rows: u32 = 0,

        /// Whether to preserve the image's aspect ratio. iTerm2's
        /// default is true. False is only meaningfully honored when
        /// both columns and rows are non-zero, because Kitty stretches
        /// only when both display dimensions are supplied.
        preserve_aspect_ratio: bool = true,
    };

    /// One step of an iTerm2 multipart File= transfer.
    pub const Iterm2MultipartEvent = union(enum) {
        /// `OSC 1337;MultipartFile=options` started a new transfer.
        /// The hints are parsed from the options block. inline=1 is
        /// required at this layer; the parser rejects MultipartFile
        /// without it as .invalid rather than emitting this event.
        start: Iterm2ImageHints,

        /// `OSC 1337;FilePart=BASE64_CHUNK` continued the active
        /// transfer with one more base64 chunk. The slice points into
        /// the parser's capture buffer; the assembler must copy it
        /// before the next OSC resets the buffer.
        chunk: []const u8,

        /// `OSC 1337;FileEnd` terminated the active transfer. The
        /// assembler decodes + dispatches the accumulated payload.
        end,

        // Sync with: ghostty_osc_iterm2_multipart_event_tag_e
        pub const Tag = enum(c_int) {
            start,
            chunk,
            end,
        };

        /// C ABI representation. Mirrors the apprt/action.zig
        /// `KeyTable` pattern: a `Tag` discriminant alongside an
        /// `extern union` of the variants' payloads, both wrapped in
        /// an outer `extern struct { tag, value }`.
        ///
        /// LIFETIME: `chunk.ptr` is borrowed from the parser's
        /// capture buffer. Consumers must copy before the next OSC
        /// dispatches.
        // Sync with: ghostty_osc_iterm2_multipart_event_u
        pub const CValue = extern union {
            start: Iterm2ImageHints,
            chunk: extern struct {
                ptr: [*]const u8,
                len: usize,
            },
        };

        // Sync with: ghostty_osc_iterm2_multipart_event_s
        pub const C = extern struct {
            tag: Tag,
            value: CValue,
        };

        pub fn cval(self: Iterm2MultipartEvent) C {
            return switch (self) {
                .start => |h| .{ .tag = .start, .value = .{ .start = h } },
                .chunk => |s| .{
                    .tag = .chunk,
                    .value = .{ .chunk = .{ .ptr = s.ptr, .len = s.len } },
                },
                .end => .{ .tag = .end, .value = undefined },
            };
        }
    };

    pub const KittyClipboardProtocol = parsers.kitty_clipboard_protocol.OSC;

    pub const KittyDndProtocol = parsers.kitty_dnd_protocol.OSC;

    pub const KittyDesktopNotification = parsers.kitty_desktop_notification.OSC;

    pub const ProgramStatus = parsers.program_status.Command;

    pub const ProgramResume = parsers.program_resume.Command;

    // NOTE: `GhosttyOscCommandType` in include/ghostty/vt/osc.h is this
    // list and has to be updated in lockstep. The parity tests in
    // src/terminal/c/terminal.zig (expectHeaderEnum) check both directions
    // at test time, for this enum and for GhosttyOscCommandData.
    pub const Key = LibEnum(
        lib.target,
        // NOTE: Order matters, see LibEnum documentation.
        &.{
            "invalid",
            "change_window_title",
            "change_window_icon",
            "semantic_prompt",
            "clipboard_contents",
            "report_pwd",
            "mouse_shape",
            "color_operation",
            "kitty_color_protocol",
            "show_desktop_notification",
            "hyperlink_start",
            "hyperlink_end",
            "conemu_sleep",
            "conemu_show_message_box",
            "conemu_change_tab_title",
            "conemu_progress_report",
            "conemu_wait_input",
            "conemu_guimacro",
            "conemu_run_process",
            "conemu_output_environment_variable",
            "conemu_xterm_emulation",
            "conemu_comment",
            "kitty_text_sizing",
            "kitty_clipboard_protocol",
            "kitty_dnd_protocol",
            "hierarchical_context",
            "kitty_desktop_notification",
            "iterm2_image_transmit",
            "iterm2_multipart_image",
            "iterm2_report_cell_size",
            "prompt_report",
            "unknown",
            "program_status",
            "iterm2_report_capabilities",
            "app_report",
            "locale",
            "font_window_size",
            "kitty_color_stack_push",
            "kitty_color_stack_pop",
            "program_resume",
        },
    );

    // The ABI's own record: `program_status` is the last key the header
    // numbered before the Capabilities and app-report queries were
    // added, and `include/ghostty/vt/osc.h` gives it 32. A key inserted
    // anywhere above it in the list shifts every number after it, and
    // the header parity test catches that only from the build root, in
    // the C test binary. This fails every build of every target first.
    comptime {
        assert(@backingInt(Key.program_status) == 32);
        assert(@backingInt(Key.iterm2_report_capabilities) == 33);
        assert(@backingInt(Key.app_report) == 34);
        assert(@backingInt(Key.locale) == 35);
        assert(@backingInt(Key.font_window_size) == 36);
        assert(@backingInt(Key.kitty_color_stack_push) == 37);
        assert(@backingInt(Key.kitty_color_stack_pop) == 38);
        assert(@backingInt(Key.program_resume) == 39);
    }

    /// An OSC sequence whose number this parser does not implement. For
    /// the sequence `ESC ] 7400;status=busy BEL`, `content` is
    /// "7400;status=busy" and `terminator` is `.bel`.
    pub const Unknown = struct {
        /// Every byte fed to the parser for this sequence, including the
        /// number at the start. Owned by the parser and only valid until
        /// the next parser call.
        ///
        /// When the bytes come from the VT stream, this never contains
        /// control characters (bytes below 0x20). Those end the sequence,
        /// cancel it, or are dropped before they reach the OSC parser.
        content: []const u8,

        /// True if the sequence was longer than `Parser.unknown_max_bytes`,
        /// or memory ran out while reading it. In that case `content`
        /// holds only the beginning of the sequence.
        truncated: bool,

        /// How the program ended the sequence. If you send a reply, end it
        /// the same way.
        terminator: Terminator,

        pub const C = extern struct {
            truncated: bool,
            content: lib.String,
            terminator: Terminator.C,
        };

        pub fn cval(self: Unknown) Unknown.C {
            return .{
                .truncated = self.truncated,
                .content = .init(self.content),
                .terminator = self.terminator.cval(),
            };
        }
    };

    pub const ProgressReport = struct {
        const state_keys = &.{
            "remove",
            "set",
            "error",
            "indeterminate",
            "pause",
        };

        pub const State = LibEnum(lib.target, state_keys);

        state: State,
        progress: ?u8 = null,

        // sync with ghostty_action_progress_report_s
        pub const C = extern struct {
            state: c_int,
            progress: i8,
        };

        pub fn cval(self: ProgressReport) C {
            return .{
                .state = @backingInt(self.state),
                .progress = if (self.progress) |progress| @intCast(std.math.clamp(
                    progress,
                    0,
                    100,
                )) else -1,
            };
        }

        test "ghostty.h Command.ProgressReport.State" {
            if (comptime build_options.artifact == .lib) return error.SkipZigTest;
            const CState = LibEnum(.c, state_keys);
            try lib.checkGhosttyHEnum(CState, "GHOSTTY_PROGRESS_STATE_");
        }
    };

    comptime {
        assert(@sizeOf(Command) == switch (@sizeOf(usize)) {
            4 => 44,
            8 => 64,
            else => unreachable,
        });
    }
};

/// The terminator used to end an OSC command. For OSC commands that demand
/// a response, we try to match the terminator used in the request since that
/// is most likely to be accepted by the calling program.
pub const Terminator = enum {
    /// The preferred string terminator is ESC followed by \
    st,

    /// Some applications and terminals use BELL (0x07) as the string terminator.
    bel,

    pub const C = LibEnum(.c, &.{ "st", "bel" });

    /// Initialize the terminator based on the last byte seen. If the
    /// last byte is a BEL then we use BEL, otherwise we just assume ST.
    pub fn init(ch: ?u8) Terminator {
        return switch (ch orelse return .st) {
            0x07 => .bel,
            else => .st,
        };
    }

    /// The terminator as a string. This is static memory so it doesn't
    /// need to be freed.
    pub fn string(self: Terminator) []const u8 {
        return switch (self) {
            .st => "\x1b\\",
            .bel => "\x07",
        };
    }

    pub fn cval(self: Terminator) C {
        return switch (self) {
            .st => .st,
            .bel => .bel,
        };
    }

    pub fn format(
        self: Terminator,
        comptime _: []const u8,
        _: std.fmt.FormatOptions,
        writer: *std.Io.Writer,
    ) !void {
        try writer.writeAll(self.string());
    }
};

pub const Parser = struct {
    /// Maximum size of a "normal" OSC.
    pub const MAX_BUF = 2048;

    /// Maximum size of an OSC that requires dynamically allocated storage.
    /// OSC input is untrusted, so these captures must have a finite bound.
    pub const MAX_ALLOCATING_BUF = 8 * 1024 * 1024;

    /// Optional allocator used to accept data longer than MAX_BUF.
    /// This only applies to some commands (e.g. OSC 52) that can
    /// reasonably exceed MAX_BUF.
    alloc: ?Allocator,

    /// Maximum number of bytes retained by an allocating capture.
    /// This is configurable primarily so callers and tests can choose a
    /// smaller policy than the default.
    max_allocating_bytes: usize,

    /// The most bytes to keep from each OSC sequence whose number this
    /// parser does not implement.
    ///
    /// Zero, the default, discards these sequences. The parser stops
    /// reading one as soon as it sees a number it doesn't know, and `end`
    /// returns null. Any other value makes `end` return `Command.unknown`
    /// with the sequence's bytes, so you can implement the sequence
    /// yourself:
    ///
    /// ```zig
    /// var p: Parser = .init(alloc);
    /// defer p.deinit();
    /// p.unknown_max_bytes = 1024;
    ///
    /// p.nextSlice("7400;status=busy");
    /// const cmd = p.end(0x07).?; // .unknown, content "7400;status=busy"
    /// ```
    ///
    /// A sequence longer than the limit is still returned, with the
    /// first bytes up to the limit and `truncated` set to true.
    ///
    /// Limits up to `MAX_BUF` use a buffer inside the parser and never
    /// allocate. Larger limits allocate for each unknown sequence. Without
    /// an allocator, a larger limit behaves like `MAX_BUF`. If memory runs
    /// out partway through a sequence, it is returned truncated.
    ///
    /// Sequences with a number the parser does implement are not affected,
    /// even when their contents are malformed.
    unknown_max_bytes: usize,

    /// Current state of the parser.
    state: State,

    /// Buffer for temporary storage of OSC data
    buffer: [MAX_BUF]u8,

    /// Capture state. If this is set then we're actively capturing the
    /// bytes coming into the parser.
    capture: ?Capture,

    /// The command that is the result of parsing.
    command: Command,

    pub const State = enum {
        start,
        invalid,

        /// Collecting the bytes of a sequence whose number is not
        /// implemented, to return as `Command.unknown`. Only entered when
        /// `unknown_max_bytes` is nonzero.
        unknown,

        /// Like `unknown`, but the byte limit has been reached. Later bytes
        /// are dropped and the command is returned with `truncated` set.
        unknown_truncated,

        // OSC command prefixes. Not all of these are valid OSCs, but may be
        // needed to "bridge" to a valid OSC (e.g. to support OSC 777 we need to
        // have a state "77" even though there is no OSC 77).
        //
        // The name of each prefix state must be exactly the bytes consumed
        // to reach it. `beginUnknown` relies on this to recover the prefix.
        @"0",
        @"1",
        @"2",
        @"3",
        @"4",
        @"5",
        @"6",
        @"7",
        @"8",
        @"9",
        @"90",
        @"900",
        @"9001",
        @"30",
        @"300",
        @"3008",
        @"10",
        @"11",
        @"12",
        @"13",
        @"14",
        @"15",
        @"16",
        @"17",
        @"18",
        @"19",
        @"21",
        @"22",
        @"52",
        @"55",
        @"66",
        @"72",
        @"75",
        @"750",
        @"7501",
        @"757",
        @"7577",
        @"77",
        @"70",
        @"701",
        @"702",
        @"776",
        @"7770",
        @"99",
        @"104",
        @"105",
        @"110",
        @"111",
        @"112",
        @"113",
        @"114",
        @"115",
        @"116",
        @"117",
        @"118",
        @"119",
        @"133",
        @"552",
        @"777",
        @"1337",
        @"7777",
        @"5522",
        @"3000",
        @"30001",
        @"301",
        @"3010",
        @"30101",
    };

    pub fn init(alloc: ?Allocator) Parser {
        var result: Parser = .{
            .alloc = alloc,
            .max_allocating_bytes = MAX_ALLOCATING_BUF,
            .unknown_max_bytes = 0,
            .state = .start,
            .capture = null,
            .command = .invalid,

            // Keeping all our undefined values together so we can
            // visually easily duplicate them in the Valgrind check below.
            .buffer = undefined,
        };
        if (std.valgrind.runningOnValgrind() > 0) {
            // Initialize our undefined fields so Valgrind can catch it.
            // https://github.com/ziglang/zig/issues/19148
            result.buffer = undefined;
        }

        return result;
    }

    /// This must be called to clean up any allocated memory.
    pub fn deinit(self: *Parser) void {
        self.reset();
    }

    /// Reset the parser state.
    pub fn reset(self: *Parser) void {
        // If we're capturing, then stop it.
        if (self.capture) |*cap| cap.deinit();

        // Handle any cleanup that individual OSCs require.
        switch (self.command) {
            .kitty_color_protocol => |*v| kitty_color_protocol: {
                v.deinit(self.alloc orelse break :kitty_color_protocol);
            },
            .color_operation => |*v| color_operation: {
                v.requests.deinit(self.alloc orelse break :color_operation);
            },
            .change_window_icon,
            .change_window_title,
            .clipboard_contents,
            .conemu_change_tab_title,
            .conemu_comment,
            .conemu_guimacro,
            .conemu_output_environment_variable,
            .conemu_progress_report,
            .conemu_run_process,
            .conemu_show_message_box,
            .conemu_sleep,
            .conemu_wait_input,
            .conemu_xterm_emulation,
            .hyperlink_end,
            .hyperlink_start,
            .invalid,
            .mouse_shape,
            .report_pwd,
            .semantic_prompt,
            .show_desktop_notification,
            .kitty_text_sizing,
            .kitty_clipboard_protocol,
            .kitty_dnd_protocol,
            .kitty_desktop_notification,
            .hierarchical_context,
            .iterm2_image_transmit,
            .iterm2_multipart_image,
            .iterm2_report_cell_size,
            .iterm2_report_capabilities,
            .app_report,
            .locale,
            .kitty_color_stack_push,
            .kitty_color_stack_pop,
            .font_window_size,
            .prompt_report,
            .unknown,
            .program_status,
            .program_resume,
            => {},
        }

        self.state = .start;
        self.capture = null;
        self.command = .invalid;

        if (std.valgrind.runningOnValgrind() > 0) {
            // Initialize our undefined fields so Valgrind can catch it.
            // https://github.com/ziglang/zig/issues/19148
            self.buffer = undefined;
        }
    }

    /// Make sure that we have an allocator. If we don't, set the state to
    /// invalid so that any additional OSC data is discarded.
    inline fn ensureAllocator(self: *Parser) bool {
        if (self.alloc != null) return true;
        log.warn("An allocator is required to process OSC {t} but none was provided.", .{self.state});
        self.state = .invalid;
        return false;
    }

    const Capture = struct {
        /// Where captured bytes go. This points into `backing`, so promotion
        /// moves it: anything holding a copy across a `writeByte` is left
        /// pointing at an abandoned union member, which is a type confusion
        /// rather than a truncation. Parsers that write the trailing NUL
        /// through this pointer directly are all on `.fixed` captures, which
        /// never promote. Go through `writeByte` if that ever stops being true.
        writer: *std.Io.Writer,
        backing: Backing,
        max_bytes: usize,

        /// Allocator used to move the capture off the parser's inline
        /// buffer once that buffer fills. Null pins the capture to the
        /// inline buffer for its whole life: either it was requested
        /// fixed, or no allocator was available to begin with.
        alloc: ?Allocator,

        const Backing = union(enum) {
            fixed: std.Io.Writer,
            allocating: std.Io.Writer.Allocating,
        };

        const Mode = enum {
            fixed,
            allocating,
        };

        pub inline fn fixed(new: *?Capture, buf: []u8) void {
            new.* = .{
                .backing = .{ .fixed = .fixed(buf) },
                .writer = &new.*.?.backing.fixed,
                .max_bytes = buf.len,
                .alloc = null,
            };
        }

        /// A capture that may grow up to max_bytes, but starts in the
        /// parser's inline buffer and only reaches for the allocator when
        /// that fills. Reserving up front instead would charge every OSC
        /// that can grow the price of the rare one that does: the keys
        /// that dominate this traffic are shell integration ones sent on
        /// every prompt, tens of bytes each.
        pub inline fn allocating(
            new: *?Capture,
            alloc: Allocator,
            buf: []u8,
            max_bytes: usize,
        ) void {
            // Sliced to the budget, not just handed the whole buffer. A
            // budget smaller than the inline buffer would otherwise leave the
            // capture holding more room than it is allowed to keep, and the
            // bound would only be enforced on the way in. Slicing keeps the
            // head start and the bound at once, so a small budget is still
            // honoured without ever reaching the allocator.
            new.* = .{
                .backing = .{ .fixed = .fixed(buf[0..@min(buf.len, max_bytes)]) },
                .writer = &new.*.?.backing.fixed,
                .max_bytes = max_bytes,
                .alloc = alloc,
            };
        }

        /// Move a capture that has filled the parser's inline buffer onto
        /// the heap, copying what it holds so far. Safe against the buffer
        /// it copies from: that memory belongs to the parser, not to the
        /// backing union being overwritten here.
        fn promote(self: *Capture, alloc: Allocator) error{WriteFailed}!void {
            // Overwriting an allocating backing would drop its buffer on the
            // floor without deinit. Unreachable from the one call site, and
            // asserted rather than commented because the cost of it becoming
            // reachable is a silent leak of up to max_bytes.
            assert(self.backing == .fixed);

            const buffered = self.writer.buffered();

            // Callers reject the write before this point once max_bytes is
            // reached, so max_bytes is strictly greater than what we hold and
            // the capacity below always has room for it.
            assert(self.max_bytes > buffered.len);
            const capacity = @min(self.max_bytes, @max(buffered.len *| 2, 1));
            var heap = std.Io.Writer.Allocating.initCapacity(
                alloc,
                capacity,
            ) catch return error.WriteFailed;

            // The memcpy needs the capacity, not max_bytes. Asserting the
            // quantity the copy actually depends on: in ReleaseFast a broken
            // invariant here is an out of bounds write, not a panic.
            assert(heap.writer.buffer.len >= buffered.len);
            @memcpy(heap.writer.buffer[0..buffered.len], buffered);
            heap.writer.end = buffered.len;

            self.backing = .{ .allocating = heap };
            self.writer = &self.backing.allocating.writer;
        }

        /// Append one byte without permitting the backing allocation to grow
        /// beyond max_bytes. Allocating.Writer normally grows super-linearly,
        /// so grow it explicitly to keep the allocation itself bounded too.
        pub inline fn writeByte(self: *Capture, byte: u8) error{WriteFailed}!void {
            if (self.writer.buffered().len >= self.max_bytes) return error.WriteFailed;

            switch (self.backing) {
                .fixed => {
                    const w = &self.backing.fixed;
                    if (w.end >= w.buffer.len) {
                        // The inline buffer is full. A capture that may grow
                        // moves to the heap here. One that may not falls
                        // through to the writer and fails there, which is the
                        // ceiling a fixed capture has always had.
                        if (self.alloc) |alloc| try self.promote(alloc);
                    }
                },

                .allocating => |*w| {
                    if (w.writer.end >= w.writer.buffer.len) {
                        const new_capacity = @min(
                            self.max_bytes,
                            @max(w.writer.buffer.len *| 2, 1),
                        );
                        w.writer.buffer = w.allocator.realloc(
                            w.writer.buffer,
                            new_capacity,
                        ) catch return error.WriteFailed;
                    }
                },
            }

            try self.writer.writeByte(byte);
        }

        /// Append a slice without permitting the backing allocation to
        /// grow beyond max_bytes. This matches the byte-at-a-time
        /// semantics of writeByte: bytes are retained up to exactly
        /// max_bytes and the first byte that doesn't fit fails the
        /// write.
        pub fn writeSlice(
            self: *Capture,
            bytes: []const u8,
        ) error{WriteFailed}!void {
            const avail = self.max_bytes - self.writer.buffered().len;
            const n = @min(bytes.len, avail);

            // A capture that may grow starts in the parser's inline buffer,
            // so the bulk path has to promote exactly where writeByte does.
            // Without this it silently capped every growable capture at the
            // inline buffer and dropped the sequence, while the same input
            // fed byte-at-a-time carried it.
            if (self.backing == .fixed) {
                const w = &self.backing.fixed;
                if (w.end + n > w.buffer.len) {
                    if (self.alloc) |alloc| try self.promote(alloc);
                }
            }

            switch (self.backing) {
                .fixed => {},
                .allocating => |*w| {
                    const needed = w.writer.end + n;
                    if (needed > w.writer.buffer.len) {
                        const new_capacity = @min(
                            self.max_bytes,
                            @max(w.writer.buffer.len *| 2, needed),
                        );
                        w.writer.buffer = w.allocator.realloc(
                            w.writer.buffer,
                            new_capacity,
                        ) catch return error.WriteFailed;
                    }
                },
            }

            try self.writer.writeAll(bytes[0..n]);
            if (n < bytes.len) return error.WriteFailed;
        }

        pub fn deinit(self: *Capture) void {
            switch (self.backing) {
                .fixed => {},
                .allocating => |*w| w.deinit(),
            }
        }

        /// Return the captured trailing data. This is the data from the
        /// point that trailing data capture was requested.
        pub inline fn trailing(self: *Capture) []u8 {
            return self.writer.buffered();
        }
    };

    /// Split the inline buffer for a parser that decodes its capture in
    /// place, returning the front `len` bytes to write the decoded form
    /// into and everything past it as scratch.
    ///
    /// A `.fixed` capture's bytes are the front of `self.buffer`, so a key
    /// whose payload decodes to something shorter than it arrived as -- hex,
    /// base64 -- can rewrite it where it lies and then use the room the
    /// shorter form freed as working memory with exactly the command's
    /// lifetime. No allocator, and nothing to free.
    ///
    /// Only sound for a `.fixed` capture, which never promotes off the
    /// inline buffer. Which mode a key captures in is decided by the state
    /// table above at comptime, so reaching here with an allocating capture
    /// is a bug in this file rather than something a child can provoke.
    pub fn decodeInPlace(self: *Parser, len: usize) struct { []u8, []u8 } {
        assert(self.capture != null);
        assert(self.capture.?.backing == .fixed);
        assert(len <= self.buffer.len);
        return .{ self.buffer[0..len], self.buffer[len..] };
    }

    /// Begin capturing trailing data. All inputs to next from this point
    /// forward will be captured into the `self.capture.writer` buffer.
    /// Both modes start in `self.buffer`; `.allocating` additionally
    /// carries the allocator that lets it outgrow that buffer, while
    /// `.fixed` stops there.
    ///
    /// Get the trailing data using `capture.trailing()`. Do not access
    /// the writer directly.
    inline fn captureTrailing(
        self: *Parser,
        comptime mode: Capture.Mode,
    ) void {
        self.captureTrailingMax(mode, self.max_allocating_bytes);
    }

    /// `captureTrailing` for a key whose own payload limit is below the
    /// parser's general ceiling. The capture is bounded by whichever of
    /// the two budgets is smaller, so a payload the key is going to
    /// reject for its length is never buffered in full first.
    inline fn captureTrailingMax(
        self: *Parser,
        comptime mode: Capture.Mode,
        max_bytes: usize,
    ) void {
        assert(self.capture == null);
        switch (mode) {
            // max_bytes doesn't apply here: the fixed buffer is already the
            // bound (self.buffer's own size), and there is no allocator to
            // enforce a smaller one against.
            .fixed => Capture.fixed(
                &self.capture,
                &self.buffer,
            ),

            .allocating => {
                const alloc = self.alloc orelse {
                    // We don't have an allocator - fall back to a fixed buffer and hope
                    // that it's big enough.
                    self.captureTrailingMax(.fixed, max_bytes);
                    return;
                };

                Capture.allocating(
                    &self.capture,
                    alloc,
                    &self.buffer,
                    @min(self.max_allocating_bytes, max_bytes),
                );
            },
        }
    }

    /// Called when the sequence's number turns out not to be one this
    /// parser implements, either at byte c or at the end of the sequence
    /// (c is null). Supported OSCs never reach this.
    ///
    /// With `unknown_max_bytes` at zero, this marks the sequence invalid,
    /// exactly as the parser did before unknown sequences were supported.
    /// Otherwise it starts collecting the sequence's bytes. The digits read
    /// so far are not stored anywhere, but the current state's name is
    /// exactly those digits (state `.@"13"` after reading "13"). So the
    /// state name is written first, then c, and the collected bytes hold
    /// the whole sequence from its first byte.
    ///
    /// This is deliberately not inline. It is referenced from every
    /// prefix state in `next`, and inlining it there grows the state
    /// machine enough to measurably slow per-byte parsing of supported
    /// OSCs (about 4% in the osc-parser benchmark).
    noinline fn unknownOrInvalid(self: *Parser, c: ?u8) void {
        const max_bytes = self.unknown_max_bytes;
        if (max_bytes == 0) {
            @branchHint(.likely);
            self.state = .invalid;
            return;
        }

        assert(self.capture == null);
        const prefix: []const u8 = switch (self.state) {
            .start => "",
            .invalid, .unknown, .unknown_truncated => unreachable,
            inline else => |s| @tagName(s),
        };
        self.state = .unknown;

        // Limits past the fixed buffer need an allocation. Without an
        // allocator, or if allocating fails, the fixed buffer is used and
        // longer sequences are reported as truncated.
        const alloc = if (max_bytes > MAX_BUF) self.alloc else null;
        if (alloc) |a| {
            Capture.allocating(
                &self.capture,
                a,
                &self.buffer,
                max_bytes,
            );
        } else {
            Capture.fixed(&self.capture, self.buffer[0..@min(max_bytes, MAX_BUF)]);
        }

        const cap = &self.capture.?;
        cap.writeSlice(prefix) catch return self.captureFailed();
        if (c) |byte| cap.writeByte(byte) catch return self.captureFailed();
    }

    /// Handle a failed capture write, either from reaching the capture's
    /// limit or from an allocation failure. Supported OSCs become invalid.
    /// Unknown OSCs keep what was captured and are reported as truncated.
    ///
    /// This is inline so the supported-OSC overflow path stays a single
    /// store, as it was before unknown capture existed.
    inline fn captureFailed(self: *Parser) void {
        switch (self.state) {
            .unknown => {
                // Pin the limit to what was retained so every later write
                // fails at the first bounds check. Without this, a later
                // allocating write could succeed after an allocation
                // failure and leave a gap in the content.
                const cap = &self.capture.?;
                cap.max_bytes = cap.trailing().len;
                self.state = .unknown_truncated;
            },
            // Already truncated: the write failed at the first bounds
            // check and there is nothing more to do.
            .unknown_truncated => {},
            else => {
                // Logged because the symptom is otherwise invisible: the
                // sequence never becomes a command, so whatever it carried
                // just fails to happen. An inline image that exceeds the
                // budget looked exactly like one that was never sent.
                const cap = &self.capture.?;
                if (overflowLogLevel(self.state) == .debug) log.debug(
                    "OSC sequence was dropped, state={s} captured={d} limit={d}",
                    .{ @tagName(self.state), cap.trailing().len, cap.max_bytes },
                ) else log.warn(
                    "OSC sequence was dropped, state={s} captured={d} limit={d}",
                    .{ @tagName(self.state), cap.trailing().len, cap.max_bytes },
                );
                self.state = .invalid;
            },
        }
    }

    /// The level an over-long sequence is logged at when it is dropped.
    ///
    /// Most sequences are worth a warning: the drop is otherwise invisible,
    /// and an inline image that exceeded its budget looked exactly like one
    /// that was never sent. A program can send over-long program status
    /// (7501) and program resume (7577) reports as fast as it can write,
    /// and any untrusted output can carry them, so a warning per sequence
    /// would let a `cat`ed file flood the embedder's log. Those go to
    /// debug, like the parser's own rejections.
    pub fn overflowLogLevel(state: State) std.log.Level {
        return switch (state) {
            .@"7501", .@"7577" => .debug,
            else => .warn,
        };
    }

    /// Consume a slice of bytes, advancing the parser state. This is
    /// equivalent to calling `next` for each byte in order, but is much
    /// faster once a data capture is active because the remaining bytes
    /// are appended to the capture in bulk.
    pub fn nextSlice(self: *Parser, input: []const u8) void {
        if (self.state == .invalid) return;

        // Run the state machine byte-at-a-time until a capture begins.
        // The command prefix before a capture starts is only a handful
        // of bytes so this loop is short in practice.
        var offset: usize = 0;
        while (self.capture == null) {
            if (offset >= input.len) return;
            self.next(input[offset]);
            offset += 1;
            if (self.state == .invalid) return;
        }

        const rem = input[offset..];
        if (rem.len == 0) return;
        self.capture.?.writeSlice(rem) catch |err| switch (err) {
            // We have overflowed our buffer or had some other error.
            // Discard any further input.
            error.WriteFailed => self.captureFailed(),
        };
    }

    /// Consume the next character c and advance the parser state.
    pub fn next(self: *Parser, c: u8) void {
        // If the state becomes invalid for any reason, just discard
        // any further input.
        if (self.state == .invalid) return;

        // If a writer has been initialized, we just accumulate the rest of the
        // OSC sequence in the writer's buffer and skip the state machine.
        if (self.capture) |*cap| {
            cap.writeByte(c) catch |err| switch (err) {
                // We have overflowed our buffer or had some other error.
                // Discard any further input.
                error.WriteFailed => self.captureFailed(),
            };
            return;
        }

        switch (self.state) {
            // handled above, so should never be here
            .invalid => unreachable,

            // unknown states always have an active capture
            .unknown, .unknown_truncated => unreachable,

            .start => switch (c) {
                '0' => self.state = .@"0",
                '1' => self.state = .@"1",
                '2' => self.state = .@"2",
                '3' => self.state = .@"3",
                '4' => self.state = .@"4",
                '5' => self.state = .@"5",
                '6' => self.state = .@"6",
                '7' => self.state = .@"7",
                '8' => self.state = .@"8",
                '9' => self.state = .@"9",
                else => self.unknownOrInvalid(c),
            },

            .@"3" => switch (c) {
                '0' => self.state = .@"30",
                else => self.unknownOrInvalid(c),
            },

            .@"30" => switch (c) {
                '0' => self.state = .@"300",
                '1' => self.state = .@"301",
                else => self.unknownOrInvalid(c),
            },

            .@"300" => switch (c) {
                '0' => self.state = .@"3000",
                '8' => self.state = .@"3008",
                else => self.unknownOrInvalid(c),
            },

            // OSC 30001 (kitty colour stack push) and OSC 30101 (pop) carry no
            // payload: the number IS the whole sequence, so any further byte
            // before the terminator makes it unknown.
            .@"3000" => switch (c) {
                '1' => self.state = .@"30001",
                else => self.unknownOrInvalid(c),
            },

            .@"30001" => self.unknownOrInvalid(c),

            .@"301" => switch (c) {
                '0' => self.state = .@"3010",
                else => self.unknownOrInvalid(c),
            },

            .@"3010" => switch (c) {
                '1' => self.state = .@"30101",
                else => self.unknownOrInvalid(c),
            },

            .@"30101" => self.unknownOrInvalid(c),

            .@"3008" => switch (c) {
                ';' => self.captureTrailing(.fixed),
                else => self.unknownOrInvalid(c),
            },

            .@"1" => switch (c) {
                ';' => self.captureTrailing(.fixed),
                '0' => self.state = .@"10",
                '1' => self.state = .@"11",
                '2' => self.state = .@"12",
                '3' => self.state = .@"13",
                '4' => self.state = .@"14",
                '5' => self.state = .@"15",
                '6' => self.state = .@"16",
                '7' => self.state = .@"17",
                '8' => self.state = .@"18",
                '9' => self.state = .@"19",
                else => self.unknownOrInvalid(c),
            },

            .@"10" => switch (c) {
                ';' => if (self.ensureAllocator()) self.captureTrailing(.fixed),
                '4' => self.state = .@"104",
                '5' => self.state = .@"105",
                else => self.unknownOrInvalid(c),
            },

            .@"11" => switch (c) {
                ';' => if (self.ensureAllocator()) self.captureTrailing(.fixed),
                '0' => self.state = .@"110",
                '1' => self.state = .@"111",
                '2' => self.state = .@"112",
                '3' => self.state = .@"113",
                '4' => self.state = .@"114",
                '5' => self.state = .@"115",
                '6' => self.state = .@"116",
                '7' => self.state = .@"117",
                '8' => self.state = .@"118",
                '9' => self.state = .@"119",
                else => self.unknownOrInvalid(c),
            },

            .@"4",
            .@"12",
            .@"14",
            .@"15",
            .@"16",
            .@"17",
            .@"18",
            .@"19",
            .@"21",
            .@"104",
            .@"105",
            .@"110",
            .@"111",
            .@"112",
            .@"113",
            .@"114",
            .@"115",
            .@"116",
            .@"117",
            .@"118",
            .@"119",
            => switch (c) {
                ';' => if (self.ensureAllocator()) self.captureTrailing(.fixed),
                else => self.unknownOrInvalid(c),
            },

            .@"13" => switch (c) {
                ';' => if (self.ensureAllocator()) self.captureTrailing(.fixed),
                '3' => self.state = .@"133",
                else => self.unknownOrInvalid(c),
            },

            .@"2" => switch (c) {
                ';' => self.captureTrailing(.fixed),
                '1' => self.state = .@"21",
                '2' => self.state = .@"22",
                else => self.unknownOrInvalid(c),
            },

            .@"5" => switch (c) {
                ';' => if (self.ensureAllocator()) self.captureTrailing(.fixed),
                '2' => self.state = .@"52",
                '5' => self.state = .@"55",
                else => self.unknownOrInvalid(c),
            },

            .@"6" => switch (c) {
                '6' => self.state = .@"66",
                else => self.unknownOrInvalid(c),
            },

            .@"52" => switch (c) {
                ';' => self.captureTrailing(.allocating),
                else => self.unknownOrInvalid(c),
            },

            // OSC 66 has a payload limit of its own that is well under the
            // general ceiling, so cap the capture there. Checking it only
            // once the sequence ended meant a payload that was always
            // going to be rejected still got buffered in full.
            .@"66" => switch (c) {
                ';' => self.captureTrailingMax(
                    .allocating,
                    parsers.kitty_text_sizing.max_capture_length,
                ),
                else => self.state = .invalid,
            },

            .@"55" => switch (c) {
                '2' => self.state = .@"552",
                else => self.unknownOrInvalid(c),
            },

            .@"7" => switch (c) {
                ';' => self.captureTrailing(.fixed),
                '0' => self.state = .@"70",
                '2' => self.state = .@"72",
                '5' => self.state = .@"75",
                '7' => self.state = .@"77",
                else => self.unknownOrInvalid(c),
            },

            .@"70" => switch (c) {
                '1' => self.state = .@"701",
                '2' => self.state = .@"702",
                else => self.unknownOrInvalid(c),
            },

            // The body is `;?` or a locale at most, so the fixed buffer
            // is the bound.
            .@"701" => switch (c) {
                ';' => self.captureTrailing(.fixed),
                else => self.unknownOrInvalid(c),
            },

            // The body is `;?` at most, so the fixed buffer is the bound.
            .@"702" => switch (c) {
                ';' => self.captureTrailing(.fixed),
                else => self.unknownOrInvalid(c),
            },

            .@"75" => switch (c) {
                '0' => self.state = .@"750",
                '7' => self.state = .@"757",
                else => self.unknownOrInvalid(c),
            },

            .@"750" => switch (c) {
                '1' => self.state = .@"7501",
                else => self.unknownOrInvalid(c),
            },

            .@"757" => switch (c) {
                '7' => self.state = .@"7577",
                else => self.unknownOrInvalid(c),
            },

            .@"7577" => switch (c) {
                // The fixed buffer holds every report the specification
                // requires us to accept, so unverified text never
                // allocates.
                ';' => self.captureTrailing(.fixed),
                else => self.unknownOrInvalid(c),
            },

            // A report can be no longer than the specification's sequence
            // limit, so the capture stops there: a program that never ends
            // the sequence costs a pane a few KiB, not the general ceiling.
            .@"7501" => switch (c) {
                ';' => self.captureTrailingMax(
                    .allocating,
                    parsers.program_status.max_body_bytes + 1,
                ),
                else => self.unknownOrInvalid(c),
            },

            .@"72" => switch (c) {
                ';' => self.captureTrailing(.allocating),
                else => self.unknownOrInvalid(c),
            },

            .@"77" => switch (c) {
                '6' => self.state = .@"776",
                '7' => self.state = .@"777",
                else => self.unknownOrInvalid(c),
            },

            .@"776" => switch (c) {
                ';' => self.captureTrailing(.fixed),
                else => self.unknownOrInvalid(c),
            },

            .@"777" => switch (c) {
                ';' => self.captureTrailing(.fixed),
                // Three digits so far: 7777 is the private shell-prompt
                // report, 7770 mintty's font size. They differ in the
                // fourth. mintty also defines 7777, for font and window
                // size; that meaning is not answered here, because the
                // number is the prompt report in this terminal.
                '7' => self.state = .@"7777",
                '0' => self.state = .@"7770",
                else => self.state = .invalid,
            },

            .@"7770" => switch (c) {
                ';' => self.captureTrailing(.fixed),
                else => self.unknownOrInvalid(c),
            },

            // Deliberately fixed rather than allocating: OSC 7777 arrives on
            // every prompt and its own limit is well under the inline buffer,
            // so it must never reach the allocator.
            .@"7777" => switch (c) {
                ';' => self.captureTrailing(.fixed),
                else => self.state = .invalid,
            },

            .@"133",
            => switch (c) {
                ';' => self.captureTrailing(.fixed),
                '7' => self.state = .@"1337",
                else => self.unknownOrInvalid(c),
            },

            .@"552" => switch (c) {
                '2' => self.state = .@"5522",
                else => self.unknownOrInvalid(c),
            },

            .@"1337",
            => switch (c) {
                // Allocating, like OSC 52 and 72, because File= carries a
                // base64 image and the fixed buffer is 2048 bytes. Anything
                // larger was dropped without a command ever being produced,
                // so an inline image simply failed to appear with nothing
                // logged anywhere. Falls back to the fixed buffer when no
                // allocator is available.
                ';' => self.captureTrailing(.allocating),
                else => self.unknownOrInvalid(c),
            },

            .@"5522",
            => switch (c) {
                ';' => self.captureTrailing(.allocating),
                else => self.unknownOrInvalid(c),
            },

            .@"9",
            => switch (c) {
                ';' => self.captureTrailing(.fixed),
                '9' => self.state = .@"99",
                '0' => self.state = .@"90",
                else => self.unknownOrInvalid(c),
            },

            // conhost announces the shell it is proxying with OSC 9001
            // (`ESC]9001;ShellType;pwsh;<version>BEL`, one per session).
            // We have no use for it, and the number must not fall out of
            // the table into OSC 9's arms: recognized here, the sequence
            // is consumed whole and produces no command, whatever a later
            // rework of the digit transitions does around it.
            .@"90" => switch (c) {
                '0' => self.state = .@"900",
                else => self.unknownOrInvalid(c),
            },

            .@"900" => switch (c) {
                '1' => self.state = .@"9001",
                else => self.unknownOrInvalid(c),
            },

            .@"9001" => switch (c) {
                ';' => self.captureTrailing(.fixed),
                else => self.unknownOrInvalid(c),
            },

            .@"99",
            => switch (c) {
                // OSC 99 encoded payloads can exceed the fixed buffer.
                ';' => self.captureTrailing(.allocating),
                else => self.unknownOrInvalid(c),
            },

            .@"0",
            .@"22",
            .@"8",
            => switch (c) {
                ';' => self.captureTrailing(.fixed),
                else => self.unknownOrInvalid(c),
            },
        }
    }

    /// End the sequence and return the command it contains, or null if it
    /// isn't a valid command.
    ///
    /// `terminator_ch` is the byte that ended the sequence. Commands that
    /// reply to the program end their reply the same way: BEL (0x07) gets
    /// a BEL reply, and any other byte, or null, gets an ST reply.
    ///
    /// A program can also cancel a sequence partway through by sending CAN
    /// or SUB instead of a terminator. Pass that byte as `terminator_ch`.
    /// The sequence is then discarded and this returns null, whatever
    /// command it contained. This matches xterm.
    ///
    /// ```zig
    /// p.nextSlice("2;hello");
    ///
    /// // The program sent CAN instead of BEL, so the title never changes.
    /// const cmd = p.end(std.ascii.control_code.can); // null
    /// ```
    ///
    /// The returned pointer is only valid until the next call to the parser.
    /// Copy out any data you need to keep.
    pub fn end(self: *Parser, terminator_ch: ?u8) ?*Command {
        if (terminator_ch) |ch| switch (ch) {
            std.ascii.control_code.can,
            std.ascii.control_code.sub,
            => return null,
            else => {},
        };

        return switch (self.state) {
            .start => null,

            .invalid => null,

            .unknown,
            .unknown_truncated,
            => parsers.unknown.parse(self, terminator_ch),

            // These states only lead to longer numbers (3 leads to 3008)
            // and are not OSCs themselves, so ending on one is unknown.
            .@"3",
            .@"30",
            .@"300",
            .@"3000",
            .@"301",
            .@"3010",
            .@"55",
            .@"552",
            .@"6",
            .@"75",
            .@"750",
            .@"757",
            .@"77",
            .@"70",
            => bridge: {
                self.unknownOrInvalid(null);
                if (self.state == .invalid) break :bridge null;
                break :bridge parsers.unknown.parse(self, terminator_ch);
            },

            .@"0",
            .@"2",
            => parsers.change_window_title.parse(self, terminator_ch),

            .@"1" => parsers.change_window_icon.parse(self, terminator_ch),

            .@"4",
            .@"5",
            .@"10",
            .@"11",
            .@"12",
            .@"13",
            .@"14",
            .@"15",
            .@"16",
            .@"17",
            .@"18",
            .@"19",
            .@"104",
            .@"105",
            .@"110",
            .@"111",
            .@"112",
            .@"113",
            .@"114",
            .@"115",
            .@"116",
            .@"117",
            .@"118",
            .@"119",
            => parsers.color.parse(self, terminator_ch),

            .@"7" => parsers.report_pwd.parse(self, terminator_ch),

            .@"8" => parsers.hyperlink.parse(self, terminator_ch),

            // kitty's colour stack: the number is the whole sequence.
            .@"30001" => command: {
                self.command = .{ .kitty_color_stack_push = {} };
                break :command &self.command;
            },

            .@"30101" => command: {
                self.command = .{ .kitty_color_stack_pop = {} };
                break :command &self.command;
            },

            .@"9" => parsers.osc9.parse(self, terminator_ch),

            .@"21" => parsers.kitty_color.parse(self, terminator_ch),

            .@"22" => parsers.mouse_shape.parse(self, terminator_ch),

            .@"52" => parsers.clipboard_operation.parse(self, terminator_ch),

            // OSC 9001 and its truncated prefixes: recognized and ignored
            // (see the transition arms), so even a sequence cut off before
            // its payload ends as no command rather than an accident of
            // the table.
            .@"90",
            .@"900",
            .@"9001",
            => null,

            .@"3008" => parsers.hierarchical_context.parse(self, terminator_ch),

            .@"66" => parsers.kitty_text_sizing.parse(self, terminator_ch),

            .@"72" => parsers.kitty_dnd_protocol.parse(self, terminator_ch),

            .@"99" => parsers.kitty_desktop_notification.parse(self, terminator_ch),

            .@"7501" => parsers.program_status.parse(self, terminator_ch),

            .@"7577" => parsers.program_resume.parse(self, terminator_ch),

            .@"133" => parsers.semantic_prompt.parse(self, terminator_ch),

            .@"777" => parsers.rxvt_extension.parse(self, terminator_ch),

            // The number is mintty's font/window query when the body is
            // `?`, and this build's private prompt report for any other
            // body (a letter kind followed by hex).
            .@"7777" => if (self.capture) |*cap|
                if (std.mem.eql(u8, cap.trailing(), "?"))
                    parsers.font_window.parse(self, terminator_ch)
                else
                    parsers.prompt_report.parse(self, terminator_ch)
            else
                parsers.prompt_report.parse(self, terminator_ch),

            .@"701" => parsers.locale.parse(self, terminator_ch),

            .@"1337" => parsers.iterm2.parse(self, terminator_ch),
            .@"702" => parsers.app_report.parse(self, .version, terminator_ch),
            .@"776" => parsers.app_report.parse(self, .cell_size, terminator_ch),
            .@"7770" => parsers.app_report.parse(self, .font_size, terminator_ch),

            .@"5522" => parsers.kitty_clipboard_protocol.parse(self, terminator_ch),
        };
    }
};

test {
    _ = parsers;
    _ = encoding;
}

test "Parser end with CAN or SUB cancels the command" {
    const testing = std.testing;

    var p: Parser = .init(testing.allocator);
    defer p.deinit();

    // A fixed capture (OSC 2) cancelled by CAN.
    for ("2;title") |ch| p.next(ch);
    try testing.expect(p.end(std.ascii.control_code.can) == null);

    // An allocating capture (OSC 52) cancelled by SUB.
    p.reset();
    for ("52;c;Zm9v") |ch| p.next(ch);
    try testing.expect(p.end(std.ascii.control_code.sub) == null);

    // The parser still works normally after a cancel.
    p.reset();
    for ("2;title") |ch| p.next(ch);
    const cmd = p.end(std.ascii.control_code.bel).?.*;
    try testing.expect(cmd == .change_window_title);
    try testing.expectEqualStrings("title", cmd.change_window_title);
}

test "Parser allocating captures have a hard limit" {
    const testing = std.testing;
    const prefixes = [_][]const u8{ "52;", "66;", "72;", "99;", "1337;", "5522;" };
    const limit = Parser.MAX_BUF + 1;

    for (prefixes) |prefix| {
        var p: Parser = .init(testing.allocator);
        defer p.deinit();
        p.max_allocating_bytes = limit;

        for (prefix) |ch| p.next(ch);
        for (0..limit) |_| p.next('a');

        const cap = &p.capture.?;
        try testing.expectEqual(@as(usize, limit), cap.trailing().len);
        try testing.expectEqual(@as(usize, limit), cap.writer.buffer.len);

        p.next('a');
        try testing.expectEqual(Parser.State.invalid, p.state);
        try testing.expectEqual(@as(usize, limit), cap.trailing().len);
        try testing.expectEqual(@as(usize, limit), cap.writer.buffer.len);
    }
}

test "Parser nextSlice allocating captures have a hard limit" {
    const testing = std.testing;
    const limit = Parser.MAX_BUF + 1;

    var p: Parser = .init(testing.allocator);
    defer p.deinit();
    p.max_allocating_bytes = limit;

    const data = try testing.allocator.alloc(u8, limit);
    defer testing.allocator.free(data);
    @memset(data, 'a');

    // Exactly at the limit stays valid and bounded.
    p.nextSlice("52;");
    p.nextSlice(data);
    const cap = &p.capture.?;
    try testing.expect(p.state != .invalid);
    try testing.expectEqual(@as(usize, limit), cap.trailing().len);
    try testing.expectEqual(@as(usize, limit), cap.writer.buffer.len);

    // One more byte overflows: the state becomes invalid and the
    // retained bytes and allocation stay bounded.
    p.nextSlice("a");
    try testing.expectEqual(Parser.State.invalid, p.state);
    try testing.expectEqual(@as(usize, limit), cap.trailing().len);
    try testing.expectEqual(@as(usize, limit), cap.writer.buffer.len);
    try testing.expect(p.end(null) == null);
}

test "Parser nextSlice overflowing slice is truncated at the limit" {
    const testing = std.testing;

    var p: Parser = .init(testing.allocator);
    defer p.deinit();
    p.max_allocating_bytes = 4;

    p.nextSlice("52;abcdef");
    try testing.expectEqual(Parser.State.invalid, p.state);
    try testing.expect(p.end(null) == null);

    const cap = &p.capture.?;
    try testing.expectEqualStrings("abcd", cap.trailing());
    try testing.expectEqual(@as(usize, 4), cap.writer.buffer.len);
}

test "Parser nextSlice matches per-byte parsing" {
    const testing = std.testing;
    const input = "52;c;aGVsbG8=";

    // Every two-way split of the input must parse identically to
    // the byte-at-a-time path.
    for (0..input.len + 1) |split| {
        var p: Parser = .init(testing.allocator);
        defer p.deinit();
        p.nextSlice(input[0..split]);
        p.nextSlice(input[split..]);

        const cmd = p.end(null).?.*;
        try testing.expect(cmd == .clipboard_contents);
        try testing.expectEqual(@as(u8, 'c'), cmd.clipboard_contents.kind);
        try testing.expectEqualStrings("aGVsbG8=", cmd.clipboard_contents.data);
    }
}

test "Parser allocating captures stay within the limit through end" {
    const testing = std.testing;

    // Terminating a sequence that already filled the budget must not grow the
    // allocation. Parsers append a NUL sentinel at this point, and one that
    // writes it around the capture reallocates past the limit here.
    const prefixes = [_][]const u8{ "52;", "66;", "72;", "1337;", "5522;" };
    const limit = Parser.MAX_BUF + 1;

    for (prefixes) |prefix| {
        var p: Parser = .init(testing.allocator);
        defer p.deinit();
        p.max_allocating_bytes = limit;

        for (prefix) |ch| p.next(ch);
        for (0..limit) |_| p.next('a');

        _ = p.end('\x1b');

        const cap = &p.capture.?;
        try testing.expectEqual(@as(usize, limit), cap.writer.buffer.len);
    }
}

test "Parser allocating capture limit includes parser-added bytes" {
    const testing = std.testing;
    var p: Parser = .init(testing.allocator);
    defer p.deinit();
    p.max_allocating_bytes = 4;

    for ("52;abcd") |ch| p.next(ch);
    try testing.expect(p.end(null) == null);
    try testing.expectEqual(Parser.State.invalid, p.state);

    const cap = &p.capture.?;
    try testing.expectEqual(@as(usize, 4), cap.trailing().len);

    // A budget this small is exhausted long before the inline buffer is,
    // so the bound is enforced without the capture ever reaching the heap.
    try testing.expect(cap.backing == .fixed);
}

test "Parser allocating captures do not allocate below the inline buffer" {
    const testing = std.testing;

    // Nearly all of this traffic is short: shell integration keys emitted on
    // every prompt, a drag-and-drop query, a clipboard write of a few words.
    // Reserving for the rare image-sized payload charged all of them a malloc
    // and a free apiece.
    const inputs = [_][]const u8{
        "52;c;YWJjZA==",
        "66;s=2;hello",
        "72;t=q",
        "1337;CurrentDir=/home/user",
        "5522;type=read:loc=primary",
    };

    for (inputs) |input| {
        var failing: std.testing.FailingAllocator = .init(testing.allocator, .{});
        var p: Parser = .init(failing.allocator());
        defer p.deinit();

        for (input) |ch| p.next(ch);
        _ = p.end('\x1b');

        // Both halves are load-bearing. The allocation count is the point of
        // the change; `alloc != null` is what stops the test passing vacuously
        // if one of these regressed to a plain fixed capture, which allocates
        // nothing for a quite different reason.
        try testing.expect(p.capture.?.backing == .fixed);
        try testing.expect(p.capture.?.alloc != null);
        try testing.expectEqual(@as(usize, 0), failing.allocations);
    }
}

test "Parser allocating captures survive a failed promotion intact" {
    const testing = std.testing;

    // Fail the first allocation, which is the promotion itself: nothing before
    // it allocates. The capture must be left exactly as it was, because
    // promote mutates only after initCapacity has succeeded.
    var failing: std.testing.FailingAllocator = .init(
        testing.allocator,
        .{ .fail_index = 0 },
    );
    var p: Parser = .init(failing.allocator());
    defer p.deinit();

    for ("1337;") |ch| p.next(ch);
    for (0..Parser.MAX_BUF + 1) |_| p.next('a');

    // Dropped whole rather than truncated. A partial base64 payload reaching a
    // decoder would be worse than no payload at all.
    try testing.expect(p.state == .invalid);
    try testing.expect(p.end('\x1b') == null);

    const cap = &p.capture.?;
    try testing.expect(cap.backing == .fixed);
    try testing.expectEqual(@as(usize, Parser.MAX_BUF), cap.trailing().len);
}

test "Parser allocating captures reach the heap only once the inline buffer fills" {
    const testing = std.testing;
    const prefixes = [_][]const u8{ "52;", "66;", "72;", "1337;", "5522;" };

    for (prefixes) |prefix| {
        var failing: std.testing.FailingAllocator = .init(testing.allocator, .{});
        var p: Parser = .init(failing.allocator());
        defer p.deinit();

        for (prefix) |ch| p.next(ch);
        for (0..Parser.MAX_BUF) |_| p.next('a');

        // Exactly full is still free. The byte after it is the seam.
        const cap = &p.capture.?;
        try testing.expectEqual(@as(usize, Parser.MAX_BUF), cap.trailing().len);
        try testing.expect(cap.backing == .fixed);
        try testing.expectEqual(@as(usize, 0), failing.allocations);

        p.next('b');
        try testing.expect(p.state != .invalid);
        try testing.expect(cap.backing == .allocating);
        try testing.expectEqual(@as(usize, 1), failing.allocations);

        // The promotion copy must carry every byte across, in order.
        const data = cap.trailing();
        try testing.expectEqual(@as(usize, Parser.MAX_BUF + 1), data.len);
        try testing.expect(mem.allEqual(u8, data[0..Parser.MAX_BUF], 'a'));
        try testing.expectEqual(@as(u8, 'b'), data[Parser.MAX_BUF]);
    }
}

test "Parser allocating captures truncate at the default ceiling" {
    const testing = std.testing;

    // Deliberately the real ceiling rather than a reduced one. The tests
    // above prove the arithmetic at a cheap limit but say nothing about
    // which limit production runs with.
    var p: Parser = .init(testing.allocator);
    defer p.deinit();
    try testing.expectEqual(Parser.MAX_ALLOCATING_BUF, p.max_allocating_bytes);

    const prefix = "File=inline=1:";
    for ("1337;") |ch| p.next(ch);
    for (prefix) |ch| p.next(ch);
    for (0..Parser.MAX_ALLOCATING_BUF - prefix.len) |_| p.next('A');

    const cap = &p.capture.?;
    try testing.expectEqual(Parser.State.@"1337", p.state);
    try testing.expectEqual(Parser.MAX_ALLOCATING_BUF, cap.trailing().len);

    // One byte past the ceiling drops the sequence whole. next() warns about
    // it because the symptom is otherwise silent: no command, no image, no
    // error anywhere downstream.
    p.next('A');
    try testing.expectEqual(Parser.State.invalid, p.state);
    try testing.expectEqual(Parser.MAX_ALLOCATING_BUF, cap.trailing().len);
    try testing.expect(p.end('\x1b') == null);
}

test "OSC 9001: conhost's shell-type announce is recognized and ignored" {
    const testing = std.testing;

    // The exact sequence conhost appends for every shell session it
    // proxies (`ESC]9001;ShellType;pwsh;<version>BEL`, captured beside the
    // quoted OSC 9;9). It is an OSC of its own, not a payload of OSC 9, so
    // it must reach neither the ConEmu arms nor the iTerm2-notification
    // fallback in osc9.zig: the table consumes it as recognized-and-
    // ignored, and the state below proves the sequence took that road
    // rather than falling out of the table as invalid.
    var p: Parser = .init(null);
    const input = "9001;ShellType;pwsh;7.6.6";
    for (input) |ch| p.next(ch);
    try testing.expectEqual(Parser.State.@"9001", p.state);
    try testing.expect(p.end('\x1b') == null);

    // The 5.1 shape, and the BEL terminator conhost actually writes.
    var bel: Parser = .init(null);
    const input_bel = "9001;ShellType;powershell;5.1.26100.9444";
    for (input_bel) |ch| bel.next(ch);
    try testing.expectEqual(Parser.State.@"9001", bel.state);
    try testing.expect(bel.end('\x07') == null);
}

test "OSC 7501: the capture stops at the body limit" {
    // A report can never be longer than the specification's sequence
    // limit, so its capture is bounded there rather than at the parser's
    // general ceiling: a program that never ends the sequence costs a pane
    // a few KiB, not megabytes.
    const testing = std.testing;
    const limit = parsers.program_status.max_body_bytes + 1;

    const big = try testing.allocator.alloc(u8, 64 * 1024);
    defer testing.allocator.free(big);
    @memset(big, 'a');

    // In bulk.
    {
        var p: Parser = .init(testing.allocator);
        defer p.deinit();
        p.nextSlice("7501;state=idle:");
        p.nextSlice(big);
        try testing.expectEqual(Parser.State.invalid, p.state);
        try testing.expect(p.capture.?.writer.buffer.len <= limit);
        try testing.expect(p.end(null) == null);
    }

    // And a byte at a time.
    {
        var p: Parser = .init(testing.allocator);
        defer p.deinit();
        for ("7501;state=idle:") |c| p.next(c);
        for (big[0..8192]) |c| p.next(c);
        try testing.expectEqual(Parser.State.invalid, p.state);
        try testing.expect(p.capture.?.writer.buffer.len <= limit);
        try testing.expect(p.end(null) == null);
    }

    // The largest legal report still fits.
    {
        var p: Parser = .init(testing.allocator);
        defer p.deinit();
        const fill = parsers.program_status.max_body_bytes - "state=idle:x=".len;
        p.nextSlice("7501;state=idle:x=");
        p.nextSlice(big[0..fill]);
        try testing.expect(p.state != .invalid);
        try testing.expect(p.end('\x1b') != null);
    }
}

test "OSC 7577: framing, split at every byte" {
    const testing = std.testing;
    const body = "pid=5:time=1795543200:clear=1";
    const mac = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const seq = "7577;" ++ body ++ ":mac=" ++ mac;

    var p: Parser = .init(testing.allocator);
    defer p.deinit();

    p.nextSlice(seq);
    const cmd = p.end('\x1b').?;
    try testing.expectEqualStrings(body, cmd.program_resume.body);
    try testing.expectEqualStrings(mac, cmd.program_resume.mac);

    for (0..seq.len + 1) |split| {
        p.reset();
        p.nextSlice(seq[0..split]);
        p.nextSlice(seq[split..]);
        const c = p.end(0x07).?;
        try testing.expectEqualStrings(body, c.program_resume.body);
        try testing.expectEqualStrings(mac, c.program_resume.mac);
    }

    // The reserved body is ignored, not turned into a command.
    p.reset();
    p.nextSlice("7577;?");
    try testing.expect(p.end('\x1b') == null);

    // An oversized report is dropped rather than handed on.
    p.reset();
    p.nextSlice("7577;");
    var i: usize = 0;
    while (i < Parser.MAX_BUF + 1) : (i += 1) p.next('a');
    try testing.expectEqual(Parser.State.invalid, p.state);
    try testing.expect(p.end('\x1b') == null);

    // The drop is logged at debug, not warn: any pane output can carry a
    // thousand of these, and a warning each would flood the log. OSC 7501
    // is exempt for the same reason; a genuine drop, such as an inline
    // image over its budget, stays a warning.
    try testing.expectEqual(std.log.Level.debug, Parser.overflowLogLevel(.@"7577"));
    try testing.expectEqual(std.log.Level.debug, Parser.overflowLogLevel(.@"7501"));
    try testing.expectEqual(std.log.Level.warn, Parser.overflowLogLevel(.@"1337"));
    try testing.expectEqual(std.log.Level.warn, Parser.overflowLogLevel(.@"52"));
}

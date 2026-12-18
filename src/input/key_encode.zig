const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const KittyFlags = @import("../terminal/kitty/key.zig").Flags;
const OptionAsAlt = @import("config.zig").OptionAsAlt;
const Terminal = @import("../terminal/Terminal.zig");
const function_keys = @import("function_keys.zig");
const key = @import("key.zig");
const KittyEntry = @import("kitty.zig").Entry;
const kitty_entries = @import("kitty.zig").entries;

/// Options that affect key encoding behavior. This is a mix of behavior
/// from terminal state as well as application configuration.
pub const Options = struct {
    /// Terminal DEC mode 1
    cursor_key_application: bool = false,

    /// Terminal DEC mode 66
    keypad_key_application: bool = false,

    // DEC Backarrow Key Mode (DECBKM)
    // See https://vt100.net/dec/ek-vt3xx-tp-002.pdf page 170
    // If `false` (the default), `backspace` emits 0x7f
    // If `true`, `backspace` emits 0x08
    backarrow_key_mode: bool = false,

    /// Terminal DEC mode 1035
    ignore_keypad_with_numlock: bool = false,

    /// Terminal DEC mode 1036
    alt_esc_prefix: bool = false,

    /// xterm "modifyOtherKeys mode 2". Details here:
    /// https://invisible-island.net/xterm/modified-keys.html
    modify_other_keys_state_2: bool = false,

    /// xterm "modifyOtherKeys mode 3": mode 2's reports plus the keys with no
    /// modifier held, so every key takes the CSI 27 form.
    modify_other_keys_state_3: bool = false,

    /// Kitty keyboard protocol flags.
    kitty_flags: KittyFlags = .disabled,

    /// ConPTY's DEC private mode 9001. When set, modified Enter and keypad
    /// Enter, and Escape and Ctrl+[, are encoded as Win32 console input
    /// records so their modifiers survive ConPTY instead of being consumed
    /// as an xterm sequence or dropped as an unknown one.
    win32_input: bool = false,

    /// Determines whether the "option" key on macOS is treated
    /// as "alt" or not. See the Ghostty `macos_option-as-alt` config
    /// docs for a more detailed description of why this is needed.
    macos_option_as_alt: OptionAsAlt = .false,

    pub const default: Options = .{
        .cursor_key_application = false,
        .keypad_key_application = false,
        .ignore_keypad_with_numlock = false,
        .alt_esc_prefix = false,
        .modify_other_keys_state_2 = false,
        .kitty_flags = .disabled,
        .macos_option_as_alt = .false,
    };

    /// Initialize our options from the terminal state.
    ///
    /// Note that `macos_option_as_alt` cannot be determined from
    /// terminal state so it must be set manually after this call.
    pub fn fromTerminal(t: *const Terminal) Options {
        return .{
            .alt_esc_prefix = t.modes.get(.alt_esc_prefix),
            .cursor_key_application = t.modes.get(.cursor_keys),
            .keypad_key_application = t.modes.get(.keypad_keys),
            .backarrow_key_mode = t.modes.get(.backarrow_key_mode),
            .ignore_keypad_with_numlock = t.modes.get(.ignore_keypad_with_numlock),
            .modify_other_keys_state_2 = t.flags.modify_other_keys_2,
            .modify_other_keys_state_3 = t.flags.modify_other_keys_3,
            .kitty_flags = t.screens.active.kitty_keyboard.current(),
            // The mode is Windows-only. A v2 snapshot can carry the bit on
            // another platform, so gate the live encoder here rather than
            // trusting the restored mode alone.
            .win32_input = builtin.target.os.tag == .windows and t.modes.get(.win32_input),

            // These can't be known from the terminal state.
            .macos_option_as_alt = .false,
        };
    }
};

/// Encode the key event to the writer in the proper format given
/// the options. For example, this will properly encode a key press
/// such as "ctrl+A" to Kitty format if Kitty encoding is enabled.
///
/// Not all key events will result in output. It is up to the caller
/// to use a writer that can track whether any output was written if
/// they care about that.
pub fn encode(
    writer: *std.Io.Writer,
    event: key.KeyEvent,
    opts: Options,
) std.Io.Writer.Error!void {
    //std.log.warn("KEYENCODER event={} opts={}", .{ event, opts });

    // Under ConPTY's win32 input mode the pty parses the VT byte stream
    // into key records. Three keys cannot survive that parse as bytes:
    // modified Enter (ConPTY consumes CSI 27;...~), a bare Escape (the
    // parser takes 0x1B as the start of a sequence and swallows it when
    // the next key is queued behind it), and Ctrl+[ (fixterms encodes it
    // as CSI u, which ConPTY does not understand). A Win32 record reaches
    // the console client as the key the user pressed, with its modifiers.
    //
    // Mode 9001 is only settable on Windows, so a false option reproduces
    // the existing behavior everywhere else. Keep negotiated Kitty input
    // unchanged for applications using that protocol.
    if (opts.win32_input and opts.kitty_flags.int() == 0 and !event.composing) {
        const control_text = event.utf8.len == 0 or isControlUtf8(event.utf8);
        switch (event.key) {
            .enter, .numpad_enter => if (control_text) return win32Record(
                writer,
                event,
                13,
                28,
                if (event.action == .release)
                    0
                else if (event.mods.ctrl)
                    10
                else
                    13,
            ),
            .escape => if (control_text) return win32Record(
                writer,
                event,
                27,
                1,
                if (event.action == .release) 0 else 27,
            ),
            // Ctrl+[ is U+001B. The key enum comes from the native
            // scancode, which is the US position, so require the layout's
            // unshifted character there to be '[': on de-DE that key types
            // ü and on Dvorak it types /, and Ctrl on either must keep its
            // base encoding rather than inject Escape. AltGr is Ctrl+Alt,
            // so exclude it too: on it-IT AltGr+the same key types '['.
            .bracket_left => if (event.mods.ctrl and
                !event.mods.alt and
                event.unshifted_codepoint == '[' and
                (control_text or std.mem.eql(u8, event.utf8, "[")))
                return win32Record(
                    writer,
                    event,
                    219,
                    26,
                    if (event.action == .release) 0 else 27,
                ),
            else => {},
        }
    }

    return if (opts.kitty_flags.int() != 0) try kitty(
        writer,
        event,
        opts,
    ) else try legacy(
        writer,
        event,
        opts,
    );
}

/// Encode a key as the Win32 console input record that ConPTY's private
/// mode 9001 requests.
///
/// The record is `CSI Vk ; Sc ; Uc ; Kd ; Cs ; Rc _`: virtual key, scan code,
/// UTF-16 code unit, key-down, control state, repeat count. Control state
/// carries the modifier sides, lock keys and ENHANCED_KEY for keypad Enter.
/// A release carries no code unit.
fn win32Record(
    writer: *std.Io.Writer,
    event: key.KeyEvent,
    vk: u16,
    sc: u16,
    uc: u16,
) std.Io.Writer.Error!void {
    var control_state: u16 = if (event.mods.shift) 0x0010 else 0;
    if (event.mods.ctrl) {
        control_state |= if (event.mods.sides.ctrl == .right) 0x0004 else 0x0008;
    }
    if (event.mods.alt) {
        control_state |= if (event.mods.sides.alt == .right) 0x0001 else 0x0002;
    }
    if (event.mods.num_lock) control_state |= 0x0020;
    // SCROLLLOCK_ON (0x0040) is not representable: input.Mods tracks only
    // Caps Lock and Num Lock.
    if (event.mods.caps_lock) control_state |= 0x0080;
    if (event.key == .numpad_enter) control_state |= 0x0100;

    return writer.print("\x1b[{d};{d};{d};{d};{d};1_", .{
        vk,
        sc,
        if (event.action == .release) @as(u16, 0) else uc,
        @as(u8, if (event.action == .release) 0 else 1),
        control_state,
    });
}

/// Windows hosts receive a key press and its character as separate events,
/// and buffer the press until the character arrives. Returns true for keys
/// WinUI delivers with no character at all: a host must dispatch those
/// immediately, because the buffered press would wait for the next key
/// press instead (#1426).
///
/// Escape and Ctrl+[ are the terminal keys in this set. WinUI raises no
/// CharacterReceived for either, even though Windows itself would post
/// U+001B. The key enum comes from the native scancode, which is the US
/// position, so Ctrl+[ also requires the layout's unshifted character
/// there to be '[': on de-DE that key types ü and on Dvorak it types /,
/// where Ctrl must keep its base encoding. AltGr arrives as Ctrl+Alt and
/// is excluded: on layouts where it types '[', that is the user's
/// character, not Ctrl+[. Composing keys belong to the IME.
pub fn windowsKeyWithoutCharacter(event: key.KeyEvent) bool {
    if (event.composing) return false;
    return switch (event.key) {
        .escape => true,
        .bracket_left => event.mods.ctrl and
            !event.mods.alt and
            event.unshifted_codepoint == '[',
        else => false,
    };
}

/// Returns true when `text` is the character a Windows host may still
/// deliver for a key that was dispatched without waiting for one. Escape
/// and Ctrl+[ translate to U+001B; some hosts attach the printable '[' to
/// Ctrl+[. Anything else belongs to a different event and must take the
/// text path. `keycode` is the native scancode (BracketLeft is 0x1A).
pub fn windowsKeyOwnText(keycode: u32, text: []const u8) bool {
    if (text.len != 1) return false;
    if (text[0] == 0x1B) return true;
    return text[0] == '[' and keycode == 0x1A;
}

/// Returns `consumed` plus the mods the KeyDown carried to produce a
/// printable character. Windows reports no consumed-modifier set, so the
/// apprt derives one when text arrives. Without shift in it the kitty
/// encoder sends CSI u for unambiguous text, which applications decode as
/// the unshifted key (#1253).
///
/// Ctrl and alt are consumed as a pair when both are held: on Windows that
/// chord is the AltGr translation (synthesized as LCtrl+RAlt), so a
/// character it produced proves both were used (#1256). Report-all
/// encodings still see the pair because they report all_mods, not
/// effectiveMods. Super never translates text and is never added.
pub fn windowsConsumedModsForText(mods: key.Mods, consumed: key.Mods) key.Mods {
    var out = consumed;
    if (mods.shift) out.shift = true;
    if (mods.ctrl and mods.alt) {
        out.ctrl = true;
        out.alt = true;
    }
    return out;
}

/// Windows delivers the C0 byte itself as WM_CHAR text for plain
/// Ctrl+letter (0x04 for the key that types "d"), unlike GTK/macOS which
/// deliver the printable letter. Recover the letter so encoding follows
/// the active layout instead of the scancode's QWERTY position. Plain
/// ctrl only: ctrl+shift keeps its CSI u distinction and AltGr
/// (ctrl+alt) keeps its existing path.
///
/// Backspace (0x0E), Tab (0x0F), Enter (0x1C) and keypad Enter (0xE01C,
/// extended prefix) are excluded: with ctrl held some hosts deliver an
/// in-range C0 byte for them too (Ctrl+Backspace 0x08, Ctrl+Tab 0x09,
/// Ctrl+Enter 0x0A or 0x0D) and they are not letters, so attaching a letter
/// would reroute their encoding. These four are every key that can
/// arrive as 0x01-0x1A with ctrl held besides letters; every other
/// functional key's ctrl translation (0x00, 0x1B, 0x1C-0x1F, 0x7F)
/// falls outside the byte range below. The Ctrl+I and Ctrl+M letters
/// ARE recovered by design and encode as CSI u, matching the text the
/// GTK and macOS apprts attach.
///
/// `unshifted_codepoint` must be ASCII (<= 0x7F): it comes from the
/// pending KeyDown, whose unshifted codepoint reflects the live layout
/// (MapVirtualKeyW). A non-ASCII value means the key's own letter is
/// not a Latin one -- a non-Latin layout (Cyrillic, Greek, ...) where
/// the C0 byte is the Latin letter of the key's position, or a Latin
/// layout with non-ASCII base letters (Turkish). Either way the C0
/// byte is not that layout's letter, and the logical-key fallback
/// already encodes the position byte there, which is what the OS
/// itself delivers (#1451 keeps that behavior).
pub fn windowsCtrlLetter(
    keycode: u32,
    unshifted_codepoint: u32,
    text: []const u8,
    mods: key.Mods,
) ?u21 {
    if (keycode == 0x0E or
        keycode == 0x0F or
        keycode == 0x1C or
        keycode == 0xE01C)
    {
        return null;
    }
    if (unshifted_codepoint > 0x7F) return null;
    if (text.len != 1) return null;
    if (text[0] < 0x01 or text[0] > 0x1A) return null;

    const ctrl_only = comptime (key.Mods{ .ctrl = true }).int();
    if (mods.binding().int() != ctrl_only) return null;

    return @as(u21, text[0]) + 'a' - 1;
}

/// Perform Kitty keyboard protocol encoding of the key event.
fn kitty(
    writer: *std.Io.Writer,
    event: key.KeyEvent,
    opts: Options,
) std.Io.Writer.Error!void {
    // This should never happen but we'll check anyway.
    if (opts.kitty_flags.int() == 0) return try legacy(
        writer,
        event,
        opts,
    );

    // We only processed "press" events unless report events is active
    if (event.action == .release) {
        if (!opts.kitty_flags.report_events) return;

        // Enter, backspace, and tab do not report release events unless "report
        // all" is set
        if (!opts.kitty_flags.report_all) {
            switch (event.key) {
                .enter, .backspace, .tab => return,
                else => {},
            }
        }
    }

    const all_mods = event.mods;
    const effective_mods = event.effectiveMods();
    const binding_mods = effective_mods.binding();

    // Find the entry for this key in the kitty table.
    const entry_: ?KittyEntry = entry: {
        // Functional or predefined keys
        for (kitty_entries) |entry| {
            if (entry.key == event.key) break :entry entry;
        }

        // Otherwise, we use our unicode codepoint from UTF8. We
        // always use the unshifted value.
        if (event.unshifted_codepoint > 0) {
            break :entry .{
                .key = event.key,
                .code = event.unshifted_codepoint,
                .final = 'u',
                .modifier = false,
            };
        }

        break :entry null;
    };

    preprocessing: {
        // When composing, the only keys sent are plain modifiers.
        if (event.composing) {
            if (entry_) |entry| {
                if (entry.modifier) break :preprocessing;
            }

            return;
        }

        // IME confirmation still sends an enter key so if we have enter
        // and UTF8 text we just send it directly since we assume that is
        // what's happening. See legacy()'s similar logic for more details
        // on how to verify this.
        if (event.utf8.len > 0) utf8: {
            switch (event.key) {
                else => {},
                inline .enter, .backspace => |tag| {
                    // See legacy for why we handle this way.
                    if (isControlUtf8(event.utf8)) break :utf8;
                    if (comptime tag == .backspace) return;
                    return try writer.writeAll(event.utf8);
                },
            }
        }

        // If we're reporting all then we always send CSI sequences.
        if (!opts.kitty_flags.report_all) {
            // Quote:
            // The only exceptions are the Enter, Tab and Backspace keys which
            // still generate the same bytes as in legacy mode this is to allow the
            // user to type and execute commands in the shell such as reset after a
            // program that sets this mode crashes without clearing it.
            //
            // Quote ("report all" mode):
            // Note that all keys are reported as escape codes, including Enter,
            // Tab, Backspace etc.
            if (binding_mods.empty()) {
                switch (event.key) {
                    .enter => return try writer.writeByte('\r'),
                    .tab => return try writer.writeByte('\t'),
                    .backspace => return try writer.writeByte(0x7F),
                    else => {},
                }
            }

            // Send plain-text non-modified text directly to the terminal.
            // We don't send release events because those are specially encoded.
            if (event.utf8.len > 0 and
                binding_mods.empty() and
                event.action != .release)
            plain_text: {
                // We only do this for printable characters. We should
                // inspect the real unicode codepoint properties here but
                // the real world issue is usually control characters.
                const view = std.unicode.Utf8View.init(event.utf8) catch {
                    // Invalid UTF-8 so let's fallback to encoding the
                    // key press as if it didn't produce UTF-8 text. I'm
                    // not sure what should happen here according to the spec,
                    // since it doesn't specify this behavior. Presumably
                    // this is a caller bug.
                    break :plain_text;
                };
                var it = view.iterator();
                while (it.nextCodepoint()) |cp| {
                    if (isControl(cp)) break :plain_text;
                }

                return try writer.writeAll(event.utf8);
            }
        }
    }

    const entry = entry_ orelse {
        // No entry found. If we have UTF-8 text this is a pure text event
        // (e.g. composed/IME text), so send it as-is so programs can
        // still receive it. Release events never insert text, same as the
        // plain-text path above.
        if (event.action == .release) return;
        if (event.utf8.len == 0) return;
        return try writer.writeAll(event.utf8);
    };

    // If this is just a modifier we require "report all" to send the sequence.
    if (entry.modifier and !opts.kitty_flags.report_all) return;

    const seq: KittySequence = seq: {
        var seq: KittySequence = .{
            .key = entry.code,
            .final = entry.final,
            .mods = .fromInput(
                event.action,
                event.key,
                all_mods,
            ),
        };

        if (opts.kitty_flags.report_events) {
            seq.event = switch (event.action) {
                .press => .press,
                .release => .release,
                .repeat => .repeat,
            };
        }

        if (opts.kitty_flags.report_alternates) alternates: {
            // Break early if this is a control key
            if (isControl(seq.key)) break :alternates;

            const view = std.unicode.Utf8View.init(event.utf8) catch {
                // Assume invalid UTF-8 means no UTF-8.
                break :alternates;
            };
            var it = view.iterator();

            // If we have a codepoint in our UTF-8 sequence, then we can
            // report the shifted version.
            if (it.nextCodepoint()) |cp1| {
                // Set the first alternate (shifted version)
                if (cp1 != seq.key and seq.mods.shift) seq.alternates[0] = cp1;

                // We want to know if there are additional codepoints because
                // our logic below depends on the utf8 being a single codepoint.
                const has_cp2 = it.nextCodepoint() != null;

                // Set the base layout key. We only report this if this codepoint
                // differs from our pressed key.
                if (event.key.codepoint()) |base| {
                    if (base != seq.key and
                        (cp1 != base and !has_cp2))
                    {
                        seq.alternates[1] = base;
                    }
                }
            } else {
                // No UTF-8 so we can't report a shifted key but we can still
                // report a base layout key.
                if (event.key.codepoint()) |base| {
                    if (base != seq.key) seq.alternates[1] = base;
                }
            }
        }

        if (opts.kitty_flags.report_associated and
            seq.event != .release)
        associated: {
            // Determine if the Alt modifier should be treated as an actual
            // modifier (in which case it prevents associated text) or as
            // the macOS Option key, which does not prevent associated text.
            const alt_prevents_text = if (comptime builtin.target.os.tag == .macos)
                switch (opts.macos_option_as_alt) {
                    .left => all_mods.sides.alt == .left,
                    .right => all_mods.sides.alt == .right,
                    .true => true,
                    .false => false,
                }
            else
                true;

            if (seq.mods.preventsText(alt_prevents_text)) break :associated;

            seq.text = event.utf8;
        }

        break :seq seq;
    };

    return try seq.encode(writer);
}

/// Perform legacy encoding of the key event. "Legacy" in this case
/// is referring to the behavior of traditional terminals, plus
/// xterm's `modifyOtherKeys`, plus Paul Evans's "fixterms" spec.
/// These together combine the legacy protocol because they're all
/// meant to be extensions that do not change any existing behavior
/// and therefore safe to combine.
fn legacy(
    writer: *std.Io.Writer,
    event: key.KeyEvent,
    opts: Options,
) std.Io.Writer.Error!void {
    const all_mods = event.mods;
    const effective_mods = event.effectiveMods();
    const binding_mods = effective_mods.binding();

    // Legacy encoding only does press/repeat
    if (event.action != .press and event.action != .repeat) return;

    // If we're in a dead key state then we never emit a sequence.
    if (event.composing) return;

    // In modify other keys state 3, xterm reports every key, including the
    // unmodified Tab, Enter, Backspace and Escape. The PC-style table below
    // has legacy-byte rows for these four that do not carry the modify
    // state, so its lookup would win over the state 3 report. The modifier
    // number for a key with none held is 1.
    if (opts.modify_other_keys_state_3) state3: {
        var mods = event.mods.binding();
        if (comptime builtin.target.os.tag.isDarwin()) alt: {
            switch (opts.macos_option_as_alt) {
                .false => {},
                .true => break :alt,
                .left => if (event.mods.sides.alt == .left) break :alt,
                .right => if (event.mods.sides.alt == .right) break :alt,
            }
            mods.alt = false;
        }
        if (!mods.empty()) break :state3;

        const codepoint: u21 = switch (event.key) {
            .tab => 9,
            .enter => 13,
            .backspace => 127,
            .escape => 27,
            else => break :state3,
        };
        return try writer.print("\x1B[27;1;{}~", .{codepoint});
    }

    // If we match a PC style function key then that is our result.
    if (pcStyleFunctionKey(
        event.key,
        all_mods,
        opts.cursor_key_application,
        opts.keypad_key_application,
        opts.ignore_keypad_with_numlock,
        // State 3 reports every modified named key exactly as state 2 does,
        // so it takes the same rows here; its unmodified addition is below.
        opts.modify_other_keys_state_2 or opts.modify_other_keys_state_3,
        opts.backarrow_key_mode,
    )) |sequence| pc_style: {
        // If we have UTF-8 text, then we never emit PC style function
        // keys. Many function keys (escape, enter, backspace) have
        // a specific meaning when dead keys are active and so we don't
        // want to send that to the terminal. Examples:
        //
        //   - Japanese: escape clears the dead key state
        //   - Korean: escape commits the dead key state
        //   - Korean: backspace should delete a single preedit char
        //
        if (event.utf8.len > 0) utf8: {
            switch (event.key) {
                else => {},
                inline .backspace, .enter, .escape => |tag| {
                    // We want to ignore control characters. This is because
                    // some apprts (macOS) will send control characters as
                    // UTF-8 encodings and we handle that manually.
                    if (isControlUtf8(event.utf8)) break :utf8;

                    // Backspace encodes nothing because we modified IME.
                    // Enter/escape don't encode the PC-style encoding
                    // because we want to encode committed text.
                    if (comptime tag == .backspace) return;
                    break :pc_style;
                },
            }
        }

        return try writer.writeAll(sequence);
    }

    // In modify other keys state 2, we send the CSI 27 sequence
    // for any char with a modifier. This must happen before converting
    // Ctrl+<char> to a C0 byte because mode 2 encodes those keys, too.
    // State 3 is state 2 plus the keys with no modifier: xterm reports
    // every key, and an unmodified one carries the number 1.
    const utf8 = event.utf8;
    if (opts.modify_other_keys_state_2 or opts.modify_other_keys_state_3) modify_other: {
        const view = std.unicode.Utf8View.init(utf8) catch {
            // Assume invalid UTF-8 means we no UTF-8.
            break :modify_other;
        };
        var it = view.iterator();
        const codepoint = it.nextCodepoint() orelse break :modify_other;

        // We only do this if we have a single codepoint. There shouldn't
        // ever be a multi-codepoint sequence that triggers this.
        if (it.nextCodepoint() != null) break :modify_other;

        // The mods we encode for this are just the binding mods (shift, ctrl,
        // super, alt unless it is actually option).
        const mods = mods: {
            var mods_binding = event.mods.binding();
            if (comptime builtin.target.os.tag.isDarwin()) alt: {
                switch (opts.macos_option_as_alt) {
                    .false => {},
                    .true => break :alt,
                    .left => if (event.mods.sides.alt == .left) break :alt,
                    .right => if (event.mods.sides.alt == .right) break :alt,
                }
                mods_binding.alt = false;
            }
            break :mods mods_binding;
        };

        // This copies xterm's `ModifyOtherKeys` function that returns
        // whether modify other keys should be encoded for the given
        // input.
        const should_modify = should_modify: {
            // xterm IsControlInput
            if (codepoint >= 0x40 and codepoint <= 0x7F)
                break :should_modify true;

            // If we have anything other than shift pressed, encode.
            var mods_no_shift = mods;
            mods_no_shift.shift = false;
            if (!mods_no_shift.empty()) break :should_modify true;

            // We only have shift pressed. We only allow space.
            if (codepoint == ' ') break :should_modify true;

            // This logic isn't complete but I don't fully understand
            // the rest so I'm going to wait until we can have a
            // reasonable test scenario.
            break :should_modify false;
        };

        if (should_modify) {
            for (function_keys.modifiers, 2..) |modset, code| {
                if (!mods.equal(modset)) continue;
                return try writer.print(
                    "\x1B[27;{};{}~",
                    .{ code, codepoint },
                );
            }

            // No entry matched: the key has no modifier in the table. State 3
            // reports it with the number 1, which is state 2's whole addition.
            if (opts.modify_other_keys_state_3 and mods.empty()) {
                return try writer.print(
                    "\x1B[27;1;{}~",
                    .{codepoint},
                );
            }
        }
    }

    // If we match a control sequence, we output that directly. For
    // ctrlSeq we have to use all mods because we want it to only
    // match ctrl+<char>.
    if (ctrlSeq(
        event.key,
        event.utf8,
        event.unshifted_codepoint,
        all_mods,
    )) |char| {
        // C0 sequences support alt-as-esc prefixing.
        if (binding_mods.alt) {
            try writer.writeByte(0x1B);
            try writer.writeByte(char);
            return;
        }

        try writer.writeByte(char);
        return;
    }

    // If we have no UTF8 text then the only possibility is the
    // alt-prefix handling of unshifted codepoints... so we process that.
    if (utf8.len == 0) {
        _ = try legacyAltPrefix(
            writer,
            event,
            binding_mods,
            all_mods,
            opts,
        );
        return;
    }

    // Let's see if we should apply fixterms to this codepoint.
    // At this stage of key processing, we only need to apply fixterms
    // to unicode codepoints if we have ctrl set.
    if (event.mods.ctrl) csiu: {
        // Important: we want to use the original mods here, not the
        // effective mods. The fixterms spec states the shifted chars
        // should be sent uppercase but Kitty changes that behavior
        // so we'll send all the mods.
        const csi_u_mods, const char = mods: {
            var mods = CsiUMods.fromInput(event.mods);

            // Get our codepoint. If we have more than one codepoint this
            // can't be valid CSIu.
            const view = std.unicode.Utf8View.init(event.utf8) catch break :csiu;
            var it = view.iterator();
            var char = it.nextCodepoint() orelse break :csiu;
            if (it.nextCodepoint() != null) break :csiu;

            // If our character is A to Z and we have shift set, then
            // we lowercase it. This is a Kitty-specific behavior that
            // we choose to follow and diverge from the fixterms spec.
            // This makes it easier for programs to detect shifted letters
            // for keybindings and is not just theoretical but used by
            // real programs.
            if (char >= 'A' and char <= 'Z' and mods.shift) {
                // We want to rely on apprt to send us the correct
                // unshifted codepoint...
                char = @intCast(std.ascii.toLower(@intCast(char)));
            }

            // If our unshifted codepoint is identical to the shifted
            // then we consider shift. Otherwise, we do not because the
            // shift key was used to obtain the character. This is specified
            // by fixterms.
            if (event.unshifted_codepoint != char) {
                mods.shift = false;
            }

            break :mods .{ mods, char };
        };
        return try writer.print(
            "\x1B[{};{}u",
            .{ char, csi_u_mods.seqInt() },
        );
    }

    // If we have alt-pressed and alt-esc-prefix is enabled, then
    // we need to prefix the utf8 sequence with an esc.
    if (try legacyAltPrefix(
        writer,
        event,
        binding_mods,
        all_mods,
        opts,
    )) return;

    // If we are on macOS, command+keys do not encode text. It isn't
    // typical for command+keys on macOS to ever encode text. They
    // don't in native text inputs (i.e. TextEdit) and they also don't
    // in other native terminals (Terminal.app officially but also
    // iTerm2).
    //
    // For Linux, we continue to encode text because it is typical.
    // For example on Gnome Console Super+b will encode a "b" character
    // with legacy encoding.
    if ((comptime builtin.target.os.tag == .macos) and all_mods.super) {
        return;
    }

    return try writer.writeAll(utf8);
}

fn legacyAltPrefix(
    writer: *std.Io.Writer,
    event: key.KeyEvent,
    binding_mods: key.Mods,
    mods: key.Mods,
    opts: Options,
) std.Io.Writer.Error!bool {
    // This only takes effect with alt pressed
    if (!binding_mods.alt or !opts.alt_esc_prefix) return false;

    // On macOS, we only handle option like alt in certain
    // circumstances. Otherwise, macOS does a unicode translation
    // and we allow that to happen.
    if (comptime builtin.target.os.tag == .macos) {
        switch (opts.macos_option_as_alt) {
            .false => return false,
            .left => if (mods.sides.alt == .right) return false,
            .right => if (mods.sides.alt == .left) return false,
            .true => {},
        }
    }

    // A single byte is already the exact text we want to prefix. In
    // particular, this preserves shifted ASCII punctuation.
    const utf8 = event.utf8;
    if (utf8.len == 1) {
        try writer.writeByte(0x1B);
        try writer.writeAll(utf8);
        return true;
    }

    var unshifted_buf: [4]u8 = undefined;
    const value: []const u8 = value: {
        // On macOS, Option may translate the text into a different Unicode
        // value. When Option is configured as Alt, use the physical key's
        // unshifted codepoint just as the single-byte implementation did.
        if (comptime builtin.target.os.tag == .macos) {
            if (event.unshifted_codepoint > 0) {
                const len = std.unicode.utf8Encode(
                    event.unshifted_codepoint,
                    &unshifted_buf,
                ) catch return false;
                break :value unshifted_buf[0..len];
            }
        }

        // Outside of the macOS translation case, prefix the complete UTF-8
        // text rather than truncating it to a single byte.
        if (utf8.len > 0) break :value utf8;

        // Frontends may omit UTF-8 while still supplying the physical key's
        // unshifted codepoint. Encode the complete scalar in that case.
        if (event.unshifted_codepoint > 0) {
            const len = std.unicode.utf8Encode(
                event.unshifted_codepoint,
                &unshifted_buf,
            ) catch return false;
            break :value unshifted_buf[0..len];
        }

        return false;
    };

    try writer.writeByte(0x1B);
    try writer.writeAll(value);
    return true;
}

/// A helper to memcpy a src value to a buffer and return the result.
fn copyToBuf(buf: []u8, src: []const u8) ![]const u8 {
    if (src.len > buf.len) return error.OutOfMemory;
    const result = buf[0..src.len];
    @memcpy(result, src);
    return result;
}

/// Determines whether the key should be encoded in the xterm
/// "PC-style Function Key" syntax (roughly). This is a hardcoded
/// table of keys and modifiers that result in a specific sequence.
fn pcStyleFunctionKey(
    keyval: key.Key,
    mods: key.Mods,
    cursor_key_application: bool,
    keypad_key_application_req: bool,
    ignore_keypad_with_numlock: bool,
    modify_other_keys: bool, // True if state 2
    backarrow_key_mode: bool,
) ?[]const u8 {
    // We only want binding-sensitive mods because lock keys
    // and directional modifiers (left/right) don't matter for
    // pc-style function keys.
    const mods_int = mods.binding().int();

    // Keypad application keymode isn't super straightforward.
    // On xterm, in VT220 mode, numlock alone is enough to trigger
    // application mode. But in more modern modes, numlock is
    // ignored by default via mode 1035 (default true). If mode
    // 1035 is on, we always are in numerical keypad mode. If
    // mode 1035 is off, we are in application mode if the
    // proper numlock state is pressed. The numlock state is implicitly
    // determined based on the keycode sent (i.e. 1 with numlock
    // on will be kp_end).
    const keypad_key_application = keypad: {
        // If we're ignoring keypad then this is always false.
        // In other words, we're always in numerical keypad mode.
        if (ignore_keypad_with_numlock) break :keypad false;

        // If we're not ignoring then we enable the desired state.
        break :keypad keypad_key_application_req;
    };

    for (function_keys.keys.get(keyval)) |entry| {
        switch (entry.cursor) {
            .any => {},
            .normal => if (cursor_key_application) continue,
            .application => if (!cursor_key_application) continue,
        }

        switch (entry.keypad) {
            .any => {},
            .normal => if (keypad_key_application) continue,
            .application => if (!keypad_key_application) continue,
        }

        switch (entry.modify_other_keys) {
            .any => {},
            .set => if (modify_other_keys) continue,
            .set_other => if (!modify_other_keys) continue,
        }

        const entry_mods_int = entry.mods.int();
        if (entry_mods_int == 0) {
            if (mods_int != 0 and !entry.mods_empty_is_any) continue;
            // mods are either empty, or empty means any so we allow it.
        } else if (entry_mods_int != mods_int) {
            // any set mods require an exact match
            continue;
        }

        if (backarrow_key_mode)
            if (entry.sequence_decbkm) |sequence|
                return sequence;

        return entry.sequence;
    }

    return null;
}

/// Returns the C0 byte for the key event if it should be used.
/// This converts a key event into the expected terminal behavior
/// such as Ctrl+C turning into 0x03, amongst many other translations.
///
/// This will return null if the key event should not be converted
/// into a C0 byte. There are many cases for this and you should read
/// the source code to understand them.
fn ctrlSeq(
    logical_key: key.Key,
    utf8: []const u8,
    unshifted_codepoint: u21,
    mods: key.Mods,
) ?u8 {
    const ctrl_only = comptime (key.Mods{ .ctrl = true }).int();

    // If ctrl is not pressed then we never do anything.
    if (!mods.ctrl) return null;

    const char, const unset_mods = unset_mods: {
        // We need to only get binding modifiers so we strip lock
        // keys, sides, etc.
        var unset_mods = mods.binding();

        // Remove alt from our modifiers because it does not impact whether
        // we are generating a ctrl sequence and we handle the ESC-prefix
        // logic separately.
        unset_mods.alt = false;

        var char: u8 = char: {
            // If we have exactly one UTF8 byte, we assume that is the
            // character we want to convert to a C0 byte.
            if (utf8.len == 1) break :char utf8[0];

            // If we have a logical key that maps to a single byte
            // printable character, we use that. History to explain this:
            // this was added to support cyrillic keyboard layouts such
            // as Russian and Mongolian. These layouts have a `c` key that
            // maps to U+0441 (cyrillic small letter "c") but every
            // terminal I've tested encodes this as ctrl+c.
            if (logical_key.codepoint()) |cp| {
                if (std.math.cast(u8, cp)) |byte| {
                    // For this specific case, we only map to the key if
                    // we have exactly ctrl pressed. This is because shift
                    // would modify the key and we don't know how to do that
                    // properly here (don't have the layout). And we want
                    // to encode shift as CSIu.
                    if (unset_mods.int() != ctrl_only) return null;
                    break :char byte;
                }
            }

            // Otherwise we don't have a character to convert that
            // we can reliably map to a C0 byte.
            return null;
        };

        // Remove shift if we have something outside of the US letter
        // range. This is so that characters such as `ctrl+shift+-`
        // generate the correct ctrl-seq (used by emacs).
        if (unset_mods.shift and (char < 'A' or char > 'Z')) shift: {
            // Special case for fixterms awkward case as specified.
            if (char == '@') break :shift;
            unset_mods.shift = false;
        }

        // If the character is uppercase, we convert it to lowercase. We
        // rely on the unshifted codepoint to do this. This handles
        // the scenario where we have caps lock pressed. Note that
        // shifted characters are handled above, if we are just pressing
        // shift then the ctrl-only check will fail later and we won't
        // ctrl-seq encode.
        if (char >= 'A' and char <= 'Z' and unshifted_codepoint > 0) {
            if (std.math.cast(u8, unshifted_codepoint)) |byte| {
                char = byte;
            }
        }

        // An additional note on caps lock and shift interaction.
        // If we have caps lock set and an ASCII letter is pressed,
        // we lowercase it (above). If we have only control pressed,
        // we process it as a ctrl seq. For example ctrl+M with caps
        // lock but no shift will encode as 0x0D.
        //
        // But, if you press ctrl+shift+m, this will not encode as a
        // ctrl-seq and falls through to CSIu encoding. This lets programs
        // detect the difference between ctrl+M and ctrl+shift+M. This
        // diverges from the fixterms "spec" and most terminals. This
        // only matches Kitty in behavior. But I believe this is a
        // justified divergence because it's a useful distinction.

        break :unset_mods .{ char, unset_mods };
    };

    // After unsetting, we only continue if we have ONLY control set.
    if (unset_mods.int() != ctrl_only) return null;

    // From Kitty's key encoding logic. I tried to discern the exact
    // behavior across different terminals but it's not clear, so I'm
    // just going to repeat what Kitty does.
    return switch (char) {
        ' ' => 0,
        '/' => 31,
        '0' => 48,
        '1' => 49,
        '2' => 0,
        '3' => 27,
        '4' => 28,
        '5' => 29,
        '6' => 30,
        '7' => 31,
        '8' => 127,
        '9' => 57,
        '?' => 127,
        '@' => 0,
        '\\' => 28,
        ']' => 29,
        '^' => 30,
        '_' => 31,
        'a' => 1,
        'b' => 2,
        'c' => 3,
        'd' => 4,
        'e' => 5,
        'f' => 6,
        'g' => 7,
        'h' => 8,
        'j' => 10,
        'k' => 11,
        'l' => 12,
        'n' => 14,
        'o' => 15,
        'p' => 16,
        'q' => 17,
        'r' => 18,
        's' => 19,
        't' => 20,
        'u' => 21,
        'v' => 22,
        'w' => 23,
        'x' => 24,
        'y' => 25,
        'z' => 26,
        '~' => 30,

        // These are purposely NOT handled here because of the fixterms
        // specification: https://www.leonerd.org.uk/hacks/fixterms/
        // These are processed as CSI u.
        // 'i' => 0x09,
        // 'm' => 0x0D,
        // '[' => 0x1B,

        else => null,
    };
}

/// Returns true if this is an ASCII control character, matches libc implementation.
fn isControl(cp: u21) bool {
    return cp < 0x20 or cp == 0x7F;
}

/// Returns true if this string is comprised of a single
/// control character. This returns false for multi-byte strings.
fn isControlUtf8(str: []const u8) bool {
    return str.len == 1 and isControl(@intCast(str[0]));
}

/// This is the bitmask for fixterm CSI u modifiers.
const CsiUMods = packed struct(u3) {
    shift: bool = false,
    alt: bool = false,
    ctrl: bool = false,

    /// Convert an input mods value into the CSI u mods value.
    pub fn fromInput(mods: key.Mods) CsiUMods {
        return .{
            .shift = mods.shift,
            .alt = mods.alt,
            .ctrl = mods.ctrl,
        };
    }

    /// Returns the raw int value of this packed struct.
    pub fn int(self: CsiUMods) u3 {
        return @bitCast(self);
    }

    /// Returns the integer value sent as part of the CSI u sequence.
    /// This adds 1 to the bitmask value as described in the spec.
    pub fn seqInt(self: CsiUMods) u4 {
        const raw: u4 = @intCast(self.int());
        return raw + 1;
    }

    test "modifier sequence values" {
        // This is all sort of trivially seen by looking at the code but
        // we want to make sure we never regress this.
        var mods: CsiUMods = .{};
        try testing.expectEqual(@as(u4, 1), mods.seqInt());

        mods = .{ .shift = true };
        try testing.expectEqual(@as(u4, 2), mods.seqInt());

        mods = .{ .alt = true };
        try testing.expectEqual(@as(u4, 3), mods.seqInt());

        mods = .{ .ctrl = true };
        try testing.expectEqual(@as(u4, 5), mods.seqInt());

        mods = .{ .alt = true, .shift = true };
        try testing.expectEqual(@as(u4, 4), mods.seqInt());

        mods = .{ .ctrl = true, .shift = true };
        try testing.expectEqual(@as(u4, 6), mods.seqInt());

        mods = .{ .alt = true, .ctrl = true };
        try testing.expectEqual(@as(u4, 7), mods.seqInt());

        mods = .{ .alt = true, .ctrl = true, .shift = true };
        try testing.expectEqual(@as(u4, 8), mods.seqInt());
    }
};

/// This is the bitfields for Kitty modifiers.
const KittyMods = packed struct(u8) {
    shift: bool = false,
    alt: bool = false,
    ctrl: bool = false,
    super: bool = false,
    hyper: bool = false,
    meta: bool = false,
    caps_lock: bool = false,
    num_lock: bool = false,

    /// Convert an input mods value into the CSI u mods value.
    pub fn fromInput(
        action: key.Action,
        k: key.Key,
        mods: key.Mods,
    ) KittyMods {
        _ = action;
        _ = k;
        return .{
            .shift = mods.shift,
            .alt = mods.alt,
            .ctrl = mods.ctrl,
            .super = mods.super,
            .caps_lock = mods.caps_lock,
            .num_lock = mods.num_lock,
        };
    }

    /// Returns true if the modifiers prevent printable text.
    ///
    /// The alt_prevents_text parameter determines whether or not the Alt
    /// modifier prevents printable text. On Linux, this is always true. On
    /// macOS, this is only true if macos-option-as-alt is set.
    pub fn preventsText(self: KittyMods, alt_prevents_text: bool) bool {
        return (self.alt and alt_prevents_text) or
            self.ctrl or
            self.super or
            self.hyper or
            self.meta;
    }

    /// Returns the raw int value of this packed struct.
    pub fn int(self: KittyMods) u8 {
        return @bitCast(self);
    }

    /// Returns the integer value sent as part of the Kitty sequence.
    /// This adds 1 to the bitmask value as described in the spec.
    pub fn seqInt(self: KittyMods) u9 {
        const raw: u9 = @intCast(self.int());
        return raw + 1;
    }

    test "modifier sequence values" {
        // This is all sort of trivially seen by looking at the code but
        // we want to make sure we never regress this.
        var mods: KittyMods = .{};
        try testing.expectEqual(@as(u9, 1), mods.seqInt());

        mods = .{ .shift = true };
        try testing.expectEqual(@as(u9, 2), mods.seqInt());

        mods = .{ .alt = true };
        try testing.expectEqual(@as(u9, 3), mods.seqInt());

        mods = .{ .ctrl = true };
        try testing.expectEqual(@as(u9, 5), mods.seqInt());

        mods = .{ .alt = true, .shift = true };
        try testing.expectEqual(@as(u9, 4), mods.seqInt());

        mods = .{ .ctrl = true, .shift = true };
        try testing.expectEqual(@as(u9, 6), mods.seqInt());

        mods = .{ .alt = true, .ctrl = true };
        try testing.expectEqual(@as(u9, 7), mods.seqInt());

        mods = .{ .alt = true, .ctrl = true, .shift = true };
        try testing.expectEqual(@as(u9, 8), mods.seqInt());
    }
};

/// Represents a kitty key sequence and has helpers for encoding it.
/// The sequence from the Kitty specification:
///
/// CSI unicode-key-code:alternate-key-codes ; modifiers:event-type ; text-as-codepoints u
const KittySequence = struct {
    key: u21,
    final: u8,
    mods: KittyMods = .{},
    event: Event = .none,
    alternates: [2]?u21 = .{ null, null },
    text: []const u8 = "",

    /// Values for the event code (see "event-type" in above comment).
    /// Press is the default and is omitted from the encoded sequence;
    /// repeat (2) and release (3) are emitted as ":N" after the modifier
    /// field. See encodeFull below.
    const Event = enum(u2) {
        none = 0,
        press = 1,
        repeat = 2,
        release = 3,
    };

    pub fn encode(
        self: KittySequence,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        if (self.final == 'u' or self.final == '~') return try self.encodeFull(writer);
        return try self.encodeSpecial(writer);
    }

    fn encodeFull(
        self: KittySequence,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        // Key section
        try writer.print("\x1B[{d}", .{self.key});
        // Write our alternates
        if (self.alternates[0]) |shifted| try writer.print(":{d}", .{shifted});
        if (self.alternates[1]) |base| {
            if (self.alternates[0] == null) {
                try writer.print("::{d}", .{base});
            } else {
                try writer.print(":{d}", .{base});
            }
        }

        // Mods and events section
        const mods = self.mods.seqInt();
        var emit_prior = false;
        if (self.event != .none and self.event != .press) {
            try writer.print(
                ";{d}:{d}",
                .{ mods, @backingInt(self.event) },
            );
            emit_prior = true;
        } else if (mods > 1) {
            try writer.print(";{d}", .{mods});
            emit_prior = true;
        }

        // Text section
        if (self.text.len > 0) text: {
            const view = std.unicode.Utf8View.init(self.text) catch {
                // Assume invalid UTF-8 means we have no text.
                break :text;
            };
            var it = view.iterator();
            var count: usize = 0;
            while (it.nextCodepoint()) |cp| {
                // If the codepoint is non-printable ASCII character, skip.
                if (isControl(cp)) continue;

                // We need to add our ";". We need to add two if we didn't emit
                // the modifier section. We only do this initially.
                if (count == 0) {
                    if (!emit_prior) try writer.writeByte(';');
                    try writer.writeByte(';');
                } else {
                    try writer.writeByte(':');
                }

                try writer.print("{d}", .{cp});
                count += 1;
            }
        }

        try writer.print("{c}", .{self.final});
    }

    fn encodeSpecial(
        self: KittySequence,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        const mods = self.mods.seqInt();
        if (self.event != .none) {
            return try writer.print("\x1B[1;{d}:{d}{c}", .{
                mods,
                @backingInt(self.event),
                self.final,
            });
        }

        if (mods > 1) {
            return try writer.print("\x1B[1;{d}{c}", .{
                mods,
                self.final,
            });
        }

        return try writer.print("\x1B[{c}", .{self.final});
    }
};

test "KittySequence: backspace" {
    var buf: [128]u8 = undefined;

    // Plain
    {
        var writer: std.Io.Writer = .fixed(&buf);
        var seq: KittySequence = .{ .key = 127, .final = 'u' };
        try seq.encode(&writer);
        try testing.expectEqualStrings("\x1B[127u", writer.buffered());
    }

    // Release event
    {
        var writer: std.Io.Writer = .fixed(&buf);
        var seq: KittySequence = .{ .key = 127, .final = 'u', .event = .release };
        try seq.encode(&writer);
        try testing.expectEqualStrings("\x1B[127;1:3u", writer.buffered());
    }

    // Shift
    {
        var writer: std.Io.Writer = .fixed(&buf);
        var seq: KittySequence = .{
            .key = 127,
            .final = 'u',
            .mods = .{ .shift = true },
        };
        try seq.encode(&writer);
        try testing.expectEqualStrings("\x1B[127;2u", writer.buffered());
    }
}

test "KittySequence: text" {
    var buf: [128]u8 = undefined;

    // Plain
    {
        var writer: std.Io.Writer = .fixed(&buf);
        var seq: KittySequence = .{
            .key = 127,
            .final = 'u',
            .text = "A",
        };
        try seq.encode(&writer);
        try testing.expectEqualStrings("\x1B[127;;65u", writer.buffered());
    }

    // Release
    {
        var writer: std.Io.Writer = .fixed(&buf);
        var seq: KittySequence = .{
            .key = 127,
            .final = 'u',
            .event = .release,
            .text = "A",
        };
        try seq.encode(&writer);
        try testing.expectEqualStrings("\x1B[127;1:3;65u", writer.buffered());
    }

    // Shift
    {
        var writer: std.Io.Writer = .fixed(&buf);
        var seq: KittySequence = .{
            .key = 127,
            .final = 'u',
            .mods = .{ .shift = true },
            .text = "A",
        };
        try seq.encode(&writer);
        try testing.expectEqualStrings("\x1B[127;2;65u", writer.buffered());
    }
}
//
test "KittySequence: text with control characters" {
    var buf: [128]u8 = undefined;

    // By itself
    {
        var writer: std.Io.Writer = .fixed(&buf);
        var seq: KittySequence = .{
            .key = 127,
            .final = 'u',
            .text = "\n",
        };
        try seq.encode(&writer);
        try testing.expectEqualStrings("\x1b[127u", writer.buffered());
    }

    // With other printables
    {
        var writer: std.Io.Writer = .fixed(&buf);
        var seq: KittySequence = .{
            .key = 127,
            .final = 'u',
            .text = "A\n",
        };
        try seq.encode(&writer);
        try testing.expectEqualStrings("\x1b[127;;65u", writer.buffered());
    }
}
//
test "KittySequence: special no mods" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    var seq: KittySequence = .{ .key = 1, .final = 'A' };
    try seq.encode(&writer);
    try testing.expectEqualStrings("\x1B[A", writer.buffered());
}

test "KittySequence: special mods only" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    var seq: KittySequence = .{ .key = 1, .final = 'A', .mods = .{ .shift = true } };
    try seq.encode(&writer);
    try testing.expectEqualStrings("\x1B[1;2A", writer.buffered());
}

test "KittySequence: special mods and event" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    var seq: KittySequence = .{
        .key = 1,
        .final = 'A',
        .event = .release,
        .mods = .{ .shift = true },
    };
    try seq.encode(&writer);
    try testing.expectEqualStrings("\x1B[1;2:3A", writer.buffered());
}

test "kitty: plain text" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .key_a,
        .mods = .{},
        .utf8 = "abcd",
    }, .{
        .kitty_flags = .{ .disambiguate = true },
    });
    try testing.expectEqualStrings("abcd", writer.buffered());
}

test "kitty: repeat with just disambiguate" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .key_a,
        .action = .repeat,
        .mods = .{},
        .utf8 = "a",
    }, .{
        .kitty_flags = .{ .disambiguate = true },
    });
    try testing.expectEqualStrings("a", writer.buffered());
}
//
test "kitty: enter, backspace, tab" {
    var buf: [128]u8 = undefined;
    {
        var writer: std.Io.Writer = .fixed(&buf);
        try kitty(&writer, .{ .key = .enter, .mods = .{}, .utf8 = "" }, .{
            .kitty_flags = .{ .disambiguate = true },
        });
        try testing.expectEqualStrings("\r", writer.buffered());
    }
    {
        // DECBKM reset
        var writer: std.Io.Writer = .fixed(&buf);
        try kitty(&writer, .{ .key = .backspace, .mods = .{}, .utf8 = "" }, .{
            .kitty_flags = .{ .disambiguate = true },
            .backarrow_key_mode = false,
        });
        try testing.expectEqualStrings("\x7f", writer.buffered());
    }
    {
        // DECBKM set (Kitty does not support DECBKM so there should be no change)
        var writer: std.Io.Writer = .fixed(&buf);
        try kitty(&writer, .{ .key = .backspace, .mods = .{}, .utf8 = "" }, .{
            .kitty_flags = .{ .disambiguate = true },
            .backarrow_key_mode = true,
        });
        try testing.expectEqualStrings("\x7f", writer.buffered());
    }
    {
        var writer: std.Io.Writer = .fixed(&buf);
        try kitty(&writer, .{ .key = .tab, .mods = .{}, .utf8 = "" }, .{
            .kitty_flags = .{ .disambiguate = true },
        });
        try testing.expectEqualStrings("\t", writer.buffered());
    }

    // No release events if "report_all" is not set
    {
        var writer: std.Io.Writer = .fixed(&buf);
        try kitty(&writer, .{ .action = .release, .key = .enter, .mods = .{}, .utf8 = "" }, .{
            .kitty_flags = .{ .disambiguate = true, .report_events = true },
        });
        try testing.expectEqualStrings("", writer.buffered());
    }
    {
        var writer: std.Io.Writer = .fixed(&buf);
        try kitty(&writer, .{ .action = .release, .key = .backspace, .mods = .{}, .utf8 = "" }, .{
            .kitty_flags = .{ .disambiguate = true, .report_events = true },
        });
        try testing.expectEqualStrings("", writer.buffered());
    }
    {
        var writer: std.Io.Writer = .fixed(&buf);
        try kitty(&writer, .{ .action = .release, .key = .tab, .mods = .{}, .utf8 = "" }, .{
            .kitty_flags = .{ .disambiguate = true, .report_events = true },
        });
        try testing.expectEqualStrings("", writer.buffered());
    }

    // Release events if "report_all" is set
    {
        var writer: std.Io.Writer = .fixed(&buf);
        try kitty(&writer, .{ .action = .release, .key = .enter, .mods = .{}, .utf8 = "" }, .{
            .kitty_flags = .{
                .disambiguate = true,
                .report_events = true,
                .report_all = true,
            },
        });
        try testing.expectEqualStrings("\x1b[13;1:3u", writer.buffered());
    }
    {
        var writer: std.Io.Writer = .fixed(&buf);
        try kitty(&writer, .{ .action = .release, .key = .backspace, .mods = .{}, .utf8 = "" }, .{
            .kitty_flags = .{
                .disambiguate = true,
                .report_events = true,
                .report_all = true,
            },
        });
        try testing.expectEqualStrings("\x1b[127;1:3u", writer.buffered());
    }
    {
        var writer: std.Io.Writer = .fixed(&buf);
        try kitty(&writer, .{ .action = .release, .key = .tab, .mods = .{}, .utf8 = "" }, .{
            .kitty_flags = .{
                .disambiguate = true,
                .report_events = true,
                .report_all = true,
            },
        });
        try testing.expectEqualStrings("\x1b[9;1:3u", writer.buffered());
    }
}

test "kitty: shift+backspace emits CSI u" {
    // Backspace with shift modifier should emit CSI u sequence, not raw 0x7F.
    // This is important for programs that want to distinguish shift+backspace.
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .backspace,
        .mods = .{ .shift = true },
        .utf8 = "",
    }, .{
        .kitty_flags = .{ .disambiguate = true },
    });
    try testing.expectEqualStrings("\x1b[127;2u", writer.buffered());
}

test "kitty: alt+backspace emits CSI u" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .backspace,
        .mods = .{ .alt = true },
        // macOS may mark Option as consumed while translating the key. With
        // no attached control text, all modifiers must remain effective.
        .consumed_mods = .{ .alt = true },
        .utf8 = "",
    }, .{
        .kitty_flags = .{ .disambiguate = true },
    });
    try testing.expectEqualStrings("\x1b[127;3u", writer.buffered());
}

test "kitty: shift+enter emits CSI u" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .enter,
        .mods = .{ .shift = true },
        .utf8 = "",
    }, .{
        .kitty_flags = .{ .disambiguate = true },
    });
    try testing.expectEqualStrings("\x1b[13;2u", writer.buffered());
}

test "kitty: shift+tab emits CSI u" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .tab,
        .mods = .{ .shift = true },
        .utf8 = "",
    }, .{
        .kitty_flags = .{ .disambiguate = true },
    });
    try testing.expectEqualStrings("\x1b[9;2u", writer.buffered());
}

test "kitty: enter with all flags" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{ .key = .enter, .mods = .{}, .utf8 = "" }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_events = true,
            .report_alternates = true,
            .report_all = true,
            .report_associated = true,
        },
    });
    const actual = writer.buffered();
    try testing.expectEqualStrings("[13u", actual[1..]);
}
//
test "kitty: ctrl with all flags" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{ .key = .control_left, .mods = .{ .ctrl = true }, .utf8 = "" }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_events = true,
            .report_alternates = true,
            .report_all = true,
            .report_associated = true,
        },
    });
    const actual = writer.buffered();
    try testing.expectEqualStrings("[57442;5u", actual[1..]);
}

test "kitty: ctrl release with ctrl mod set" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .action = .release,
        .key = .control_left,
        .mods = .{ .ctrl = true },
        .utf8 = "",
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_events = true,
            .report_alternates = true,
            .report_all = true,
            .report_associated = true,
        },
    });
    const actual = writer.buffered();
    try testing.expectEqualStrings("[57442;5:3u", actual[1..]);
}

test "kitty: delete" {
    var buf: [128]u8 = undefined;
    {
        var writer: std.Io.Writer = .fixed(&buf);
        try kitty(&writer, .{ .key = .delete, .mods = .{}, .utf8 = "\x7F" }, .{
            .kitty_flags = .{ .disambiguate = true },
        });
        try testing.expectEqualStrings("\x1b[3~", writer.buffered());
    }
}

test "kitty: composing with no modifier" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .key_a,
        .mods = .{ .shift = true },
        .composing = true,
    }, .{
        .kitty_flags = .{ .disambiguate = true },
    });
    try testing.expectEqualStrings("", writer.buffered());
}

test "kitty: composing with modifier" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .shift_left,
        .mods = .{ .shift = true },
        .composing = true,
    }, .{
        .kitty_flags = .{ .disambiguate = true, .report_all = true },
    });
    try testing.expectEqualStrings("\x1b[57441;2u", writer.buffered());
}

test "kitty: composed text with report all" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .unidentified,
        .mods = .{},
        .utf8 = "\xc3\xbb", // û
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_events = true,
            .report_alternates = true,
            .report_all = true,
            .report_associated = true,
        },
    });
    try testing.expectEqualStrings("\xc3\xbb", writer.buffered());
}

// A key whose base (unshifted) keysym is a dead key has no unshifted
// codepoint, so it has no kitty entry and falls back to writing the text
// directly. That must not happen on release or the text is inserted twice.
test "kitty: text fallback on release" {
    for ([_]bool{ false, true }) |report_all| {
        var buf: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        try kitty(&writer, .{
            .action = .release,
            .key = .unidentified,
            .mods = .{ .shift = true },
            .utf8 = "!",
        }, .{
            .kitty_flags = .{
                .disambiguate = true,
                .report_events = true,
                .report_alternates = true,
                .report_all = report_all,
                .report_associated = true,
            },
        });
        try testing.expectEqualStrings("", writer.buffered());
    }
}

test "kitty: text fallback on repeat" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .action = .repeat,
        .key = .unidentified,
        .mods = .{ .shift = true },
        .utf8 = "!",
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_events = true,
            .report_alternates = true,
            .report_associated = true,
        },
    });
    try testing.expectEqualStrings("!", writer.buffered());
}

test "kitty: shift+a on US keyboard" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .key_a,
        .mods = .{ .shift = true },
        .utf8 = "A",
        .unshifted_codepoint = 97, // lowercase A
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_alternates = true,
        },
    });
    try testing.expectEqualStrings("\x1b[97:65;2u", writer.buffered());
}

test "kitty: matching unshifted codepoint" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .key_a,
        .mods = .{ .shift = true },
        .utf8 = "A",
        .unshifted_codepoint = 65,
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_alternates = true,
        },
    });
    // WARNING: This is not a valid encoding. This is a hypothetical encoding
    // just to test that our logic is correct around matching unshifted
    // codepoints. We get an alternate here because the unshifted_codepoint does
    // not match the base key
    try testing.expectEqualStrings("\x1b[65::97;2u", writer.buffered());
}

test "kitty: report alternates with caps" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .key_j,
        .mods = .{ .caps_lock = true },
        .utf8 = "J",
        .unshifted_codepoint = 106,
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_all = true,
            .report_alternates = true,
            .report_associated = true,
        },
    });
    try testing.expectEqualStrings("\x1b[106;65;74u", writer.buffered());
}

test "kitty: report alternates colon (shift+';')" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .semicolon,
        .mods = .{ .shift = true },
        .utf8 = ":",
        .unshifted_codepoint = ';',
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_all = true,
            .report_alternates = true,
            .report_associated = true,
        },
    });
    try testing.expectEqualStrings("\x1b[59:58;2;58u", writer.buffered());
}

test "kitty: consumed shift sends the text without report-all" {
    // The apprt contract for a shifted text key: the shift the layout
    // consumed producing the text is reported in consumed_mods (GTK
    // reads it from xkb, macOS derives it from the translation
    // modifiers, the Windows embedded runtime derives it when the text
    // attaches). Under flags carrying everything but report-all -
    // disambiguate, event types, alternates - the key's text is
    // unambiguous, so it must go out as text. A CSI u carrying the
    // unshifted base is decoded back as the unshifted key by
    // applications that ignore the shifted alternate (Neovim reads
    // Shift+; as ';', #1253).
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .semicolon,
        .mods = .{ .shift = true },
        .consumed_mods = .{ .shift = true },
        .utf8 = ":",
        .unshifted_codepoint = ';',
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_events = true,
            .report_alternates = true,
        },
    });
    try testing.expectEqualStrings(":", writer.buffered());

    // The same key under report-all stays an encoding, by request.
    var buf2: [128]u8 = undefined;
    var writer2: std.Io.Writer = .fixed(&buf2);
    try kitty(&writer2, .{
        .key = .semicolon,
        .mods = .{ .shift = true },
        .consumed_mods = .{ .shift = true },
        .utf8 = ":",
        .unshifted_codepoint = ';',
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_events = true,
            .report_alternates = true,
            .report_all = true,
        },
    });
    try testing.expectEqualStrings("\x1b[59:58;2u", writer2.buffered());
}

test "kitty: AltGr ctrl+alt text key sends the text without report-all" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    // German layout: AltGr+q types '@'. Windows reports the physical
    // AltGr as left ctrl plus right alt, and delivers the character as
    // the key's text. The text is the layout's translation, so the
    // ctrl+alt pair was consumed producing it, exactly like the shift
    // derivation above: under flags carrying everything but report-all
    // the text is unambiguous and must go out as text. A CSI u carrying
    // the unshifted base 'q' is decoded back as Ctrl+Alt+q by
    // applications that ignore the alternate fields (#1256).
    // The apprt supplies that consumed set through
    // windowsConsumedModsForText, which has its own test.
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .key_q,
        .mods = .{
            .ctrl = true,
            .alt = true,
            .sides = .{ .ctrl = .left, .alt = .right },
        },
        .consumed_mods = .{ .ctrl = true, .alt = true },
        .utf8 = "@",
        .unshifted_codepoint = 'q',
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_events = true,
            .report_alternates = true,
        },
    });
    try testing.expectEqualStrings("@", writer.buffered());

    // Without the consumption report the same event stays an encoding:
    // the encoder consumes exactly what the caller reports, never more.
    var buf1b: [128]u8 = undefined;
    var writer1b: std.Io.Writer = .fixed(&buf1b);
    try kitty(&writer1b, .{
        .key = .key_q,
        .mods = .{
            .ctrl = true,
            .alt = true,
            .sides = .{ .ctrl = .left, .alt = .right },
        },
        .utf8 = "@",
        .unshifted_codepoint = 'q',
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_events = true,
            .report_alternates = true,
        },
    });
    try testing.expectEqualStrings("\x1b[113;7u", writer1b.buffered());

    // The same key under report-all stays an encoding, by request:
    // reported mods come from all_mods, so AltGr's ctrl+alt half stays
    // visible in encodings that ask for it.
    var buf2: [128]u8 = undefined;
    var writer2: std.Io.Writer = .fixed(&buf2);
    try kitty(&writer2, .{
        .key = .key_q,
        .mods = .{ .ctrl = true, .alt = true },
        .utf8 = "@",
        .unshifted_codepoint = 'q',
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_events = true,
            .report_alternates = true,
            .report_all = true,
        },
    });
    try testing.expectEqualStrings("\x1b[113;7u", writer2.buffered());

    // Ctrl+alt with no text has no translation to send and no proof any
    // modifier was consumed, so the CSI u encoding stays.
    var buf3: [128]u8 = undefined;
    var writer3: std.Io.Writer = .fixed(&buf3);
    try kitty(&writer3, .{
        .key = .key_q,
        .mods = .{ .ctrl = true, .alt = true },
        .utf8 = "",
        .unshifted_codepoint = 'q',
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_events = true,
            .report_alternates = true,
        },
    });
    try testing.expectEqualStrings("\x1b[113;7u", writer3.buffered());
}

test "kitty: report alternates with ru layout" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .semicolon,
        .mods = .{},
        .utf8 = "ч",
        .unshifted_codepoint = 1095,
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_all = true,
            .report_alternates = true,
            .report_associated = true,
        },
    });
    try testing.expectEqualStrings("\x1b[1095::59;;1095u", writer.buffered());
}

test "kitty: report alternates with ru layout shifted" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .semicolon,
        .mods = .{ .shift = true },
        .utf8 = "Ч",
        .unshifted_codepoint = 1095,
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_all = true,
            .report_alternates = true,
            .report_associated = true,
        },
    });
    try testing.expectEqualStrings("\x1b[1095:1063:59;2;1063u", writer.buffered());
}

test "kitty: report alternates with ru layout caps lock" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .semicolon,
        .mods = .{ .caps_lock = true },
        .utf8 = "Ч",
        .unshifted_codepoint = 1095,
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_all = true,
            .report_alternates = true,
            .report_associated = true,
        },
    });
    try testing.expectEqualStrings("\x1b[1095::59;65;1063u", writer.buffered());
}

test "kitty: report alternates with hu layout release" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .action = .release,
        .key = .bracket_left,
        .mods = .{ .ctrl = true },
        .utf8 = "",
        .unshifted_codepoint = 337,
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_all = true,
            .report_alternates = true,
            .report_associated = true,
            .report_events = true,
        },
    });
    const actual = writer.buffered();
    try testing.expectEqualStrings("[337::91;5:3u", actual[1..]);
}

// macOS generates utf8 text for arrow keys.
test "kitty: up arrow with utf8" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .arrow_up,
        .mods = .{},
        .utf8 = &.{30},
    }, .{
        .kitty_flags = .{ .disambiguate = true },
    });
    try testing.expectEqualStrings("\x1b[A", writer.buffered());
}

test "kitty: shift+tab" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .tab,
        .mods = .{ .shift = true },
        .utf8 = "", // tab
    }, .{
        .kitty_flags = .{ .disambiguate = true, .report_alternates = true },
    });
    try testing.expectEqualStrings("\x1b[9;2u", writer.buffered());
}

test "kitty: left shift" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .shift_left,
        .mods = .{},
        .utf8 = "",
    }, .{
        .kitty_flags = .{ .disambiguate = true, .report_alternates = true },
    });
    try testing.expectEqualStrings("", writer.buffered());
}

test "kitty: left shift with report all" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .shift_left,
        .mods = .{},
        .utf8 = "",
    }, .{
        .kitty_flags = .{ .disambiguate = true, .report_all = true },
    });
    try testing.expectEqualStrings("\x1b[57441u", writer.buffered());
}

test "kitty: report associated with alt text on macOS with option" {
    if (comptime !builtin.target.os.tag.isDarwin()) return error.SkipZigTest;

    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .key_w,
        .mods = .{ .alt = true },
        .utf8 = "∑",
        .unshifted_codepoint = 119,
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_all = true,
            .report_alternates = true,
            .report_associated = true,
        },
        .macos_option_as_alt = .false,
    });
    try testing.expectEqualStrings("\x1b[119;3;8721u", writer.buffered());
}

test "kitty: report associated with alt text on macOS with alt" {
    if (comptime !builtin.target.os.tag.isDarwin()) return error.SkipZigTest;

    {
        // With Alt modifier
        var buf: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        try kitty(&writer, .{
            .key = .key_w,
            .mods = .{ .alt = true },
            .utf8 = "∑",
            .unshifted_codepoint = 119,
        }, .{
            .kitty_flags = .{
                .disambiguate = true,
                .report_all = true,
                .report_alternates = true,
                .report_associated = true,
            },
            .macos_option_as_alt = .true,
        });
        try testing.expectEqualStrings("\x1b[119;3u", writer.buffered());
    }

    {
        // Without Alt modifier
        var buf: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        try kitty(&writer, .{
            .key = .key_w,
            .mods = .{},
            .utf8 = "∑",
            .unshifted_codepoint = 119,
        }, .{
            .kitty_flags = .{
                .disambiguate = true,
                .report_all = true,
                .report_alternates = true,
                .report_associated = true,
            },
            .macos_option_as_alt = .true,
        });
        try testing.expectEqualStrings("\x1b[119;;8721u", writer.buffered());
    }
}

test "kitty: report associated with modifiers" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .key_j,
        .mods = .{ .ctrl = true },
        .utf8 = "j",
        .unshifted_codepoint = 106,
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_all = true,
            .report_alternates = true,
            .report_associated = true,
        },
    });
    try testing.expectEqualStrings("\x1b[106;5u", writer.buffered());
}

test "kitty: report associated" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .key_j,
        .mods = .{ .shift = true },
        .utf8 = "J",
        .unshifted_codepoint = 106,
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_all = true,
            .report_alternates = true,
            .report_associated = true,
        },
    });
    try testing.expectEqualStrings("\x1b[106:74;2;74u", writer.buffered());
}

test "kitty: report associated on release" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .action = .release,
        .key = .key_j,
        .mods = .{ .shift = true },
        .utf8 = "J",
        .unshifted_codepoint = 106,
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_all = true,
            .report_alternates = true,
            .report_associated = true,
            .report_events = true,
        },
    });
    const actual = writer.buffered();
    try testing.expectEqualStrings("[106:74;2:3u", actual[1..]);
}

test "kitty: alternates omit control characters" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .delete,
        .mods = .{},
        .utf8 = &.{0x7F},
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_alternates = true,
            .report_all = true,
        },
    });
    try testing.expectEqualStrings("\x1b[3~", writer.buffered());
}

test "kitty: enter with utf8 (dead key state)" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .enter,
        .utf8 = "A",
        .unshifted_codepoint = 0x0D,
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_alternates = true,
            .report_all = true,
        },
    });
    try testing.expectEqualStrings("A", writer.buffered());
}

test "kitty: keypad number" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .numpad_1,
        .mods = .{},
        .utf8 = "1",
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_events = true,
            .report_alternates = true,
            .report_all = true,
            .report_associated = true,
        },
    });
    const actual = writer.buffered();
    try testing.expectEqualStrings("[57400;;49u", actual[1..]);
}

test "kitty: context menu (Apps key)" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{ .key = .context_menu, .mods = .{}, .utf8 = "" }, .{
        .kitty_flags = .{ .disambiguate = true },
    });
    try testing.expectEqualStrings("\x1b[57363u", writer.buffered());
}

test "kitty: media play pause" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{ .key = .media_play_pause, .mods = .{}, .utf8 = "" }, .{
        .kitty_flags = .{ .disambiguate = true },
    });
    try testing.expectEqualStrings("\x1b[57430u", writer.buffered());
}

test "kitty: audio volume up" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{ .key = .audio_volume_up, .mods = .{}, .utf8 = "" }, .{
        .kitty_flags = .{ .disambiguate = true },
    });
    try testing.expectEqualStrings("\x1b[57439u", writer.buffered());
}

test "kitty: backspace with utf8 (dead key state)" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .backspace,
        .utf8 = "A",
        .unshifted_codepoint = 0x0D,
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_events = true,
            .report_alternates = true,
            .report_all = true,
            .report_associated = true,
        },
    });
    try testing.expectEqualStrings("", writer.buffered());
}

test "legacy: backspace with utf8 (dead key state)" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .backspace,
        .utf8 = "A",
        .unshifted_codepoint = 0x0D,
    }, .{});
    try testing.expectEqualStrings("", writer.buffered());
}

test "kitty: backspace (DECBKM reset) (report_all: true)" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .backspace,
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_events = true,
            .report_alternates = true,
            .report_all = true,
            .report_associated = true,
        },
        .backarrow_key_mode = false,
    });
    try testing.expectEqualStrings("\x1b[127u", writer.buffered());
}

test "kitty: backspace (DECBKM set) (report_all: true)" {
    // Kitty does not support DECBKM so there should be no difference.
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try kitty(&writer, .{
        .key = .backspace,
    }, .{
        .kitty_flags = .{
            .disambiguate = true,
            .report_events = true,
            .report_alternates = true,
            .report_all = true,
            .report_associated = true,
        },
        .backarrow_key_mode = true,
    });
    try testing.expectEqualStrings("\x1b[127u", writer.buffered());
}

test "legacy: enter with utf8 (dead key state)" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .enter,
        .utf8 = "A",
        .unshifted_codepoint = 0x0D,
    }, .{});
    try testing.expectEqualStrings("A", writer.buffered());
}

test "legacy: esc with utf8 (dead key state)" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .escape,
        .utf8 = "A",
        .unshifted_codepoint = 0x0D,
    }, .{});
    try testing.expectEqualStrings("A", writer.buffered());
}

test "legacy: alt+escape with modify other state 2" {
    var buf: [128]u8 = undefined;

    {
        var writer: std.Io.Writer = .fixed(&buf);
        try legacy(&writer, .{
            .key = .escape,
            .mods = .{ .alt = true },
        }, .{});
        try testing.expectEqualStrings("\x1b\x1b", writer.buffered());
    }

    {
        var writer: std.Io.Writer = .fixed(&buf);
        try legacy(&writer, .{
            .key = .escape,
            .mods = .{ .alt = true },
        }, .{ .modify_other_keys_state_2 = true });
        try testing.expectEqualStrings("\x1b[27;3;27~", writer.buffered());
    }
}

test "legacy: modify other keys state 3 reports an unmodified key" {
    // State 3 is state 2 plus the unmodified keys: xterm's ModifyOtherKeys
    // reports every key, so a plain letter takes the CSI 27 form (modifier 1).
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .key_a,
        .utf8 = "a",
        .unshifted_codepoint = 'a',
    }, .{ .modify_other_keys_state_3 = true });
    try testing.expectEqualStrings("\x1b[27;1;97~", writer.buffered());
}

test "legacy: modify other keys state 3 keeps state 2's reports" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .escape,
        .mods = .{ .alt = true },
    }, .{ .modify_other_keys_state_3 = true });
    try testing.expectEqualStrings("\x1b[27;3;27~", writer.buffered());
}

test "legacy: modify other keys state 3 reports an unmodified tab" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .tab,
        .utf8 = "\t",
    }, .{ .modify_other_keys_state_3 = true });
    try testing.expectEqualStrings("\x1b[27;1;9~", writer.buffered());
}

test "legacy: modify other keys state 3 reports an unmodified enter" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .enter,
        .utf8 = "\r",
    }, .{ .modify_other_keys_state_3 = true });
    try testing.expectEqualStrings("\x1b[27;1;13~", writer.buffered());
}

test "legacy: modify other keys state 3 reports an unmodified backspace" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .backspace,
        .utf8 = "\x7f",
    }, .{ .modify_other_keys_state_3 = true });
    try testing.expectEqualStrings("\x1b[27;1;127~", writer.buffered());
}

test "legacy: modify other keys state 3 reports an unmodified escape" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .escape,
        .utf8 = "\x1b",
    }, .{ .modify_other_keys_state_3 = true });
    try testing.expectEqualStrings("\x1b[27;1;27~", writer.buffered());
}

test "legacy: a plain key with no modify other state is still text" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .key_a,
        .utf8 = "a",
        .unshifted_codepoint = 'a',
    }, .{});
    try testing.expectEqualStrings("a", writer.buffered());
}

test "legacy: ctrl+shift+minus (underscore on US)" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .minus,
        .mods = .{ .ctrl = true, .shift = true },
        .utf8 = "_",
    }, .{});
    try testing.expectEqualStrings("\x1F", writer.buffered());
}

test "legacy: ctrl+alt+c" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .key_c,
        .mods = .{ .ctrl = true, .alt = true },
        .utf8 = "c",
    }, .{});
    try testing.expectEqualStrings("\x1b\x03", writer.buffered());
}

test "legacy: alt+c" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .key_c,
        .utf8 = "c",
        .mods = .{ .alt = true },
    }, .{
        .alt_esc_prefix = true,
        .macos_option_as_alt = .true,
    });
    try testing.expectEqualStrings("\x1Bc", writer.buffered());
}

test "legacy: alt+e only unshifted" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .key_e,
        .unshifted_codepoint = 'e',
        .mods = .{ .alt = true },
    }, .{
        .alt_esc_prefix = true,
        .macos_option_as_alt = .true,
    });
    try testing.expectEqualStrings("\x1Be", writer.buffered());
}

test "legacy: alt+unicode" {
    const Case = struct {
        text: []const u8,
        codepoint: u21,
        expected: []const u8,
    };
    const cases = [_]Case{
        .{ .text = "é", .codepoint = 'é', .expected = "\x1B" ++ "é" },
        .{ .text = "ő", .codepoint = 'ő', .expected = "\x1B" ++ "ő" },
        .{ .text = "界", .codepoint = '界', .expected = "\x1B" ++ "界" },
        .{ .text = "😀", .codepoint = '😀', .expected = "\x1B" ++ "😀" },
    };

    for (cases) |case| {
        var buf: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        try legacy(&writer, .{
            .key = .unidentified,
            .utf8 = case.text,
            .unshifted_codepoint = case.codepoint,
            .mods = .{ .alt = true },
        }, .{
            .alt_esc_prefix = true,
            .macos_option_as_alt = .true,
        });
        try testing.expectEqualStrings(case.expected, writer.buffered());
    }
}

test "legacy: alt+unicode only unshifted" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .unidentified,
        .unshifted_codepoint = '界',
        .mods = .{ .alt = true },
    }, .{
        .alt_esc_prefix = true,
        .macos_option_as_alt = .true,
    });
    try testing.expectEqualStrings("\x1B" ++ "界", writer.buffered());
}

test "legacy: alt+unicode without unshifted" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .unidentified,
        .utf8 = "😀",
        .mods = .{ .alt = true },
    }, .{
        .alt_esc_prefix = true,
        .macos_option_as_alt = .true,
    });
    try testing.expectEqualStrings("\x1B" ++ "😀", writer.buffered());
}

test "legacy: alt+x macos" {
    if (comptime !builtin.target.os.tag.isDarwin()) return error.SkipZigTest;

    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .key_c,
        .utf8 = "≈",
        .unshifted_codepoint = 'c',
        .mods = .{ .alt = true },
    }, .{
        .alt_esc_prefix = true,
        .macos_option_as_alt = .true,
    });
    try testing.expectEqualStrings("\x1Bc", writer.buffered());
}

test "legacy: shift+alt+. macos" {
    if (comptime !builtin.target.os.tag.isDarwin()) return error.SkipZigTest;

    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .period,
        .utf8 = ">",
        .unshifted_codepoint = '.',
        .mods = .{ .alt = true, .shift = true },
    }, .{
        .alt_esc_prefix = true,
        .macos_option_as_alt = .true,
    });
    try testing.expectEqualStrings("\x1B>", writer.buffered());
}

test "legacy: alt+ф" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .key_f,
        .utf8 = "ф",
        .mods = .{ .alt = true },
    }, .{
        .alt_esc_prefix = true,
        .macos_option_as_alt = .true,
    });
    try testing.expectEqualStrings("\x1B" ++ "ф", writer.buffered());
}

test "legacy: ctrl+c" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .key_c,
        .mods = .{ .ctrl = true },
        .utf8 = "c",
    }, .{});
    try testing.expectEqualStrings("\x03", writer.buffered());
}

test "legacy: ctrl+c no text" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .key_c,
        .mods = .{ .ctrl = true },
        .utf8 = "",
        .unshifted_codepoint = 'c',
    }, .{});
    try testing.expectEqualStrings("\x03", writer.buffered());
}

test "legacy: ctrl+space" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .space,
        .mods = .{ .ctrl = true },
        .utf8 = " ",
    }, .{});
    try testing.expectEqualStrings("\x00", writer.buffered());
}

test "legacy: ctrl+shift+backspace" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .backspace,
        .mods = .{ .ctrl = true, .shift = true },
    }, .{});
    try testing.expectEqualStrings("\x08", writer.buffered());
}

test "legacy: ctrl+alt+shift+backspace" {
    const event: key.KeyEvent = .{
        .key = .backspace,
        .mods = .{ .ctrl = true, .alt = true, .shift = true },
    };

    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, event, .{});
    try testing.expectEqualStrings("\x1b\x08", writer.buffered());

    writer = .fixed(&buf);
    try legacy(&writer, event, .{ .modify_other_keys_state_2 = true });
    try testing.expectEqualStrings("\x1b[27;8;127~", writer.buffered());
}

test "legacy: backspace (DECBKM reset)" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .backspace,
        .mods = .{},
    }, .{ .backarrow_key_mode = false });
    try testing.expectEqualStrings("\x7f", writer.buffered());
}

test "legacy: backspace (DECBKM reset, with ctrl)" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .backspace,
        .mods = .{
            .ctrl = true,
        },
    }, .{ .backarrow_key_mode = false });
    try testing.expectEqualStrings("\x08", writer.buffered());
}

test "legacy: backspace (DECBKM set)" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .backspace,
        .mods = .{},
    }, .{ .backarrow_key_mode = true });
    try testing.expectEqualStrings("\x08", writer.buffered());
}

test "legacy: backspace (DECBKM set, with ctrl)" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .backspace,
        .mods = .{
            .ctrl = true,
        },
    }, .{ .backarrow_key_mode = true });
    try testing.expectEqualStrings("\x7f", writer.buffered());
}

test "legacy: ctrl+shift+char with modify other state 2" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .key_h,
        .mods = .{ .ctrl = true, .shift = true },
        .utf8 = "H",
    }, .{
        .modify_other_keys_state_2 = true,
    });
    try testing.expectEqualStrings("\x1b[27;6;72~", writer.buffered());
}

test "legacy: ctrl+char with modify other state 2" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .key_p,
        .mods = .{ .ctrl = true },
        .utf8 = "p",
    }, .{
        .modify_other_keys_state_2 = true,
    });
    try testing.expectEqualStrings("\x1b[27;5;112~", writer.buffered());
}

test "legacy: ctrl+char without modify other state 2" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .key_p,
        .mods = .{ .ctrl = true },
        .utf8 = "p",
    }, .{});
    try testing.expectEqualStrings("\x10", writer.buffered());
}

test "legacy: ctrl+shift+char with modify other state 2 and consumed mods" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .key_h,
        .mods = .{ .ctrl = true, .shift = true },
        .consumed_mods = .{ .shift = true },
        .utf8 = "H",
    }, .{
        .modify_other_keys_state_2 = true,
    });
    try testing.expectEqualStrings("\x1b[27;6;72~", writer.buffered());
}

test "legacy: alt+digit with modify other state 2" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .digit_8,
        .mods = .{ .alt = true },
        .consumed_mods = .{},
        .utf8 = "8",
    }, .{
        .modify_other_keys_state_2 = true,
        .macos_option_as_alt = .true,
    });
    try testing.expectEqualStrings("\x1b[27;3;56~", writer.buffered());
}

test "legacy: alt+digit with modify other state 2 and macos-option-as-alt = false" {
    if (comptime builtin.target.os.tag != .macos) return error.SkipZigTest;
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .digit_8,
        .mods = .{ .alt = true },
        .consumed_mods = .{ .alt = true },
        .utf8 = "[", // common translation of option+8 with European keyboard layouts
    }, .{
        .modify_other_keys_state_2 = true,
        .macos_option_as_alt = .false,
    });
    try testing.expectEqualStrings("[", writer.buffered());
}

test "legacy: fixterm awkward letters" {
    var buf: [128]u8 = undefined;
    {
        var writer: std.Io.Writer = .fixed(&buf);
        try legacy(&writer, .{
            .key = .key_i,
            .mods = .{ .ctrl = true },
            .utf8 = "i",
        }, .{});
        try testing.expectEqualStrings("\x1b[105;5u", writer.buffered());
    }
    {
        var writer: std.Io.Writer = .fixed(&buf);
        try legacy(&writer, .{
            .key = .key_m,
            .mods = .{ .ctrl = true },
            .utf8 = "m",
        }, .{});
        try testing.expectEqualStrings("\x1b[109;5u", writer.buffered());
    }
    {
        var writer: std.Io.Writer = .fixed(&buf);
        try legacy(&writer, .{
            .key = .bracket_left,
            .mods = .{ .ctrl = true },
            .utf8 = "[",
        }, .{});
        try testing.expectEqualStrings("\x1b[91;5u", writer.buffered());
    }
    {
        var writer: std.Io.Writer = .fixed(&buf);
        try legacy(&writer, .{
            .key = .digit_2,
            .mods = .{ .ctrl = true, .shift = true },
            .utf8 = "@",
            .unshifted_codepoint = '2',
        }, .{});
        try testing.expectEqualStrings("\x1b[64;5u", writer.buffered());
    }
}

// These tests apply Kitty's behavior to CSIu where ctrl+shift+letter
// is sent as the unshifted letter with the shift modifier present.
test "legacy: ctrl+shift+letter ascii" {
    var buf: [128]u8 = undefined;
    {
        var writer: std.Io.Writer = .fixed(&buf);
        try legacy(&writer, .{
            .key = .key_m,
            .mods = .{ .ctrl = true, .shift = true },
            .utf8 = "M",
            .unshifted_codepoint = 'm',
        }, .{});
        try testing.expectEqualStrings("\x1b[109;6u", writer.buffered());
    }
}

test "legacy: shift+function key should use all mods" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .arrow_up,
        .mods = .{ .shift = true },
        .consumed_mods = .{ .shift = true },
    }, .{});
    try testing.expectEqualStrings("\x1b[1;2A", writer.buffered());
}

test "legacy: keypad enter" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .numpad_enter,
        .mods = .{},
        .consumed_mods = .{},
    }, .{});
    try testing.expectEqualStrings("\r", writer.buffered());
}

test "legacy: keypad 1" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .numpad_1,
        .mods = .{},
        .consumed_mods = .{},
        .utf8 = "1",
    }, .{});
    try testing.expectEqualStrings("1", writer.buffered());
}

test "legacy: keypad 1 with modify other state 2" {
    var buf: [128]u8 = undefined;

    {
        var writer: std.Io.Writer = .fixed(&buf);
        try legacy(&writer, .{
            .key = .numpad_1,
            .mods = .{ .ctrl = true },
            .utf8 = "1",
        }, .{
            .modify_other_keys_state_2 = true,
        });
        try testing.expectEqualStrings("1", writer.buffered());
    }

    {
        var writer: std.Io.Writer = .fixed(&buf);
        try legacy(&writer, .{
            .key = .numpad_1,
            .mods = .{ .ctrl = true },
            .utf8 = "1",
        }, .{
            .keypad_key_application = true,
            .modify_other_keys_state_2 = true,
        });
        try testing.expectEqualStrings("\x1bO5q", writer.buffered());
    }
}

test "legacy: keypad 1 with application keypad" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .numpad_1,
        .mods = .{},
        .consumed_mods = .{},
        .utf8 = "1",
    }, .{
        .keypad_key_application = true,
    });
    try testing.expectEqualStrings("\x1bOq", writer.buffered());
}

test "legacy: keypad 1 with application keypad and numlock" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .numpad_1,
        .mods = .{ .num_lock = true },
        .consumed_mods = .{},
        .utf8 = "1",
    }, .{
        .keypad_key_application = true,
    });
    try testing.expectEqualStrings("\x1bOq", writer.buffered());
}

test "legacy: keypad 1 with application keypad and numlock ignore" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .numpad_1,
        .mods = .{ .num_lock = false },
        .consumed_mods = .{},
        .utf8 = "1",
    }, .{
        .keypad_key_application = true,
        .ignore_keypad_with_numlock = true,
    });
    try testing.expectEqualStrings("1", writer.buffered());
}

test "legacy: f1" {
    var buf: [128]u8 = undefined;

    // F1
    {
        var writer: std.Io.Writer = .fixed(&buf);
        try legacy(&writer, .{
            .key = .f1,
            .mods = .{ .ctrl = true },
            .consumed_mods = .{},
        }, .{});
        try testing.expectEqualStrings("\x1b[1;5P", writer.buffered());
    }

    // F2
    {
        var writer: std.Io.Writer = .fixed(&buf);
        try legacy(&writer, .{
            .key = .f2,
            .mods = .{ .ctrl = true },
            .consumed_mods = .{},
        }, .{});
        try testing.expectEqualStrings("\x1b[1;5Q", writer.buffered());
    }

    // F3
    {
        var writer: std.Io.Writer = .fixed(&buf);
        try legacy(&writer, .{
            .key = .f3,
            .mods = .{ .ctrl = true },
            .consumed_mods = .{},
        }, .{});
        try testing.expectEqualStrings("\x1b[13;5~", writer.buffered());
    }

    // F4
    {
        var writer: std.Io.Writer = .fixed(&buf);
        try legacy(&writer, .{
            .key = .f4,
            .mods = .{ .ctrl = true },
            .consumed_mods = .{},
        }, .{});
        try testing.expectEqualStrings("\x1b[1;5S", writer.buffered());
    }

    // F5 uses new encoding
    {
        var writer: std.Io.Writer = .fixed(&buf);
        try legacy(&writer, .{
            .key = .f5,
            .mods = .{ .ctrl = true },
            .consumed_mods = .{},
        }, .{});
        try testing.expectEqualStrings("\x1b[15;5~", writer.buffered());
    }
}

test "legacy: f13 through f25" {
    const Case = struct { key: key.Key, code: u8 };
    const cases = [_]Case{
        .{ .key = .f13, .code = 25 },
        .{ .key = .f14, .code = 26 },
        .{ .key = .f15, .code = 28 },
        .{ .key = .f16, .code = 29 },
        .{ .key = .f17, .code = 31 },
        .{ .key = .f18, .code = 32 },
        .{ .key = .f19, .code = 33 },
        .{ .key = .f20, .code = 34 },
        .{ .key = .f21, .code = 42 },
        .{ .key = .f22, .code = 43 },
        .{ .key = .f23, .code = 44 },
        .{ .key = .f24, .code = 45 },
        .{ .key = .f25, .code = 46 },
    };

    var buf: [128]u8 = undefined;
    var expected_buf: [32]u8 = undefined;
    for (cases) |case| {
        {
            var writer: std.Io.Writer = .fixed(&buf);
            try legacy(&writer, .{ .key = case.key }, .{});
            const expected = try std.mem.print(
                &expected_buf,
                "\x1b[{}~",
                .{case.code},
            );
            try testing.expectEqualStrings(expected, writer.buffered());
        }

        {
            var writer: std.Io.Writer = .fixed(&buf);
            try legacy(&writer, .{
                .key = case.key,
                .mods = .{ .ctrl = true },
            }, .{ .modify_other_keys_state_2 = true });
            const expected = try std.mem.print(
                &expected_buf,
                "\x1b[{};5~",
                .{case.code},
            );
            try testing.expectEqualStrings(expected, writer.buffered());
        }
    }
}

test "legacy: help and context menu" {
    const Case = struct { key: key.Key, code: u8 };
    const cases = [_]Case{
        .{ .key = .help, .code = 28 },
        .{ .key = .context_menu, .code = 29 },
    };

    var buf: [128]u8 = undefined;
    var expected_buf: [32]u8 = undefined;
    for (cases) |case| {
        {
            var writer: std.Io.Writer = .fixed(&buf);
            try legacy(&writer, .{ .key = case.key }, .{});
            const expected = try std.mem.print(
                &expected_buf,
                "\x1b[{}~",
                .{case.code},
            );
            try testing.expectEqualStrings(expected, writer.buffered());
        }

        {
            var writer: std.Io.Writer = .fixed(&buf);
            try legacy(&writer, .{
                .key = case.key,
                .mods = .{ .ctrl = true },
            }, .{ .modify_other_keys_state_2 = true });
            const expected = try std.mem.print(
                &expected_buf,
                "\x1b[{};5~",
                .{case.code},
            );
            try testing.expectEqualStrings(expected, writer.buffered());
        }
    }
}

test "legacy: left_shift+tab" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .tab,
        .mods = .{
            .shift = true,
            .sides = .{ .shift = .left },
        },
    }, .{});
    try testing.expectEqualStrings("\x1b[Z", writer.buffered());
}

test "legacy: right_shift+tab" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .tab,
        .mods = .{
            .shift = true,
            .sides = .{ .shift = .right },
        },
    }, .{});
    try testing.expectEqualStrings("\x1b[Z", writer.buffered());
}

test "legacy: hu layout ctrl+ő sends proper codepoint" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .bracket_left,
        .mods = .{ .ctrl = true },
        .utf8 = "ő",
        .unshifted_codepoint = 337,
    }, .{});
    const actual = writer.buffered();
    try testing.expectEqualStrings("[337;5u", actual[1..]);
}

test "legacy: super-only on macOS with text" {
    if (comptime builtin.target.os.tag != .macos) return error.SkipZigTest;

    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .key_b,
        .utf8 = "b",
        .mods = .{ .super = true },
    }, .{});
    try testing.expectEqualStrings("", writer.buffered());
}

test "legacy: super and other mods on macOS with text" {
    if (comptime builtin.target.os.tag != .macos) return error.SkipZigTest;

    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .key_b,
        .utf8 = "B",
        .mods = .{ .super = true, .shift = true },
    }, .{});
    try testing.expectEqualStrings("", writer.buffered());
}

test "legacy: backspace with DEL utf8 (DECBKM reset)" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .backspace,
        .utf8 = &.{0x7F},
        .unshifted_codepoint = 0x08,
    }, .{ .backarrow_key_mode = false });
    try testing.expectEqualStrings("\x7F", writer.buffered());
}

test "legacy: backspace with DEL utf8 (DECBKM set)" {
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try legacy(&writer, .{
        .key = .backspace,
        .utf8 = &.{0x7F},
        .unshifted_codepoint = 0x08,
    }, .{ .backarrow_key_mode = true });
    try testing.expectEqualStrings("\x08", writer.buffered());
}

test "ctrlseq: normal ctrl c" {
    const seq = ctrlSeq(.unidentified, "c", 'c', .{ .ctrl = true });
    try testing.expectEqual(@as(u8, 0x03), seq.?);
}

test "ctrlseq: normal ctrl c, right control" {
    const seq = ctrlSeq(.unidentified, "c", 'c', .{ .ctrl = true, .sides = .{ .ctrl = .right } });
    try testing.expectEqual(@as(u8, 0x03), seq.?);
}

test "ctrlseq: alt should be allowed" {
    const seq = ctrlSeq(.unidentified, "c", 'c', .{ .alt = true, .ctrl = true });
    try testing.expectEqual(@as(u8, 0x03), seq.?);
}

test "ctrlseq: no ctrl does nothing" {
    try testing.expect(ctrlSeq(.unidentified, "c", 'c', .{}) == null);
}

test "ctrlseq: shifted non-character" {
    const seq = ctrlSeq(.unidentified, "_", '-', .{ .ctrl = true, .shift = true });
    try testing.expectEqual(@as(u8, 0x1F), seq.?);
}

test "ctrlseq: caps ascii letter" {
    const seq = ctrlSeq(.unidentified, "C", 'c', .{ .ctrl = true, .caps_lock = true });
    try testing.expectEqual(@as(u8, 0x03), seq.?);
}

test "ctrlseq: shift does not generate ctrl seq" {
    try testing.expect(ctrlSeq(.unidentified, "C", 'c', .{ .shift = true }) == null);
    try testing.expect(ctrlSeq(.unidentified, "C", 'c', .{ .shift = true, .ctrl = true }) == null);
}

test "ctrlseq: russian ctrl c" {
    const seq = ctrlSeq(.key_c, "с", 0x0441, .{ .ctrl = true });
    try testing.expectEqual(@as(u8, 0x03), seq.?);
}

test "ctrlseq: russian shifted ctrl c" {
    const seq = ctrlSeq(.key_c, "с", 0x0441, .{ .ctrl = true, .shift = true });
    try testing.expect(seq == null);
}

test "ctrlseq: russian alt ctrl c" {
    const seq = ctrlSeq(.key_c, "с", 0x0441, .{ .ctrl = true, .alt = true });
    try testing.expectEqual(@as(u8, 0x03), seq.?);
}

test "ctrlseq: right ctrl c" {
    const seq = ctrlSeq(.key_c, "с", 'c', .{
        .ctrl = true,
        .sides = .{ .ctrl = .right },
    });
    try testing.expectEqual(@as(u8, 0x03), seq.?);
}

test "ctrlseq: ctrl c with no text uses logical key" {
    const seq = ctrlSeq(.key_c, "", 'c', .{ .ctrl = true });
    try testing.expectEqual(@as(u8, 0x03), seq.?);
}

test "win32 input mode: fromTerminal enables the record on Windows only" {
    var t = try Terminal.init(testing.io, testing.allocator, .{
        .cols = 80,
        .rows = 24,
    });
    defer t.deinit(testing.allocator);

    // ConPTY asks for Win32 input records in its startup preamble. The mode
    // is Windows-only, so the parser ignores it here; set the state the
    // parser produces on Windows and exercise the encoder integration.
    t.modes.set(.win32_input, true);
    const opts = Options.fromTerminal(&t);

    if (comptime builtin.target.os.tag != .windows) {
        // A v2 snapshot can carry the bit to another platform. The live
        // encoder must not start emitting Win32 records there.
        try testing.expect(!opts.win32_input);
        return;
    }

    try testing.expect(opts.win32_input);
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try encode(&writer, .{
        .key = .enter,
        .mods = .{ .shift = true },
    }, opts);
    try testing.expectEqualStrings("\x1b[13;28;13;1;16;1_", writer.buffered());
}

test "win32 input: modifiers, repeat, release and keypad enter" {
    const Case = struct {
        event: key.KeyEvent,
        expected: []const u8,
    };
    const cases = [_]Case{
        .{
            .event = .{ .key = .enter, .mods = .{ .shift = true } },
            .expected = "\x1b[13;28;13;1;16;1_",
        },
        .{
            .event = .{
                .key = .enter,
                .action = .repeat,
                .mods = .{ .shift = true },
            },
            .expected = "\x1b[13;28;13;1;16;1_",
        },
        .{
            .event = .{
                .key = .enter,
                .action = .release,
                .mods = .{ .shift = true },
            },
            .expected = "\x1b[13;28;0;0;16;1_",
        },
        .{
            .event = .{ .key = .enter, .action = .release },
            .expected = "\x1b[13;28;0;0;0;1_",
        },
        .{
            .event = .{
                .key = .enter,
                .action = .release,
                .mods = .{ .ctrl = true },
            },
            .expected = "\x1b[13;28;0;0;8;1_",
        },
        .{
            .event = .{ .key = .enter },
            .expected = "\x1b[13;28;13;1;0;1_",
        },
        // Some hosts attach Return's control character as text. It is still
        // a key event, not composed input.
        .{
            .event = .{
                .key = .enter,
                .mods = .{ .shift = true },
                .utf8 = "\r",
            },
            .expected = "\x1b[13;28;13;1;16;1_",
        },
        .{
            .event = .{ .key = .numpad_enter, .mods = .{ .shift = true } },
            .expected = "\x1b[13;28;13;1;272;1_",
        },
        .{
            .event = .{ .key = .numpad_enter, .action = .release },
            .expected = "\x1b[13;28;0;0;256;1_",
        },
        .{
            .event = .{
                .key = .numpad_enter,
                .action = .release,
                .mods = .{ .shift = true },
            },
            .expected = "\x1b[13;28;0;0;272;1_",
        },
        .{
            .event = .{
                .key = .enter,
                .mods = .{
                    .shift = true,
                    .ctrl = true,
                    .alt = true,
                    .caps_lock = true,
                    .num_lock = true,
                    .sides = .{ .ctrl = .right, .alt = .right },
                },
            },
            .expected = "\x1b[13;28;10;1;181;1_",
        },
    };

    for (cases) |case| {
        var buf: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        try encode(&writer, case.event, .{ .win32_input = true });
        try testing.expectEqualStrings(case.expected, writer.buffered());
    }
}

test "win32 input: mode 9001 negotiates on Windows and is ignored elsewhere" {
    var t = try Terminal.init(testing.io, testing.allocator, .{
        .cols = 80,
        .rows = 24,
    });
    defer t.deinit(testing.allocator);
    var s = t.vtStream();
    defer s.deinit();

    // The registry disables the mode off Windows, so the same DECSET must
    // leave the mode clear there. The assertion runs on every host.
    const supported = builtin.target.os.tag == .windows;
    try testing.expect(!t.modes.get(.win32_input));
    s.nextSlice("\x1b[?9001h");
    try testing.expectEqual(supported, t.modes.get(.win32_input));
    s.nextSlice("\x1b[?9001l");
    try testing.expect(!t.modes.get(.win32_input));
}

test "win32 input: unnegotiated, Kitty and text keep existing encodings" {
    const Case = struct {
        event: key.KeyEvent,
        options: Options,
        expected: []const u8,
    };
    const cases = [_]Case{
        // No negotiated mode: the legacy modified-Enter sequence is still
        // what a host without 9001 receives.
        .{
            .event = .{ .key = .enter, .mods = .{ .shift = true } },
            .options = .{},
            .expected = "\x1b[27;2;13~",
        },
        // Kitty has its own protocol and wins over the Win32 mode.
        .{
            .event = .{ .key = .enter, .mods = .{ .shift = true } },
            .options = .{
                .win32_input = true,
                .kitty_flags = .{ .disambiguate = true },
            },
            .expected = "\x1b[13;2u",
        },
        // Composed text is not a console key record.
        .{
            .event = .{ .key = .enter, .mods = .{ .shift = true }, .utf8 = "A" },
            .options = .{ .win32_input = true },
            .expected = "A",
        },
        // A composing Enter emits nothing, including with control text.
        .{
            .event = .{
                .key = .enter,
                .mods = .{ .shift = true },
                .composing = true,
                .utf8 = "\r",
            },
            .options = .{ .win32_input = true },
            .expected = "",
        },
        // Other keys keep their existing encoding.
        .{
            .event = .{ .key = .key_a, .utf8 = "a" },
            .options = .{ .win32_input = true },
            .expected = "a",
        },
    };

    for (cases) |case| {
        var buf: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        try encode(&writer, case.event, case.options);
        try testing.expectEqualStrings(case.expected, writer.buffered());
    }
}

test "win32 input: escape and ctrl+bracket are records" {
    // ConPTY consumes a bare ESC as the start of a sequence and drops CSI u
    // outright, so under 9001 both keys must travel as Win32 records. The
    // record values match what Windows Terminal sends for the same keys:
    // Escape is VK_ESCAPE/scan 1, Ctrl+[ is VK_OEM_4/scan 0x1A, and both
    // carry the U+001B the layout produced.
    const Case = struct {
        event: key.KeyEvent,
        expected: []const u8,
    };
    const cases = [_]Case{
        .{
            .event = .{ .key = .escape },
            .expected = "\x1b[27;1;27;1;0;1_",
        },
        .{
            .event = .{ .key = .escape, .action = .release },
            .expected = "\x1b[27;1;0;0;0;1_",
        },
        .{
            .event = .{ .key = .escape, .mods = .{ .shift = true } },
            .expected = "\x1b[27;1;27;1;16;1_",
        },
        .{
            .event = .{
                .key = .bracket_left,
                .mods = .{ .ctrl = true },
                .unshifted_codepoint = '[',
            },
            .expected = "\x1b[219;26;27;1;8;1_",
        },
        // Some hosts attach the control character as text; it is still a
        // key event, not composed input.
        .{
            .event = .{
                .key = .bracket_left,
                .mods = .{ .ctrl = true },
                .utf8 = "\x1b",
                .unshifted_codepoint = '[',
            },
            .expected = "\x1b[219;26;27;1;8;1_",
        },
        .{
            .event = .{
                .key = .bracket_left,
                .mods = .{ .ctrl = true },
                .action = .release,
                .unshifted_codepoint = '[',
            },
            .expected = "\x1b[219;26;0;0;8;1_",
        },
        .{
            .event = .{
                .key = .bracket_left,
                .mods = .{
                    .ctrl = true,
                    .shift = true,
                    .caps_lock = true,
                    .num_lock = true,
                    .sides = .{ .ctrl = .right },
                },
                .unshifted_codepoint = '[',
            },
            .expected = "\x1b[219;26;27;1;180;1_",
        },
        // Ctrl+Alt is AltGr; even at the bracket position it keeps the base
        // encoding.
        .{
            .event = .{
                .key = .bracket_left,
                .mods = .{ .ctrl = true, .alt = true },
                .unshifted_codepoint = '[',
            },
            .expected = "",
        },
        // de-DE types ü at that position; Ctrl+ü keeps the base encoding.
        .{
            .event = .{
                .key = .bracket_left,
                .mods = .{ .ctrl = true },
                .unshifted_codepoint = 0xFC,
            },
            .expected = "",
        },
        // AltGr is Ctrl+Alt; even on a layout where it types '[', that is
        // the user's character and keeps the legacy encoding.
        .{
            .event = .{
                .key = .bracket_left,
                .mods = .{ .ctrl = true, .alt = true },
                .utf8 = "[",
                .unshifted_codepoint = '[',
            },
            .expected = "\x1b[91;7u",
        },
    };

    for (cases) |case| {
        var buf: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        try encode(&writer, case.event, .{ .win32_input = true });
        try testing.expectEqualStrings(case.expected, writer.buffered());
    }
}

test "win32 input: escape and ctrl+bracket keep legacy and kitty encodings" {
    const Case = struct {
        event: key.KeyEvent,
        options: Options,
        expected: []const u8,
    };
    const cases = [_]Case{
        // No 9001: the legacy encodings stay byte-identical.
        .{
            .event = .{ .key = .escape },
            .options = .{},
            .expected = "\x1b",
        },
        .{
            .event = .{
                .key = .bracket_left,
                .mods = .{ .ctrl = true },
                .utf8 = "[",
            },
            .options = .{},
            .expected = "\x1b[91;5u",
        },
        // Kitty wins over the Win32 mode.
        .{
            .event = .{ .key = .escape },
            .options = .{
                .win32_input = true,
                .kitty_flags = .{ .disambiguate = true },
            },
            .expected = "\x1b[27u",
        },
        // Composed text is not a console key record.
        .{
            .event = .{ .key = .escape, .utf8 = "A" },
            .options = .{ .win32_input = true },
            .expected = "A",
        },
        // A composing Escape emits nothing, including with control text.
        .{
            .event = .{
                .key = .escape,
                .composing = true,
                .utf8 = "\x1b",
            },
            .options = .{ .win32_input = true },
            .expected = "",
        },
        // A plain bracket key is text.
        .{
            .event = .{ .key = .bracket_left, .utf8 = "[" },
            .options = .{ .win32_input = true },
            .expected = "[",
        },
    };

    for (cases) |case| {
        var buf: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        try encode(&writer, case.event, case.options);
        try testing.expectEqualStrings(case.expected, writer.buffered());
    }
}

test "win32 input: plain ctrl+letter recovers the layout letter from C0" {
    const Case = struct {
        keycode: u32 = 0x22,
        unshifted: u32 = 0,
        text: []const u8,
        mods: key.Mods,
        expected: ?u21,
    };
    const cases = [_]Case{
        .{ .text = "\x04", .mods = .{ .ctrl = true }, .expected = 'd' },
        .{ .text = "\x0f", .mods = .{ .ctrl = true }, .expected = 'o' },
        .{ .text = "\x13", .mods = .{ .ctrl = true }, .expected = 's' },
        .{ .text = "\x19", .mods = .{ .ctrl = true }, .expected = 'y' },
        .{ .text = "\x01", .mods = .{ .ctrl = true }, .expected = 'a' },
        .{ .text = "\x1a", .mods = .{ .ctrl = true }, .expected = 'z' },
        .{ .text = "\x03", .mods = .{ .ctrl = true }, .expected = 'c' },
        // Locks are not binding mods and must not block recovery.
        .{
            .text = "\x04",
            .mods = .{ .ctrl = true, .caps_lock = true },
            .expected = 'd',
        },
        .{
            .text = "\x04",
            .mods = .{ .ctrl = true, .num_lock = true },
            .expected = 'd',
        },
        .{
            .text = "\x04",
            .mods = .{ .ctrl = true, .sides = .{ .ctrl = .right } },
            .expected = 'd',
        },
        // Other modifier combos must not recover a letter.
        .{
            .text = "\x04",
            .mods = .{ .ctrl = true, .shift = true },
            .expected = null,
        },
        .{
            .text = "\x04",
            .mods = .{ .ctrl = true, .alt = true },
            .expected = null,
        },
        .{
            .text = "\x04",
            .mods = .{ .ctrl = true, .alt = true, .shift = true },
            .expected = null,
        },
        .{
            .text = "\x04",
            .mods = .{ .ctrl = true, .super = true },
            .expected = null,
        },
        .{ .text = "\x04", .mods = .{ .shift = true }, .expected = null },
        .{ .text = "\x04", .mods = .{ .alt = true }, .expected = null },
        .{ .text = "\x04", .mods = .{}, .expected = null },
        // Text outside the Ctrl+letter C0 range never recovers.
        .{ .text = "\x00", .mods = .{ .ctrl = true }, .expected = null },
        .{ .text = "\x1b", .mods = .{ .ctrl = true }, .expected = null },
        .{ .text = "\x1c", .mods = .{ .ctrl = true }, .expected = null },
        .{ .text = "\x7f", .mods = .{ .ctrl = true }, .expected = null },
        .{ .text = "d", .mods = .{ .ctrl = true }, .expected = null },
        .{ .text = "", .mods = .{ .ctrl = true }, .expected = null },
        .{ .text = "ab", .mods = .{ .ctrl = true }, .expected = null },
        // Tab and Enter also deliver in-range C0 bytes with ctrl held
        // but are not letters; keypad Enter arrives with the extended
        // prefix in the scancode.
        .{ .keycode = 0x1C, .unshifted = 0, .text = "\x0d", .mods = .{ .ctrl = true }, .expected = null },
        .{ .keycode = 0x0F, .unshifted = 0, .text = "\x09", .mods = .{ .ctrl = true }, .expected = null },
        .{ .keycode = 0xE01C, .unshifted = 0, .text = "\x0d", .mods = .{ .ctrl = true }, .expected = null },
        .{ .keycode = 0x0E, .unshifted = 0, .text = "\x08", .mods = .{ .ctrl = true }, .expected = null },
        // A non-ASCII unshifted codepoint means a non-Latin layout:
        // the byte is the position's Latin C0, not that layout's letter.
        .{ .keycode = 0x22, .unshifted = 0x0430, .text = "\x01", .mods = .{ .ctrl = true }, .expected = null },
        // Ctrl+I and Ctrl+M are letters and are recovered by design.
        .{ .keycode = 0x22, .unshifted = 0, .text = "\x09", .mods = .{ .ctrl = true }, .expected = 'i' },
        .{ .keycode = 0x22, .unshifted = 0, .text = "\x0d", .mods = .{ .ctrl = true }, .expected = 'm' },
        // The letter on the semicolon scancode (Colemak O, Dvorak S).
        .{ .keycode = 0x27, .unshifted = 's', .text = "\x13", .mods = .{ .ctrl = true }, .expected = 's' },
        // AltGr-sided ctrl+alt is outside the gate.
        .{
            .keycode = 0x22,
            .unshifted = 0,
            .text = "\x04",
            .mods = .{ .ctrl = true, .alt = true, .sides = .{ .ctrl = .right, .alt = .right } },
            .expected = null,
        },
    };

    for (cases) |case| {
        try testing.expectEqual(
            case.expected,
            windowsCtrlLetter(case.keycode, case.unshifted, case.text, case.mods),
        );
    }
}

test "win32 input: ctrl+letter encodes the layout letter, not the scancode key" {
    const Case = struct {
        event: key.KeyEvent,
        expected: []const u8,
        opts: Options = .{},
    };
    const cases = [_]Case{
        // Colemak: the scancode keys sit at QWERTY positions but the
        // attached letter is what the user typed.
        .{
            .event = .{
                .key = .key_g,
                .mods = .{ .ctrl = true },
                .utf8 = "d",
                .unshifted_codepoint = 'd',
            },
            .expected = "\x04",
        },
        .{
            .event = .{
                .key = .key_y,
                .mods = .{ .ctrl = true },
                .utf8 = "o",
                .unshifted_codepoint = 'o',
            },
            .expected = "\x0f",
        },
        .{
            .event = .{
                .key = .key_d,
                .mods = .{ .ctrl = true },
                .utf8 = "s",
                .unshifted_codepoint = 's',
            },
            .expected = "\x13",
        },
        .{
            .event = .{
                .key = .key_o,
                .mods = .{ .ctrl = true },
                .utf8 = "y",
                .unshifted_codepoint = 'y',
            },
            .expected = "\x19",
        },
        // Dvorak likewise: S lives on the semicolon key.
        .{
            .event = .{
                .key = .semicolon,
                .mods = .{ .ctrl = true },
                .utf8 = "s",
                .unshifted_codepoint = 's',
            },
            .expected = "\x13",
        },
        // Colemak O also lives on the semicolon key.
        .{
            .event = .{
                .key = .semicolon,
                .mods = .{ .ctrl = true },
                .utf8 = "o",
                .unshifted_codepoint = 'o',
            },
            .expected = "\x0f",
        },
        // Ctrl+I and Ctrl+M encode as CSI u once the letter is
        // recovered, matching what the GTK and macOS apprts attach.
        .{
            .event = .{
                .key = .key_i,
                .mods = .{ .ctrl = true },
                .utf8 = "i",
                .unshifted_codepoint = 'i',
            },
            .expected = "\x1b[105;5u",
        },
        .{
            .event = .{
                .key = .key_m,
                .mods = .{ .ctrl = true },
                .utf8 = "m",
                .unshifted_codepoint = 'm',
            },
            .expected = "\x1b[109;5u",
        },
        // Cyrillic: no letter is attached, so the logical-key fallback
        // keeps the position's C0 byte.
        .{
            .event = .{
                .key = .key_a,
                .mods = .{ .ctrl = true },
                .utf8 = "",
                .unshifted_codepoint = 0x0430,
            },
            .expected = "\x01",
        },
        .{
            .event = .{
                .key = .key_d,
                .mods = .{ .ctrl = true },
                .utf8 = "e",
                .unshifted_codepoint = 'e',
            },
            .expected = "\x05",
        },
        // QWERTY is unchanged.
        .{
            .event = .{
                .key = .key_d,
                .mods = .{ .ctrl = true },
                .utf8 = "d",
                .unshifted_codepoint = 'd',
            },
            .expected = "\x04",
        },
        .{
            .event = .{
                .key = .key_c,
                .mods = .{ .ctrl = true },
                .utf8 = "c",
                .unshifted_codepoint = 'c',
            },
            .expected = "\x03",
        },
        // Combos outside the gate attach no letter and keep today's bytes.
        .{
            .event = .{
                .key = .key_g,
                .mods = .{ .ctrl = true, .alt = true },
                .utf8 = "",
                .unshifted_codepoint = 'g',
            },
            .expected = "\x1b\x07",
        },
        .{
            .event = .{
                .key = .key_g,
                .mods = .{ .ctrl = true, .shift = true },
                .utf8 = "",
                .unshifted_codepoint = 'g',
            },
            .expected = "",
        },
        // Pins the encoder's DEC 1036 alt-as-esc behavior; not a key
        // shape the Windows host itself produces.
        .{
            .event = .{
                .key = .key_g,
                .mods = .{ .alt = true },
                .utf8 = "",
                .unshifted_codepoint = 'd',
            },
            .expected = "\x1b" ++ "d",
            .opts = .{ .alt_esc_prefix = true },
        },
    };

    for (cases) |case| {
        var buf: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        try legacy(&writer, case.event, case.opts);
        try testing.expectEqualStrings(case.expected, writer.buffered());
    }
}

test "win32 input: kitty encodes the layout letter for plain ctrl" {
    const Case = struct {
        event: key.KeyEvent,
        expected: []const u8,
    };
    const cases = [_]Case{
        // Colemak Ctrl+D: the scancode key is G but the text is "d".
        .{
            .event = .{
                .key = .key_g,
                .mods = .{ .ctrl = true },
                .utf8 = "d",
                .unshifted_codepoint = 'd',
            },
            .expected = "\x1b[100;5u",
        },
        // Dvorak Ctrl+S: the scancode key is the semicolon key.
        .{
            .event = .{
                .key = .semicolon,
                .mods = .{ .ctrl = true },
                .utf8 = "s",
                .unshifted_codepoint = 's',
            },
            .expected = "\x1b[115;5u",
        },
        // Colemak Ctrl+O lives on the semicolon key (111 = 'o').
        .{
            .event = .{
                .key = .semicolon,
                .mods = .{ .ctrl = true },
                .utf8 = "o",
                .unshifted_codepoint = 'o',
            },
            .expected = "\x1b[111;5u",
        },
        // Cyrillic: no letter attached, so the fallback reports the
        // logical key (1072 = U+0430).
        .{
            .event = .{
                .key = .key_a,
                .mods = .{ .ctrl = true },
                .utf8 = "",
                .unshifted_codepoint = 0x0430,
            },
            .expected = "\x1b[1072;5u",
        },
    };

    for (cases) |case| {
        var buf: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        try kitty(&writer, case.event, .{
            .kitty_flags = .{ .disambiguate = true },
        });
        try testing.expectEqualStrings(case.expected, writer.buffered());
    }
}

test "win32 input: records win over modifyOtherKeys" {
    // ConPTY cannot carry modifyOtherKeys sequences either; the record is
    // the only shape it understands for these keys.
    const opts = Options{
        .win32_input = true,
        .modify_other_keys_state_2 = true,
    };

    var buf: [128]u8 = undefined;

    {
        var writer: std.Io.Writer = .fixed(&buf);
        try encode(&writer, .{ .key = .escape }, opts);
        try testing.expectEqualStrings("\x1b[27;1;27;1;0;1_", writer.buffered());
    }

    {
        var writer: std.Io.Writer = .fixed(&buf);
        try encode(&writer, .{
            .key = .bracket_left,
            .mods = .{ .ctrl = true },
            .utf8 = "[",
            .unshifted_codepoint = '[',
        }, opts);
        try testing.expectEqualStrings("\x1b[219;26;27;1;8;1_", writer.buffered());
    }
}

test "windows: keys with no character dispatch without text" {
    try testing.expect(windowsKeyWithoutCharacter(.{ .key = .escape }));
    try testing.expect(windowsKeyWithoutCharacter(.{
        .key = .bracket_left,
        .mods = .{ .ctrl = true },
        .unshifted_codepoint = '[',
    }));

    // Text keys still wait for their character: that is what carries the
    // shift a layout consumed, and Ctrl+C's C0 byte.
    try testing.expect(!windowsKeyWithoutCharacter(.{ .key = .key_a }));
    try testing.expect(!windowsKeyWithoutCharacter(.{ .key = .enter }));
    try testing.expect(!windowsKeyWithoutCharacter(.{ .key = .bracket_left }));
    // The key enum is the US position; the layout's character decides.
    try testing.expect(!windowsKeyWithoutCharacter(.{
        .key = .bracket_left,
        .mods = .{ .ctrl = true },
        .unshifted_codepoint = 0xFC, // de-DE ü
    }));
    try testing.expect(!windowsKeyWithoutCharacter(.{
        .key = .bracket_left,
        .mods = .{ .ctrl = true },
        .unshifted_codepoint = '/', // Dvorak at scan 0x1A
    }));
    // AltGr arrives as Ctrl+Alt. Even where the layout puts '[' there,
    // it is the user's character, not Ctrl+[.
    try testing.expect(!windowsKeyWithoutCharacter(.{
        .key = .bracket_left,
        .mods = .{ .ctrl = true, .alt = true },
        .unshifted_codepoint = '[',
    }));
    try testing.expect(!windowsKeyWithoutCharacter(.{
        .key = .bracket_left,
        .mods = .{ .shift = true },
    }));

    // A composing key belongs to the IME, not the terminal.
    try testing.expect(!windowsKeyWithoutCharacter(.{
        .key = .escape,
        .composing = true,
    }));
}

test "windows: a dispatched key drops only its own character" {
    try testing.expect(windowsKeyOwnText(0x01, "\x1b"));
    try testing.expect(windowsKeyOwnText(0x1A, "\x1b"));
    try testing.expect(windowsKeyOwnText(0x1A, "["));
    try testing.expect(!windowsKeyOwnText(0x1A, "a"));
    try testing.expect(!windowsKeyOwnText(0x1A, "[]"));
    try testing.expect(!windowsKeyOwnText(0x27, "["));
    try testing.expect(!windowsKeyOwnText(0x01, "["));
}

test "windows: text consumes shift, and ctrl with alt only as a pair" {
    const none: key.Mods = .{};
    try testing.expectEqual(
        key.Mods{ .shift = true },
        windowsConsumedModsForText(.{ .shift = true }, none),
    );
    try testing.expectEqual(
        key.Mods{ .ctrl = true, .alt = true },
        windowsConsumedModsForText(.{ .ctrl = true, .alt = true }, none),
    );
    try testing.expectEqual(
        key.Mods{ .ctrl = true, .alt = true, .shift = true },
        windowsConsumedModsForText(.{ .ctrl = true, .alt = true, .shift = true }, none),
    );
    try testing.expectEqual(none, windowsConsumedModsForText(.{ .ctrl = true }, none));
    try testing.expectEqual(none, windowsConsumedModsForText(.{ .alt = true }, none));
    try testing.expectEqual(
        key.Mods{ .ctrl = true, .alt = true },
        windowsConsumedModsForText(.{ .ctrl = true, .alt = true, .super = true }, none),
    );

    const incoming = windowsConsumedModsForText(.{}, .{ .caps_lock = true });
    try testing.expect(incoming.caps_lock);
}

#if TESTSEAM
using System;
using System.Text;
using System.Threading.Tasks;
using Ghostty.Core.Tabs;
using Ghostty.Panes;

namespace Ghostty.Testing;

/// <summary>
/// The terminal family: a pane's viewport text and history read straight
/// from libghostty, its binding-action scroll, the shell-facing input ops
/// (text, character, key, retire and pointer) and the wheel. The ops that
/// can put bytes or input into a live shell sit behind the host's input
/// opt-in first; the read-only viewport ops do not.
/// </summary>
internal static class TestSeamTerminalOps
{
    internal static void Register(
        TestSeamOpRegistry registry, MainWindow window, bool inputAllowed)
    {
        var handlers = new Handlers(window, inputAllowed);
        registry.Register("host-key", false, handlers.TerminalKey);
        registry.Register("mouse", false, handlers.Mouse);
        registry.Register("mouse-pos", false, handlers.Mouse);
        registry.Register("screen-history", false, handlers.ScreenHistory);
        registry.Register("screen-scroll", false, handlers.ScreenScroll);
        registry.Register("screen-text", false, handlers.ScreenText);
        registry.Register("scroll", false, handlers.Scroll);
        registry.Register("send-text", false, handlers.SendText);
        registry.Register("terminal-character", false, handlers.TerminalCharacter);
        registry.Register("terminal-key", false, handlers.TerminalKey);
        registry.Register("terminal-retire", false, handlers.TerminalRetire);
    }

    private sealed class Handlers(MainWindow window, bool inputAllowed)
    {
        internal Task<string> ScreenText(TestSeamRequest request)
        {
            // Read-only: a leaf's viewport as libghostty sees it,
            // flattened from the cell grid, with the cursor's grid
            // position. leaf=-1 reads the active leaf. A capture
            // harness pairs this with pixels to separate "the buffer
            // never got the text" (this is missing) from "the buffer
            // has it and the frame does not" (this is present).
            var index = request.Int("index", -1);
            if (TestSeam.TabAt(window.TabManager, index) is not { } tab)
            {
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op, $"no tab at index {index}"));
            }
            var host = (PaneHost)tab.PaneHost;
            var terminal = host.TestSeamLeafTerminal(
                request.Int("leaf", -1))
                ?? host.ActiveLeaf.Terminal();
            if (terminal.SurfaceHandle == IntPtr.Zero)
            {
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op, $"tab {index} has no live surface"));
            }
            var grid = Interop.NativeMethods.SurfaceReadCells(
                new Interop.GhosttySurface(terminal.SurfaceHandle));
            if (grid is null)
            {
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op, $"tab {index} cell read failed"));
            }
            var g = grid.Value;
            var text = CellsToViewportText(g);
            return Task.FromResult(TestSeamResponse.Ok(request.Op, json =>
            {
                json.WriteNumber("index", index);
                json.WriteNumber("leaf", request.Int("leaf", -1));
                json.WriteNumber("rows", g.Rows);
                json.WriteNumber("cols", g.Cols);
                json.WriteNumber("cursorRow", g.CursorRow);
                json.WriteNumber("cursorCol", g.CursorCol);
                json.WriteBoolean("cursorInViewport", g.CursorInViewport);
                json.WriteString("text", text);
            }));
        }

        internal Task<string> ScreenHistory(TestSeamRequest request)
        {
            // Read-only: the PRIMARY screen's row counts from the app's own
            // page list. Read by key, never the active screen, so an
            // alternate-screen excursion is measured against primary history
            // (which never retains scrollback). Omitted index = active tab,
            // matching send-text; callers may pass an explicit tab index.
            var manager = window.TabManager;
            var index = request.Int("index", manager.IndexOf(manager.ActiveTab));
            if (TestSeam.TabAt(manager, index) is not { } tab)
            {
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op, $"no tab at index {index}"));
            }
            var host = (PaneHost)tab.PaneHost;
            var terminal = host.TestSeamLeafTerminal(
                request.Int("leaf", -1))
                ?? host.ActiveLeaf.Terminal();
            if (terminal.SurfaceHandle == IntPtr.Zero)
            {
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op, $"tab {index} has no live surface"));
            }
            var history = Interop.NativeMethods.SurfaceReadHistory(
                new Interop.GhosttySurface(terminal.SurfaceHandle));
            if (history is null)
            {
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op, $"tab {index} history read failed"));
            }
            var h = history.Value;
            return Task.FromResult(TestSeamResponse.Ok(request.Op, json =>
            {
                json.WriteNumber("index", index);
                json.WriteNumber("leaf", request.Int("leaf", -1));
                json.WriteNumber("totalLines", h.TotalLines);
                json.WriteNumber("screenLines", h.ScreenLines);
            }));
        }

        internal Task<string> ScreenScroll(TestSeamRequest request)
        {
            // Scrolls one leaf's viewport through the real
            // binding-action path (no key input) and returns the viewport
            // text. `row` is optional; -1 reads the current viewport
            // without scrolling, and a row past the end clamps to the
            // active viewport (the bottom). `scroll_to_row:N` is
            // synchronous (`scroll_to_bottom` queues to the IO thread and
            // would race the read).
            var manager = window.TabManager;
            var index = request.Int("index", -1);
            if (TestSeam.TabAt(manager, index) is not { } tab)
            {
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op, $"no tab at index {index}"));
            }
            var host = (PaneHost)tab.PaneHost;
            var terminal = host.TestSeamLeafTerminal(
                request.Int("leaf", -1))
                ?? host.ActiveLeaf.Terminal();
            if (terminal.SurfaceHandle == IntPtr.Zero)
            {
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op, $"tab {index} has no live surface"));
            }
            var handle = new Interop.GhosttySurface(terminal.SurfaceHandle);
            var row = request.Int("row", -1);
            if (row >= 0)
            {
                var action = $"scroll_to_row:{row}";
                var actionBytes = Encoding.UTF8.GetBytes(action);
                bool applied;
                unsafe
                {
                    fixed (byte* p = actionBytes)
                    {
                        applied = Interop.NativeMethods.SurfaceBindingAction(
                            handle, p, (UIntPtr)actionBytes.Length);
                    }
                }
                if (!applied)
                {
                    return Task.FromResult(TestSeamResponse.Error(
                        request.Op, $"binding action '{action}' refused"));
                }
            }
            var grid = Interop.NativeMethods.SurfaceReadCells(handle);
            if (grid is null)
            {
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op, $"tab {index} cell read failed"));
            }
            var g = grid.Value;
            var text = CellsToViewportText(g);
            return Task.FromResult(TestSeamResponse.Ok(request.Op, json =>
            {
                json.WriteNumber("index", index);
                json.WriteNumber("leaf", request.Int("leaf", -1));
                json.WriteNumber("row", row);
                json.WriteNumber("rows", g.Rows);
                json.WriteNumber("cols", g.Cols);
                json.WriteNumber("cursorRow", g.CursorRow);
                json.WriteNumber("cursorCol", g.CursorCol);
                json.WriteBoolean("cursorInViewport", g.CursorInViewport);
                json.WriteString("text", text);
            }));
        }

        internal Task<string> SendText(TestSeamRequest request)
        {
            // The one op that is not "drive the UI". Bytes handed to a
            // live shell are commands run as the user, so this is a
            // different power from every other op here and carries its
            // own opt-in. A harness that drags tabs does not set it, and
            // therefore cannot be turned into a shell by whatever reaches
            // the pipe.
            if (!inputAllowed)
            {
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op, $"send-text is off; set {TestSeam.InputEnvVar}=1 to arm it"));
            }
            var text = request.String("text");
            if (string.IsNullOrEmpty(text))
            {
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op, "send-text needs text"));
            }
            var manager = window.TabManager;
            var index = request.Int("index", manager.IndexOf(manager.ActiveTab));
            if (TestSeam.TabAt(manager, index) is not { } tab)
            {
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op, $"no tab at index {index}"));
            }
            // The shell's own input path: one ghostty_surface_text on the
            // pane the tab is focused on. "\n" is spelled out by the
            // driver as "\r" -- a submitted line is the caller's decision,
            // not this op's.
            if (!tab.PaneHost.ActiveLeaf.Terminal().TestSeamSendText(text))
            {
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op, $"tab {index} has no live surface"));
            }
            return Task.FromResult(TestSeam.OkWithState(window, manager, request.Op));
        }

        internal Task<string> TerminalCharacter(TestSeamRequest request)
        {
            // One character through a pane's real post-guard character
            // decision, in process: the handler half of a WM_CHAR. A
            // character the arm does not drop reaches the shell, which
            // is send-text's power, so it shares send-text's opt-in.
            if (!inputAllowed)
            {
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op,
                    $"terminal-character is off; set {TestSeam.InputEnvVar}=1 to arm it"));
            }
            var text = request.String("char");
            if (string.IsNullOrEmpty(text))
            {
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op, "terminal-character needs char"));
            }
            if (TestSeam.LeafTerminal(window.TabManager, request.Args) is not { } terminal)
            {
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op, "no such tab or leaf"));
            }
            var before = terminal.TestSeamConsumedCloseArm;
            var suppressed = terminal.TestSeamCharacter(text[0]);
            return Task.FromResult(TestSeamResponse.Ok(request.Op, json =>
            {
                json.WriteString("armedBefore", before.ToString());
                json.WriteBoolean("suppressed", suppressed);
                json.WriteString("armed", terminal.TestSeamConsumedCloseArm.ToString());
            }));
        }

        internal Task<string> TerminalKey(TestSeamRequest request)
        {
            // The KeyDown/KeyUp halves of a key event, in process: the
            // retire OnKeyDown runs first (the release leg carries it
            // too, which a real OnKeyUp does not; HandleKeyUp reads
            // nothing it touches) and the same
            // ghostty_surface_key forward SendKeyCore makes, with the
            // scancode derived the same way from the virtual key (a
            // KeyRoutedEventArgs cannot be constructed in process).
            // `terminal-key` forwards straight to SendKeyCore;
            // `host-key` takes OnKeyDown's or OnKeyUp's real decision
            // below its routing gates, so the armed restart offer is
            // consulted before the WindowsOnly residual table -- the
            // path a user's key actually takes. `host-key` drives
            // press and release only; a repeat has no decision of its
            // own and is refused rather than forwarded blind.
            // char= delivers the WM_CHAR half right after, the order a
            // real press delivers them in, through the same
            // HandleCharacter the terminal-character op drives. A key
            // that reaches a live shell is send-text's power, so this
            // shares its opt-in. Non-extended keys only unless
            // extended=1.
            if (!inputAllowed)
            {
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op, $"terminal-key is off; set {TestSeam.InputEnvVar}=1 to arm it"));
            }
            var vk = request.Int("vk", -1);
            if (vk is < 0 or > 0xFF)
            {
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op, "vk must be a virtual-key code 0..255"));
            }
            var mods = Ghostty.Core.Interop.GhosttyMods.None;
            if (request.Bool("shift", false))
                mods |= Ghostty.Core.Interop.GhosttyMods.Shift;
            if (request.Bool("ctrl", false))
                mods |= Ghostty.Core.Interop.GhosttyMods.Ctrl;
            if (request.Bool("alt", false))
                mods |= Ghostty.Core.Interop.GhosttyMods.Alt;
            if (request.Bool("win", false))
                mods |= Ghostty.Core.Interop.GhosttyMods.Super;
            var action = request.String("action") == "release"
                ? Ghostty.Core.Interop.GhosttyInputAction.Release
                : Ghostty.Core.Interop.GhosttyInputAction.Press;
            if (TestSeam.LeafTerminal(window.TabManager, request.Args) is not { } terminal)
            {
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op, "no such tab or leaf"));
            }
            var extended = request.Bool("extended", false);
            // The key's own character, named so the encoder can decide a key report from
            // text per mode. Zero (absent) is the real path's shape: key event, then text.
            var unshifted = request.Int("unshifted", 0);
            if (unshifted < 0 || unshifted > 0x10FFFF)
            {
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op, "unshifted must be a Unicode codepoint"));
            }
            var handled = request.Op == "host-key"
                ? terminal.TestSeamKeyDownViaHost(
                    (Windows.System.VirtualKey)vk, mods, action, extended)
                : terminal.TestSeamKeyDown(
                    (Windows.System.VirtualKey)vk, mods, action, extended, (uint)unshifted);
            bool? suppressed = null;
            if (request.String("char") is { Length: > 0 } ch)
                suppressed = terminal.TestSeamCharacter(ch[0]);
            return Task.FromResult(TestSeamResponse.Ok(request.Op, json =>
            {
                json.WriteNumber("vk", vk);
                json.WriteBoolean("handled", handled);
                if (suppressed is { } s) json.WriteBoolean("suppressed", s);
            }));
        }

        internal Task<string> TerminalRetire(TestSeamRequest request)
        {
            // The retire a real key press performs as OnKeyDown's first
            // statement, on one pane.
            if (TestSeam.LeafTerminal(window.TabManager, request.Args) is not { } terminal)
            {
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op, "no such tab or leaf"));
            }
            var wasArmed = terminal.RetireStaleCharacterSuppress();
            return Task.FromResult(TestSeamResponse.Ok(request.Op, json =>
            {
                json.WriteBoolean("wasArmed", wasArmed);
                json.WriteString("armed", terminal.TestSeamConsumedCloseArm.ToString());
            }));
        }

        internal Task<string> Mouse(TestSeamRequest request)
        {
            // The pointer and the buttons, two calls below the framework: the same
            // ghostty_surface_mouse_pos/mouse_button calls a real pointer event reaches, with
            // modifiers passed because no key is held. Nothing is focused and no OS input is
            // synthesized, so a harness can drive these while the user works.
            if (!inputAllowed)
            {
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op, $"{request.Op} is off; set {TestSeam.InputEnvVar}=1 to arm it"));
            }
            var manager = window.TabManager;
            var index = request.Int("index", manager.IndexOf(manager.ActiveTab));
            if (TestSeam.TabAt(manager, index) is not { } tab)
            {
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op, $"no tab at index {index}"));
            }
            var terminal = tab.PaneHost.ActiveLeaf.Terminal();
            var mods = Ghostty.Core.Interop.GhosttyMods.None;
            if (request.Bool("shift", false)) mods |= Ghostty.Core.Interop.GhosttyMods.Shift;
            if (request.Bool("ctrl", false)) mods |= Ghostty.Core.Interop.GhosttyMods.Ctrl;
            if (request.Bool("alt", false)) mods |= Ghostty.Core.Interop.GhosttyMods.Alt;
            if (request.Op == "mouse-pos")
            {
                // The pointer's own coordinates: a drag needs motion between its press and
                // release, and two centre moves are one point. -1 means the pane's centre.
                var size = terminal.TestSeamPanelSize;
                var x = request.Int("x", -1);
                var y = request.Int("y", -1);
                if (!terminal.TestSeamMousePos(
                        x >= 0 ? x : size.Width / 2,
                        y >= 0 ? y : size.Height / 2,
                        mods))
                {
                    return Task.FromResult(TestSeamResponse.Error(
                        request.Op, $"tab {index} has no live surface"));
                }
                return Task.FromResult(TestSeam.OkWithState(window, manager, request.Op));
            }
            var action = request.String("action");
            var state = action switch
            {
                "press" => Ghostty.Core.Interop.GhosttyMouseState.Press,
                "release" => Ghostty.Core.Interop.GhosttyMouseState.Release,
                _ => (Ghostty.Core.Interop.GhosttyMouseState?)null,
            };
            if (state is null)
            {
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op, "action must be press or release"));
            }
            // The probes number buttons as X11 does (1 left, 2 middle, 3 right); Ghostty's enum
            // orders them by its own bit history (Right = 2, Middle = 3), so map by name.
            var button = request.Int("button", 1) switch
            {
                1 => Ghostty.Core.Interop.GhosttyMouseButton.Left,
                2 => Ghostty.Core.Interop.GhosttyMouseButton.Middle,
                3 => Ghostty.Core.Interop.GhosttyMouseButton.Right,
                _ => (Ghostty.Core.Interop.GhosttyMouseButton?)null,
            };
            if (button is null)
            {
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op, "button must be 1, 2 or 3"));
            }
            if (!terminal.TestSeamMouseButton(state.Value, button.Value, mods))
            {
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op, $"tab {index} has no live surface"));
            }
            return Task.FromResult(TestSeam.OkWithState(window, manager, request.Op));
        }

        internal async Task<string> Scroll(TestSeamRequest request)
        {
            // The wheel, one call below the framework: the discrete
            // notches OnPointerWheelChanged hands libghostty, with no
            // pointer over anything and nothing focused.
            var notches = request.Int("notches", 0);
            if (notches is 0 or < -50 or > 50)
            {
                return TestSeamResponse.Error(
                    request.Op, "notches must be -50..50 and not 0");
            }
            var manager = window.TabManager;
            var index = request.Int("index", manager.IndexOf(manager.ActiveTab));
            if (TestSeam.TabAt(manager, index) is not { } tab)
            {
                return TestSeamResponse.Error(
                    request.Op, $"no tab at index {index}");
            }
            var terminal = tab.PaneHost.ActiveLeaf.Terminal();
            var before = terminal.TestSeamViewport;
            if (!terminal.TestSeamScroll(notches))
            {
                return TestSeamResponse.Error(
                    request.Op, $"tab {index} has no live surface");
            }
            // libghostty reports the new viewport from its own thread, so
            // the ack waits (briefly) for the offset to move. It may not:
            // at the top or bottom there is nowhere to go, which the
            // driver judges from the numbers.
            var after = before;
            var deadline = Environment.TickCount64 + 1_500;
            while (Environment.TickCount64 < deadline)
            {
                await Task.Delay(30);
                after = terminal.TestSeamViewport;
                if (after.Offset != before.Offset) break;
            }
            return TestSeamResponse.Ok(request.Op, json =>
            {
                json.WriteStartObject("viewport");
                json.WriteNumber("total", after.Total);
                json.WriteNumber("len", after.Len);
                json.WriteNumber("offsetBefore", before.Offset);
                json.WriteNumber("offsetAfter", after.Offset);
                json.WriteEndObject();
                TestSeam.WriteState(json, window, manager);
            });
        }
    }

    /// <summary>
    /// Flatten a surface's cell grid into the viewport text the screen ops
    /// return. The ui-liveness search walks its own row because it looks for
    /// a needle, not the whole viewport.
    /// </summary>
    private static string CellsToViewportText(in CellGrid g)
    {
        var sb = new System.Text.StringBuilder((g.Rows + 1) * g.Cols);
        for (var y = 0; y < g.Rows; y++)
        {
            for (var x = 0; x < g.Cols; x++)
            {
                var cp = g.Cells[y * g.Cols + x].Codepoint;
                sb.Append(cp == 0 ? ' ' : (char)cp);
            }
            sb.Append('\n');
        }
        return sb.ToString();
    }
}
#endif

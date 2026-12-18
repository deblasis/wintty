#if TESTSEAM
using System;
using System.Threading.Tasks;
using Ghostty.Panes;

namespace Ghostty.Testing;

/// <summary>
/// The surface family: refresh, size, memory, dormancy, creation fault and
/// state, colours and focus for a tab's terminal surface. Reads answer with
/// no native call on a zero handle, and surface-state is the one observer:
/// a poll that forced a layout pass would share the creation path it is
/// polling.
/// </summary>
internal static class TestSeamSurfaceOps
{
    internal static void Register(
        TestSeamOpRegistry registry, MainWindow window, bool inputAllowed)
    {
        var handlers = new Handlers(window, inputAllowed);
        registry.Register("surface-colors", false, handlers.Colors);
        registry.Register("surface-dormant", false, handlers.Dormant);
        registry.Register("surface-fault", false, handlers.Fault);
        registry.Register("surface-focus", false, handlers.Focus);
        registry.Register("surface-mem", false, handlers.Mem);
        registry.Register("surface-refresh", false, handlers.Refresh);
        registry.Register("surface-size", false, handlers.Size);
        registry.Register("surface-state", true, handlers.State);
    }

    private sealed class Handlers(MainWindow window, bool inputAllowed)
    {
        internal Task<string> Refresh(TestSeamRequest request)
        {
            // Ask libghostty to schedule a fresh frame for the tab's active
            // pane. A capture harness uses it to separate "the cells hold the
            // text but no frame presented it" (refresh revives the text) from
            // "the cells never got the text" (refresh changes nothing).
            // Read-only.
            if (LiveSurface(request, out var handle) is { } refused) return refused;
            Interop.NativeMethods.SurfaceRefresh(new Interop.GhosttySurface(handle));
            return WaitAndAnswer(request);
        }

        internal Task<string> Size(TestSeamRequest request)
        {
            // The size libghostty holds for a tab's active pane (the size its
            // pty was last told) and the size it was created at (the size its
            // pty started with). Read-only. A pane whose surface does not
            // exist yet answers live=false: no pty has been started, which is a
            // state and not an error.
            var index = request.Int("index", -1);
            if (TestSeam.TabAt(window.TabManager, index) is not { } tab)
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op, $"no tab at index {index}"));
            var terminal = tab.PaneHost.ActiveLeaf.Terminal();
            var handle = terminal.SurfaceHandle;
            var scale = terminal.TestSeamCompositionScale;
            if (handle == IntPtr.Zero)
            {
                return Task.FromResult(TestSeamResponse.Ok(request.Op, json =>
                {
                    json.WriteBoolean("live", false);
                    json.WriteNumber("scale", scale);
                }));
            }
            var sz = Interop.NativeMethods.SurfaceSize(new Interop.GhosttySurface(handle));
            var spawn = terminal.SpawnSize;
            return Task.FromResult(TestSeamResponse.Ok(request.Op, json =>
            {
                json.WriteBoolean("live", true);
                json.WriteNumber("scale", scale);
                json.WriteNumber("cols", sz.Columns);
                json.WriteNumber("rows", sz.Rows);
                json.WriteNumber("widthPx", sz.WidthPx);
                json.WriteNumber("heightPx", sz.HeightPx);
                json.WriteNumber("cellWidthPx", sz.CellWidthPx);
                json.WriteNumber("cellHeightPx", sz.CellHeightPx);
                json.WriteNumber("spawnCols", spawn.Cols);
                json.WriteNumber("spawnRows", spawn.Rows);
                json.WriteNumber("spawnWidthPx", spawn.WidthPx);
                json.WriteNumber("spawnHeightPx", spawn.HeightPx);
            }));
        }

        internal Task<string> Mem(TestSeamRequest request)
        {
            if (LiveSurface(request, out var handle) is { } refused) return refused;
            var s = Interop.NativeMethods.GetSurfaceMemoryStats(
                new Interop.GhosttySurface(handle));
            return Task.FromResult(TestSeamResponse.Ok(request.Op, json =>
            {
                json.WriteNumber("totalPages", s.TotalPages);
                json.WriteNumber("compressedPages", s.CompressedPages);
                json.WriteNumber("residentRawBytes", s.ResidentRawBytes);
                json.WriteNumber("decommittedRawBytes", s.DecommittedRawBytes);
                json.WriteNumber("encodedBytes", s.EncodedBytes);
                json.WriteNumber("activitySerial", s.ActivitySerial);
            }));
        }

        internal Task<string> Dormant(TestSeamRequest request)
        {
            // Tier C dormancy driver: "go" asks the surface's terminal to
            // freeze into its snapshot (fire-and-forget across the IO thread;
            // read back with "check", which a harness polls), "check" only
            // reads the flag. The product trigger is deliberately unwired, so
            // this op is the only driver the dormancy machinery has.
            if (LiveSurface(request, out var handle) is { } refused) return refused;
            var mode = request.String("mode") ?? "go";
            var sent = false;
            if (mode == "go")
            {
                sent = Interop.NativeMethods.SurfaceGoDormant(
                    new Interop.GhosttySurface(handle));
            }
            else if (mode != "check")
            {
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op, $"unknown mode '{mode}' (go or check)"));
            }
            return Task.FromResult(TestSeamResponse.Ok(request.Op, json =>
            {
                json.WriteBoolean("sent", sent);
                json.WriteBoolean("dormant", Interop.NativeMethods.SurfaceIsDormant(
                    new Interop.GhosttySurface(handle)));
            }));
        }

        internal Task<string> Fault(TestSeamRequest request)
        {
            // Reproduce the GPU-less startup crash's precondition on healthy
            // hardware: the next N surface creations report what libghostty
            // reports when the renderer device cannot be built (a zero
            // handle). {"count": N} arms N failures, {"count": 0} disarms.
            // Strict numeric parse on purpose: the lenient reader would take a
            // missing or non-numeric count as 0 and silently disarm, which is
            // indistinguishable from an armed one.
            if (!request.Args.TryGetProperty("count", out var countEl)
                || countEl.ValueKind != System.Text.Json.JsonValueKind.Number
                || !countEl.TryGetInt32(out var count)
                || count < 0)
            {
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op,
                    "surface-fault needs a non-negative integer count (0 disarms)"));
            }
            Controls.TerminalControl.TestSeamFaultSurfaceNew = count;
            return Task.FromResult(TestSeamResponse.Ok(
                request.Op, json => json.WriteNumber("armed", count)));
        }

        internal Task<string> State(TestSeamRequest request)
        {
            // Readback for the surface-creation retry: what the fault left
            // behind, with no native call on a zero handle. retriesLeft is -1
            // when no retry is armed; attempted says whether a creation ever
            // ran, so "never attempted" (false/-1) is distinguishable from
            // "gave up" (true/-1). leaf (optional) reads a specific leaf
            // instead of the active one; panelW/panelH report the measured size
            // the creation gate keys on (zero = never measured).
            var index = request.Int("index", -1);
            if (TestSeam.TabAt(window.TabManager, index) is not { } tab)
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op, $"no tab at index {index}"));
            var stateHost = (PaneHost)tab.PaneHost;
            var terminal = stateHost.TestSeamLeafTerminal(request.Int("leaf", -1))
                ?? tab.PaneHost.ActiveLeaf.Terminal();
            var panelSize = terminal.TestSeamPanelSize;
            return Task.FromResult(TestSeamResponse.Ok(request.Op, json =>
            {
                json.WriteNumber("index", index);
                json.WriteBoolean("hasSurface", terminal.TestSeamHasSurface);
                json.WriteBoolean("attempted", terminal.TestSeamSurfaceAttempted);
                json.WriteNumber("retriesLeft", terminal.TestSeamSurfaceRetriesLeft);
                json.WriteNumber("panelW", panelSize.Width);
                json.WriteNumber("panelH", panelSize.Height);
            }));
        }

        internal Task<string> Colors(TestSeamRequest request)
        {
            // The renderer's config-derived pair and generation for one leaf.
            // A dormant surface is woken by the native read; a leaf with no
            // surface answers hasSurface:false without a native call. The leaf
            // indexes the ACTIVE tab's host: there is no tab argument here.
            var index = request.Int("index", -1);
            var host = window.TestSeamActivePaneHost;
            var terminal = index >= 0
                ? host.TestSeamLeafTerminal(index)
                : host.TestSeamLeafTerminal(host.TestSeamActiveLeafIndex);
            return Task.FromResult(TestSeamResponse.Ok(request.Op, json =>
            {
                if (terminal is null || terminal.SurfaceHandle == IntPtr.Zero)
                {
                    json.WriteBoolean("hasSurface", false);
                }
                else
                {
                    // One lock acquisition for the pair and generation: three
                    // separate reads can mix two config swaps.
                    var colors = terminal.TestSeamSurfaceColors;
                    json.WriteBoolean("hasSurface", true);
                    TestSeam.WriteHex(json, "background", colors.Background);
                    TestSeam.WriteHex(json, "foreground", colors.Foreground);
                    json.WriteNumber("generation", colors.Generation);
                }
            }));
        }

        internal Task<string> Focus(TestSeamRequest request)
        {
            // Focus lost/gained through the app's real focus-state setter
            // (TerminalControl.SetFocusState, what OnGotFocus and OnLostFocus
            // call), so the terminal's focus-reporting mode (1004) answers
            // CSI O / CSI I on the pty. A change the shell can see, so this
            // shares terminal-key's opt-in, and the gate runs before the
            // terminal lookup.
            if (!inputAllowed)
            {
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op,
                    $"surface-focus is off; set {TestSeam.InputEnvVar}=1 to arm it"));
            }
            if (TestSeam.LeafTerminal(window.TabManager, request.Args) is not { } terminal)
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op, "no such tab or leaf"));
            var state = terminal.TestSeamSetFocus(request.Bool("focused", false));
            if (state is null)
                return Task.FromResult(TestSeamResponse.Error(request.Op, "the surface is gone"));
            return Task.FromResult(TestSeamResponse.Ok(
                request.Op, json => json.WriteBoolean("focused", state.Value)));
        }

        /// <summary>
        /// The tab at args.index and its active leaf's live surface handle.
        /// No such tab, or no live surface, answers the op with the refusal
        /// the family has always sent; the three ops that act on a surface
        /// all go through here so those two texts have one home.
        /// </summary>
        private Task<string>? LiveSurface(
            TestSeamRequest request, out IntPtr handle)
        {
            handle = IntPtr.Zero;
            var index = request.Int("index", -1);
            if (TestSeam.TabAt(window.TabManager, index) is not { } tab)
            {
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op, $"no tab at index {index}"));
            }
            handle = tab.PaneHost.ActiveLeaf.Terminal().SurfaceHandle;
            if (handle == IntPtr.Zero)
            {
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op, $"tab {index} has no live surface"));
            }
            return null;
        }

        /// <summary>
        /// One low-priority turn, so the frame the op asked for has had the
        /// chance to present before the ack goes out.
        /// </summary>
        private async Task<string> WaitAndAnswer(TestSeamRequest request)
        {
            await TestSeam.WaitForLowPriorityAsync(window.DispatcherQueue);
            return TestSeamResponse.Ok(request.Op);
        }
    }
}
#endif

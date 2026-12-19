#if TESTSEAM
using System;
using System.Threading.Tasks;
using Ghostty.Panes;

namespace Ghostty.Testing;

/// <summary>
/// The clipboard family: arming the one-grant answer for an OSC 52
/// clipboard-read prompt on a live surface, and reading the grant's
/// answered/pending counters. clipboard-grants is read-only (observer);
/// clipboard-answer acts on a live shell and sits behind the input opt-in.
/// </summary>
internal static class TestSeamClipboardOps
{
    internal static void Register(
        TestSeamOpRegistry registry, MainWindow window, bool inputAllowed)
    {
        var handlers = new Handlers(window, inputAllowed);
        registry.Register("clipboard-answer", false, handlers.Answer);
        registry.Register("clipboard-grants", true, handlers.Grants);
    }

    private sealed class Handlers(MainWindow window, bool inputAllowed)
    {
        internal Task<string> Answer(TestSeamRequest request)
        {
            // Arms ONE grant that answers the next OSC 52 clipboard-read prompt from the
            // named tab/leaf with Allow (never remember), so an unattended run can observe
            // the reply a person would have allowed. A grant decides a security prompt, so
            // it sits behind the input opt-in like the other ops that act on a live shell.
            // It is scoped to that surface and lapses after a minute: a read from another
            // pane, or one arriving once the harness has moved on, is prompted as usual. The
            // grant never touches the configured default.
            if (!inputAllowed)
            {
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op,
                    $"clipboard-answer is off; set {TestSeam.InputEnvVar}=1 to arm it"));
            }
            var manager = window.TabManager;
            var index = request.Int("index", manager.IndexOf(manager.ActiveTab));
            if (TestSeam.TabAt(manager, index) is not { } tab)
            {
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op, $"no tab at index {index}"));
            }
            var host = (Panes.PaneHost)tab.PaneHost;
            var terminal = host.TestSeamLeafTerminal(request.Int("leaf", -1))
                ?? host.ActiveLeaf.Terminal();
            if (terminal.SurfaceHandle == IntPtr.Zero)
            {
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op, $"tab {index} has no live surface"));
            }
            Ghostty.Core.Clipboard.SeamClipboardGrant.Current.Arm(
                terminal.SurfaceHandle, TimeSpan.FromSeconds(60));
            return Task.FromResult(TestSeamResponse.Ok(request.Op, json =>
            {
                json.WriteNumber("pending",
                    Ghostty.Core.Clipboard.SeamClipboardGrant.Current.IsArmed ? 1 : 0);
            }));
        }

        internal Task<string> Grants(TestSeamRequest request)
        {
            // Read-only: how many prompts the seam grant has answered and whether one is
            // still waiting. The collector cites the grant a reading ran under.
            var grant = Ghostty.Core.Clipboard.SeamClipboardGrant.Current;
            return Task.FromResult(TestSeamResponse.Ok(request.Op, json =>
            {
                json.WriteNumber("grants", grant.Grants);
                json.WriteNumber("pending", grant.IsArmed ? 1 : 0);
            }));
        }
    }
}
#endif

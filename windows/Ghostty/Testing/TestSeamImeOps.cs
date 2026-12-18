#if TESTSEAM
using System;
using System.Threading.Tasks;
using Ghostty.Controls;

namespace Ghostty.Testing;

/// <summary>
/// The IME composition family: trace, settle tuning and synthetic composition
/// events for a terminal leaf. Each op keeps its own input-gate and payload
/// rules; the registry only supplies the exact wire name and the shared
/// request/response helpers.
/// </summary>
internal static class TestSeamImeOps
{
    internal static void Register(
        TestSeamOpRegistry registry, MainWindow window, bool inputAllowed)
    {
        var handlers = new Handlers(window, inputAllowed);
        registry.Register("ime-trace", false, handlers.Trace);
        registry.Register("ime-trace-clear", false, handlers.TraceClear);
        registry.Register("ime-settle-interval", false, handlers.SettleInterval);
        registry.Register("ime-settle-fallback", false, handlers.SettleFallback);
        registry.Register("ime-settle-final-grace", false, handlers.SettleFinalGrace);
        registry.Register("ime-set-text", false, handlers.SetText);
        registry.Register("ime-started", false, handlers.Started);
        registry.Register("ime-changed", false, handlers.Changed);
        registry.Register("ime-ended", false, handlers.Ended);
        registry.Register("ime-commit", false, handlers.Commit);
        registry.Register("ime-cancel", false, handlers.Cancel);
        registry.Register("ime-char", false, handlers.Char);
        registry.Register("ime-key", false, handlers.Key);
        registry.Register("ime-state", false, handlers.State);
    }

    private sealed class Handlers(MainWindow window, bool inputAllowed)
    {
        internal Task<string> Trace(TestSeamRequest request) =>
            Task.FromResult(TraceJson(request, clear: false));

        internal Task<string> TraceClear(TestSeamRequest request) =>
            Task.FromResult(TraceJson(request, clear: true));

        internal Task<string> SettleInterval(TestSeamRequest request)
        {
            if (Gate(request) is { } gated) return Task.FromResult(gated);
            var ms = request.Int("ms", 20);
            if (ms < 1 || ms > 5000)
                return Task.FromResult(TestSeamResponse.Error(request.Op, "ms must be 1..5000"));
            TerminalControl.ImeSettlePollMs = ms;
            return Task.FromResult(TestSeamResponse.Ok(
                request.Op, json => json.WriteNumber("ms", ms)));
        }

        internal Task<string> SettleFallback(TestSeamRequest request)
        {
            if (Gate(request) is { } gated) return Task.FromResult(gated);
            var ms = request.Int("ms", 1000);
            if (ms < 1 || ms > 5000)
                return Task.FromResult(TestSeamResponse.Error(request.Op, "ms must be 1..5000"));
            TerminalControl.ImeSettleFallbackMs = ms;
            return Task.FromResult(TestSeamResponse.Ok(
                request.Op, json => json.WriteNumber("ms", ms)));
        }

        internal Task<string> SettleFinalGrace(TestSeamRequest request)
        {
            if (Gate(request) is { } gated) return Task.FromResult(gated);
            var ms = request.Int("ms", 50);
            if (ms < 0 || ms > 5000)
                return Task.FromResult(TestSeamResponse.Error(request.Op, "ms must be 0..5000"));
            TerminalControl.ImeSettleFinalGraceMs = ms;
            return Task.FromResult(TestSeamResponse.Ok(
                request.Op, json => json.WriteNumber("ms", ms)));
        }

        internal Task<string> SetText(TestSeamRequest request) =>
            RunTerminal(request, gated: true, terminal =>
            {
                terminal.TestSeamImeSetText(request.String("text") ?? "");
                return null;
            });

        internal Task<string> Started(TestSeamRequest request) =>
            RunTerminal(request, gated: true, terminal =>
            {
                terminal.TestSeamImeStarted(request.Int("start", 0));
                return null;
            });

        internal Task<string> Changed(TestSeamRequest request) =>
            RunTerminal(request, gated: false, terminal =>
            {
                terminal.TestSeamImeChanged();
                return null;
            });

        internal Task<string> Ended(TestSeamRequest request) =>
            RunTerminal(request, gated: true, terminal =>
            {
                terminal.TestSeamImeEnded();
                return null;
            });

        internal Task<string> Commit(TestSeamRequest request) =>
            RunTerminal(request, gated: true, terminal =>
            {
                terminal.TestSeamImeCommit();
                return null;
            });

        internal Task<string> Cancel(TestSeamRequest request) =>
            RunTerminal(request, gated: false, terminal =>
            {
                terminal.TestSeamImeCancel();
                return null;
            });

        internal Task<string> Char(TestSeamRequest request) =>
            RunTerminal(request, gated: true, terminal =>
            {
                var text = request.String("char");
                if (string.IsNullOrEmpty(text)) return "ime-char needs char";
                terminal.TestSeamImeChar(text[0]);
                return null;
            });

        internal Task<string> Key(TestSeamRequest request) =>
            RunTerminal(request, gated: true, terminal =>
            {
                // The key the harness presses, by virtual-key name: the same
                // prelude a real KeyDown runs (sync, commit, spend the key
                // when the box already applied it).
                var name = request.String("key");
                if (string.IsNullOrEmpty(name) ||
                    !Enum.TryParse<Windows.System.VirtualKey>(name, ignoreCase: true, out var key))
                    return "ime-key needs key";
                terminal.TestSeamImeKey(key);
                return null;
            });

        internal Task<string> State(TestSeamRequest request) =>
            RunTerminal(request, gated: false, _ => null);

        private string TraceJson(TestSeamRequest request, bool clear)
        {
            if (TestSeam.LeafTerminal(window.TabManager, request.Args) is not { } terminal)
                return TestSeamResponse.Error(request.Op, "no such tab or leaf");
            if (clear) terminal.TestSeamImeTraceReset();
            var events = terminal.TestSeamImeTraceSnapshot();
            return TestSeamResponse.Ok(request.Op, json =>
            {
                json.WriteStartArray("events");
                foreach (var ev in events) json.WriteStringValue(ev);
                json.WriteEndArray();
            });
        }

        private Task<string> RunTerminal(
            TestSeamRequest request,
            bool gated,
            Func<TerminalControl, string?> run)
        {
            if (TestSeam.LeafTerminal(window.TabManager, request.Args) is not { } terminal)
                return Task.FromResult(TestSeamResponse.Error(request.Op, "no such tab or leaf"));
            if (gated && Gate(request) is { } gatedError)
                return Task.FromResult(gatedError);
            if (run(terminal) is { } error)
                return Task.FromResult(TestSeamResponse.Error(request.Op, error));
            return Task.FromResult(ImeStateJson(terminal, request.Op));
        }

        private string? Gate(TestSeamRequest request) =>
            inputAllowed
                ? null
                : TestSeamResponse.Error(
                    request.Op,
                    $"the IME input ops are off; set {TestSeam.InputEnvVar}=1 to arm them");
    }

    /// <summary>The one response builder: AOT-safe, reflection-free.</summary>
    private static string ImeStateJson(TerminalControl terminal, string op) =>
        TestSeamResponse.Ok(op, json =>
        {
            json.WriteBoolean("composing", terminal.TestSeamImeComposing);
            json.WriteBoolean("untracked", terminal.TestSeamImeUntracked);
            json.WriteBoolean("keyConsumed", terminal.TestSeamImeKeyConsumed);
            json.WriteString("sink", terminal.TestSeamImeSink);
            if (terminal.TestSeamImePreedit is { } preedit) json.WriteString("preedit", preedit);
            else json.WriteNull("preedit");
            json.WriteNumber("forwarded", terminal.TestSeamImeForwarded);
            json.WriteNumber("sinkX", terminal.TestSeamImeSinkX);
            json.WriteNumber("sinkY", terminal.TestSeamImeSinkY);
            // A positioned sink is only useful if TSF has it as the focused
            // element; expose both the element's own state and the tree's
            // authoritative keyboard-focus answer.
            json.WriteBoolean("sinkFocused", terminal.TestSeamImeSinkFocused);
            json.WriteBoolean("sinkHasKeyboardFocus", terminal.TestSeamImeSinkHasKeyboardFocus);
        });
}
#endif

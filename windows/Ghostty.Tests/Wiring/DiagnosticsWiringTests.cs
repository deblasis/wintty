using System.Linq;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Xunit;

namespace Ghostty.Tests.Wiring;

/// <summary>
/// The diagnostics' whole value is that they are running when the bad
/// thing happens: a watchdog that never started and a stderr capture
/// installed after libghostty booted record exactly nothing. These pins
/// hold the wiring points -- the calls in App's constructor/OnLaunched
/// and, for the capture, the ordering constraint that it runs before
/// any native initialization.
/// </summary>
public class DiagnosticsWiringTests
{
    private static ShellSource App() => ShellSource.Load("Ghostty.App.xaml.cs");

    [Fact]
    public void AppInstallsTheStderrCaptureBeforeUnhandledHandlers()
    {
        var ctor = App().Constructors().Single(c =>
            c.Initializer == null && c.Body is not null &&
            c.Body.Statements.OfType<ExpressionStatementSyntax>()
                .Any(s => s.Expression is InvocationExpressionSyntax i &&
                          i.CalleeText() == "Diagnostics.NativeStderrCapture.Install"));

        // The capture must precede InitializeComponent: libghostty writes
        // to stderr during early boot (the log installer runs later),
        // so a capture that lands after the native side initializes has
        // already missed whatever it was installed to catch.
        var install = ctor.Body!.Statements
            .Select((s, i) => (Statement: s, Index: i))
            .Single(t => t.Statement is ExpressionStatementSyntax e &&
                         e.Expression is InvocationExpressionSyntax i &&
                         i.CalleeText() == "Diagnostics.NativeStderrCapture.Install");
        var initComponent = ctor.Body.Statements
            .Select((s, i) => (Statement: s, Index: i))
            .Single(t => t.Statement is ExpressionStatementSyntax e &&
                         e.Expression is InvocationExpressionSyntax i &&
                         i.CalleeText() == "InitializeComponent");
        Assert.True(install.Index < initComponent.Index,
            "the stderr capture must be installed before InitializeComponent");
    }

    [Fact]
    public void OnLaunchedArmsTheHangWatchdogFirst()
    {
        var method = App().Method("OnLaunched");
        var arm = method.Body!.Statements
            .Select((s, i) => (Statement: s, Index: i))
            .Single(t => t.Statement is ExpressionStatementSyntax e &&
                         e.Expression is InvocationExpressionSyntax i &&
                         i.CalleeText() == "Diagnostics.HangWatchdog.Start");

        // First statement of the launch: the #1036 class of hang existed
        // from the first frame, and a watchdog armed after a crashing
        // early step would not have started at all.
        Assert.Equal(0, arm.Index);
    }

    [Fact]
    public void OnLaunchedSeedsTheHangWatchdogDumpModeOnceConfigExists()
    {
        var method = App().Method("OnLaunched");
        var config = method.Body!.Statements
            .Select((s, i) => (Statement: s, Index: i))
            .Single(t => t.Statement is ExpressionStatementSyntax e &&
                         e.Expression is AssignmentExpressionSyntax a &&
                         a.Right is ObjectCreationExpressionSyntax c &&
                         c.Type.ToString() == "ConfigService");
        var seed = method.Body.Statements
            .Select((s, i) => (Statement: s, Index: i))
            .Single(t => t.Statement is ExpressionStatementSyntax e &&
                         e.Expression is InvocationExpressionSyntax i &&
                         i.CalleeText() == "Diagnostics.HangWatchdog.ConfigureDumpMode");

        // The watchdog arms before the config service can exist, so the
        // hang-dump scope reaches it only through this seed. It has to
        // follow the construction, and a stall in the window before it
        // captures the triage default, which is the safe direction.
        Assert.True(config.Index < seed.Index,
            "the hang dump mode must be seeded after the config service is constructed");
    }

    [Fact]
    public void OnLaunchedShowsTheHangNoticeAfterTheNotificationServiceExists()
    {
        var method = App().Method("OnLaunched");
        var service = method.Body!.Statements
            .Select((s, i) => (Statement: s, Index: i))
            .Single(t => t.Statement is ExpressionStatementSyntax e &&
                         e.Expression is AssignmentExpressionSyntax a &&
                         a.Right is ObjectCreationExpressionSyntax c &&
                         c.Type.ToString() == "Ghostty.Core.Notifications.NotificationService");
        var evaluate = method.Body.Statements
            .Select((s, i) => (Statement: s, Index: i))
            .Single(t => t.Statement is ExpressionStatementSyntax e &&
                         e.Expression is InvocationExpressionSyntax i &&
                         i.CalleeText() == "ShowPreviousSessionHangNotice");

        // The evaluation's only output is a notice on the service; run
        // before it exists, the evidence would be read and the marker
        // written while the notice itself is dropped on the floor.
        Assert.True(service.Index < evaluate.Index,
            "the hang-evidence evaluation must run after the notification service is constructed");
    }

    [Fact]
    public void OnLaunchedShowsTheHangNoticeAfterTheSingleInstanceGate()
    {
        var method = App().Method("OnLaunched");
        var gate = method.Body!.Statements
            .Select((s, i) => (Statement: s, Index: i))
            .Single(t => t.Statement is ExpressionStatementSyntax e &&
                         e.Expression is InvocationExpressionSyntax i &&
                         i.CalleeText() == "HandleSingleInstanceGate");
        var evaluate = method.Body.Statements
            .Select((s, i) => (Statement: s, Index: i))
            .Single(t => t.Statement is ExpressionStatementSyntax e &&
                         e.Expression is InvocationExpressionSyntax i &&
                         i.CalleeText() == "ShowPreviousSessionHangNotice");

        // A secondary instance forwards and exits inside the gate. With
        // the evaluation before it, the secondary would advance the
        // last-launch marker and queue the notice into a service no
        // host ever binds: exactly when the user re-launched because
        // the primary hung, the one-per-stall notice is consumed
        // unseen.
        Assert.True(gate.Index < evaluate.Index,
            "the hang-evidence evaluation must run after the single-instance gate");
    }

    [Fact]
    public void HangWatchdogMinidumpFlagValuesMatchTheSdk()
    {
        // The dump masks are composed from raw MINIDUMP_TYPE literals,
        // and no behavioral test can see a wrong value: 0x40000 is
        // MiniDumpWithTokenInformation, not indirectly-referenced
        // memory (0x40), and a dump captured with that mask passes every
        // test while containing the wrong evidence, token data
        // included. Pin the literals to minidumpapiset.h so a typo is a
        // red test, not a shipped mask.
        var src = ShellSource.Load("Ghostty.Diagnostics.HangWatchdog.cs");
        Assert.Equal("0x2", src.Field("MiniDumpWithFullMemory").Variable.Initializer!.Value.ToString());
        Assert.Equal("0x4", src.Field("MiniDumpWithHandleData").Variable.Initializer!.Value.ToString());
        Assert.Equal("0x10", src.Field("MiniDumpScanMemory").Variable.Initializer!.Value.ToString());
        Assert.Equal("0x20", src.Field("MiniDumpWithUnloadedModules").Variable.Initializer!.Value.ToString());
        Assert.Equal("0x800", src.Field("MiniDumpWithFullMemoryInfo").Variable.Initializer!.Value.ToString());
        Assert.Equal("0x1000", src.Field("MiniDumpWithThreadInfo").Variable.Initializer!.Value.ToString());
        Assert.Equal("0x40", src.Field("MiniDumpWithIndirectlyReferencedMemory").Variable.Initializer!.Value.ToString());

        // The masks' compositions too: the whole secrets posture of the
        // default hangs on TriageDumpFlags not containing
        // MiniDumpWithFullMemory, and no behavioral test can see a flag
        // quietly dropped or added.
        var triage = src.Field("TriageDumpFlags").Variable.Initializer!.Value.ToString();
        Assert.Contains("MiniDumpWithHandleData", triage);
        Assert.Contains("MiniDumpScanMemory", triage);
        Assert.Contains("MiniDumpWithUnloadedModules", triage);
        Assert.Contains("MiniDumpWithThreadInfo", triage);
        Assert.Contains("MiniDumpWithIndirectlyReferencedMemory", triage);
        Assert.DoesNotContain("MiniDumpWithFullMemory", triage);

        var full = src.Field("FullDumpFlags").Variable.Initializer!.Value.ToString();
        Assert.Contains("MiniDumpWithFullMemory", full);
        Assert.Contains("MiniDumpWithHandleData", full);
        Assert.Contains("MiniDumpWithFullMemoryInfo", full);
        Assert.Contains("MiniDumpWithThreadInfo", full);
    }

    [Fact]
    public void TheWatchLoopKeepsWatchingAfterItSurfaces()
    {
        // The watchdog used to leave its loop after the first toast, so a
        // window that recovered and froze again was never announced. The
        // tracker re-arms both halves; the loop must still be there to
        // observe the next stall. The one exit from this loop is the
        // thread's: a return inside it ends the watch for the process.
        var loop = ShellSource.Load("Ghostty.Diagnostics.HangWatchdog.cs").Method("WatchLoop");
        var body = loop.Body!;

        // The loop is `while (true)`: any other condition is a way out that
        // needs no return (a flag, a tracker property, a cancellation token).
        var while_ = body.DescendantNodes().OfType<WhileStatementSyntax>().Single();
        Assert.True(while_.Condition is LiteralExpressionSyntax { Token.Value: true },
            $"WatchLoop's while condition is `{while_.Condition}`, not the literal `true`: the watch can end on it");

        // Nothing in the loop body can leave it or end the process, and
        // nothing can hide one of those inside a lambda or a local function.
        var nodes = body.DescendantNodes().ToList();
        Assert.Empty(nodes.OfType<ReturnStatementSyntax>());
        Assert.Empty(nodes.OfType<BreakStatementSyntax>());
        Assert.Empty(nodes.OfType<ThrowStatementSyntax>());
        Assert.Empty(nodes.OfType<GotoStatementSyntax>());
        Assert.Empty(nodes.OfType<YieldStatementSyntax>());
        Assert.Empty(nodes.OfType<AnonymousFunctionExpressionSyntax>());
        Assert.Empty(nodes.OfType<LocalFunctionStatementSyntax>());
        // `throw` as an expression, and the process-ending calls.
        var lethal = nodes.OfType<InvocationExpressionSyntax>()
            .Where(c => c.CalleeText() is "Environment.Exit" or "Environment.FailFast"
                or "Environment.FailFast" or "Thread.CurrentThread.Abort" or "Process.GetCurrentProcess().Kill")
            .Select(c => c.CalleeText()).ToList();
        Assert.Empty(lethal);
        Assert.Empty(nodes.OfType<ThrowExpressionSyntax>());
        Assert.Empty(nodes.OfType<ConditionalAccessExpressionSyntax>()
            .SelectMany(c => c.DescendantNodes().OfType<InvocationExpressionSyntax>())
            .Where(c => c.CalleeText().EndsWith(".Abort", StringComparison.Ordinal)));
    }

    [Fact]
    public void EveryCallThatCanThrowOnTheWatchThreadIsWrapped()
    {
        // An exception that leaves the watch thread kills the process
        // (Program.cs routes unhandled thread exceptions to a crash), and
        // this thread exists to watch a process that is ALREADY in
        // trouble. The filesystem, the toast platform and the thread walk
        // all throw in practice (a sharing violation on crash.log, a
        // revoked notification permission, a thread that exits mid-walk).
        // So each such call sits inside a try on its own thread.
        var src = ShellSource.Load("Ghostty.Diagnostics.HangWatchdog.cs");
        // Only a try that CATCHES counts: a try/finally still runs the
        // call and still lets what it throws escape the thread.
        var tries = src.Root.DescendantNodes().OfType<TryStatementSyntax>()
            .Where(t => t.Catches.Count > 0)
            .ToList();

        // The call's NEAREST enclosing try must catch, with a filter-less
        // bare or Exception catch whose block is EMPTY (no rethrow, no
        // work that can throw again), and no lambda or local function may
        // sit between the call and that try (a try around a lambda's
        // DEFINITION guards nothing the lambda does when invoked later).
        static bool Guarded(TryStatementSyntax t, InvocationExpressionSyntax call)
        {
            if (!t.Block.DescendantNodes().OfType<InvocationExpressionSyntax>().Contains(call)) return false;
            foreach (var a in call.Ancestors())
            {
                if (a == t) break;
                if (a is AnonymousFunctionExpressionSyntax or LocalFunctionStatementSyntax) return false;
            }
            if (t.Finally is not null && t.Catches.Count == 0) return false;
            // Bare `catch { }` (no declaration) or `catch (Exception) { }`.
            static bool CatchesEverything(CatchClauseSyntax c) =>
                c.Declaration is null ||
                c.Declaration.Type is IdentifierNameSyntax { Identifier.Value: "Exception" };
            return t.Catches.Any(c => c.Filter is null && CatchesEverything(c) && c.Block is { Statements.Count: 0 });
        }

        // The guarded call is named by the method it invokes, whatever
        // the qualification in front of it: the toast is
        // `Microsoft.Windows.AppNotifications.AppNotificationManager.Default.Show(...)`,
        // and a match on the qualified text would silently miss it.
        static bool Is(InvocationExpressionSyntax c, string method) =>
            c.CalleeText().EndsWith("." + method, StringComparison.Ordinal);

        // Per method: how many of each call it must guard. Pinned as a
        // count, so a call that stops matching is a red here and not a
        // hole in the pin.
        var expected = new (string Method, string Call, int Count)[]
        {
            ("RecordStall", "CreateDirectory", 1),
            ("RecordStall", "AppendAllText", 2),
            ("RecordStall", "Capture", 1),
            ("Surface", "CreateDirectory", 1),
            ("Surface", "AppendAllText", 1),
            ("Surface", "Capture", 1),
            ("Surface", "Show", 1),
        };

        foreach (var (method, call, count) in expected)
        {
            var body = src.Method(method).Body!;
            var found = body.DescendantNodes().OfType<InvocationExpressionSyntax>()
                .Where(c => Is(c, call))
                .ToList();
            Assert.True(found.Count == count,
                $"{method}: expected {count} `{call}(...)` call(s) to guard, found {found.Count}");

            Assert.All(found, c =>
                Assert.True(tries.Any(t => Guarded(t, c)),
                    $"{method}: `{c.CalleeText()}` is not inside a catching, empty, filter-less try with no lambda in between; a throw here ends the process"));
        }

        // And nothing that can throw is left UNLISTED. Any call on the
        // filesystem, the process, the toast platform or a path, in either
        // method, must be in the table above: a new one added without a
        // row is red here, not a silent hole.
        var deny = new[] { "File.", "Directory.", "Path.", "Process.", ".Show(" };
        foreach (var method in new[] { "RecordStall", "Surface" })
        {
            var body = src.Method(method).Body!;
            var throwing = body.DescendantNodes().OfType<InvocationExpressionSyntax>()
                .Where(c => { var s = c.CalleeText(); return deny.Any(d => s.StartsWith(d, StringComparison.Ordinal) || s.Contains(d, StringComparison.Ordinal)); })
                .ToList();
            // Calls inside a catch block are the handler's own business
            // only if they cannot throw; here none do (the catches are empty).
            foreach (var c in throwing)
            {
                Assert.True(tries.Any(t => Guarded(t, c)),
                    $"{method}: `{c.CalleeText()}` can throw and is not inside a catching, empty, filter-less try; a throw here ends the process");
            }
        }
    }

    [Fact]
    public void TheWatchThreadIsMtaBeforeItStarts()
    {
        // The toast is raised from this thread, and the apprt notification
        // manager's projection does not serve an STA caller the way it
        // serves the default. The apartment is a per-thread property set
        // before the thread runs: after Start it is too late.
        var startMethod = ShellSource.Load("Ghostty.Diagnostics.HangWatchdog.cs").Method("Start", 1);
        var body = startMethod.Body!.Statements.ToList();
        var setMta = body.FindIndex(s => s.DescendantNodes().OfType<InvocationExpressionSyntax>()
            .Any(c => c.CalleeText() == "_watchThread.SetApartmentState"));
        var start = body.FindIndex(s => s.DescendantNodes().OfType<InvocationExpressionSyntax>()
            .Any(c => c.CalleeText() == "_watchThread.Start"));
        Assert.True(setMta >= 0, "the watch thread's apartment is never set");
        Assert.True(start >= 0, "the watch thread is never started");
        Assert.True(setMta < start, "SetApartmentState must precede Start on the watch thread");
    }
}

file static class DiagnosticsSyntaxQueries
{
    public static System.Collections.Generic.IEnumerable<ConstructorDeclarationSyntax> Constructors(
        this ShellSource source) =>
        source.Root.DescendantNodes().OfType<ConstructorDeclarationSyntax>();
}

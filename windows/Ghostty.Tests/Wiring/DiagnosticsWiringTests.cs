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
        var src = ShellSource.Load("Ghostty.Diagnostics.HangWatchdog.cs");
        var body = src.Method("WatchLoop").Body!;

        // The loop is `while (true)`: any other condition, or another loop
        // shape (`for (;;)`, `do`), is a way out the pin below would not
        // read. Named in the message, so the red says what it saw.
        var loops = body.DescendantNodes().OfType<StatementSyntax>()
            .Where(s => s is WhileStatementSyntax or ForStatementSyntax or DoStatementSyntax or ForEachStatementSyntax).ToList();
        var while_ = Assert.Single(loops);
        Assert.True(while_ is WhileStatementSyntax { Condition: LiteralExpressionSyntax { Token.Value: true } },
            $"WatchLoop's loop is `{while_}`, not `while (true)`: the watch can end on it");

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
        Assert.Empty(nodes.OfType<ThrowExpressionSyntax>());

        // The process-ending calls are NOT listed here. A text list misses
        // `Exit(0)` behind a `using static`, and a helper called from the
        // loop (`ExitNow()`) is not in this body at all (round 3: both were
        // green). That law spans the watch thread's reach, and
        // EveryThrowingExpressionOnTheWatchThreadsReach_IsGuarded walks it,
        // matching on the callee's tail. What stays local is what only this
        // body can do: leave the loop, or throw.
    }

    [Fact]
    public void EveryThrowingExpressionOnTheWatchThreadsReach_IsGuarded()
    {
        // Round 3, three seats, one finding: the pins this replaces walked
        // the SYNTAX of two named methods and matched call TEXT, while the
        // law spans the watch thread's REACH. Each of these was green on a
        // plant: `ExitNow() => Environment.Exit(0)` called from the loop;
        // the loop body moved into a `Step` helper that exits or throws;
        // `using static System.IO.File;` and a bare `WriteAllText(...)`;
        // a throwing outer `finally` around a correctly guarded inner try;
        // a throwing call in `WatchLoop` itself; `new FileInfo(p).Length`,
        // a property access and never an invocation.
        //
        // So this pin asks the law instead of listing its shapes. Starting
        // at `WatchLoop`, over every method the watch thread reaches (by
        // callee tail, and through a method group such as
        // `tracker.Surfaced += Surface;`):
        //   - nothing ends the process;
        //   - every expression that can throw is inside a catching, empty,
        //     filter-less try with no lambda or local function between and
        //     NO `finally`;
        //   - a call to a method of this file is as safe as that method
        //     (CaptureMinidump is one `catch { return false; }`, so calling
        //     it bare is fine; Paths is not guarded, so calling it is a red).
        // Names are matched on their TAIL, so `using static` and other
        // qualification cannot hide one. `using static System.Environment`
        // is refused outright. At the head every real site is guarded, and
        // the allow-list holds only the watch thread's own plumbing.
        var src = ShellSource.Load("Ghostty.Diagnostics.HangWatchdog.cs");

        Assert.DoesNotContain(src.Root.DescendantNodes().OfType<UsingDirectiveSyntax>(),
            u => u.StaticKeyword.IsKind(SyntaxKind.StaticKeyword)
                 && u.Name.ToString().Contains("Environment", StringComparison.Ordinal));

        var byName = src.Root.DescendantNodes().OfType<MethodDeclarationSyntax>()
            .GroupBy(m => m.Identifier.ValueText, StringComparer.Ordinal)
            .ToDictionary(g => g.Key, g => g.First(), StringComparer.Ordinal);
        var methodNames = byName.Keys.ToHashSet(StringComparer.Ordinal);
        var reached = ReachedFrom(src, "WatchLoop").ToList();
        Assert.Contains(reached, m => m.Identifier.ValueText == "WatchLoop");
        Assert.Contains(reached, m => m.Identifier.ValueText == "RecordStall");
        Assert.Contains(reached, m => m.Identifier.ValueText == "Surface");

        var tries = src.Root.DescendantNodes().OfType<TryStatementSyntax>()
            .Where(t => t.Catches.Count > 0).ToList();

        // Known not to throw on the watchdog's inputs. Small on purpose;
        // each entry is a claim about the BCL. Anything else on the reach
        // is red until it is guarded, or proven harmless and added here.
        var harmlessTail = new HashSet<string>(StringComparer.Ordinal)
        {
            "Sleep", "StartNew", "Restart", "Elapsed", "Observe", "HangStallTracker",
            "Increment", "Exchange", "Read",
            "get_Now", "get_UtcNow", "get_TotalMilliseconds", "get_TotalSeconds",
            "ProcessId", "Exists",          // Environment.ProcessId; File.Exists never throws
            "ToString", "Format",
        };
        var processEnding = new HashSet<string>(StringComparer.Ordinal)
            { "Exit", "FailFast", "Abort", "Kill", "ExitThread", "TerminateProcess" };
        // Enum values and constants: not candidates at all.
        var constantTails = new HashSet<string>(StringComparer.Ordinal)
            { "Zero", "Create", "ReadWrite", "None", "Full", "Triage", "Record", "Surface", "Bool", "ThreadLinePrefix" };

        static string Tail(SyntaxNode n) => n switch
        {
            InvocationExpressionSyntax i => i.CalleeText().Replace("?", "").Split('.').Last(),
            MemberAccessExpressionSyntax m => m.Name.Identifier.ValueText,
            ObjectCreationExpressionSyntax o => o.Type.ToString().Split('.').Last(),
            IdentifierNameSyntax id => id.Identifier.ValueText,
            _ => "",
        };

        // The node's NEAREST enclosing try must catch everything, with no
        // filter and no `finally`; and no lambda or local function may sit
        // between (a try around a lambda's DEFINITION guards nothing the
        // lambda does when invoked later). What the catch may DO depends on
        // the caller: for the seven known sites an EMPTY block (the strict
        // rule the old pin had: no work that could throw again); for the
        // reach sweep, a block whose every statement is a bare `return` is
        // also fine -- it handled the throw and is leaving
        // (`catch { return false; }` is CaptureMinidump's whole shape).
        static bool InCatchingTry(List<TryStatementSyntax> tries, SyntaxNode node, bool emptyOnly)
        {
            foreach (var t in tries)
            {
                if (!t.Block.DescendantNodes().Contains(node)) continue;
                foreach (var a in node.Ancestors())
                {
                    if (a == t) break;
                    if (a is AnonymousFunctionExpressionSyntax or LocalFunctionStatementSyntax) return false;
                    if (a is TryStatementSyntax inner && inner.Catches.Count > 0) return false;
                }
                if (t.Finally is not null) return false;
                static bool CatchesEverything(CatchClauseSyntax c) =>
                    c.Declaration is null ||
                    c.Declaration.Type is IdentifierNameSyntax { Identifier.Value: "Exception" };
                static bool Handles(CatchClauseSyntax c, bool emptyOnly)
                {
                    if (c.Block is not { } block) return false;
                    if (block.Statements.Count == 0) return true;
                    return !emptyOnly && block.Statements.All(s => s is ReturnStatementSyntax);
                }
                return t.Catches.Any(c => c.Filter is null && CatchesEverything(c) && Handles(c, emptyOnly));
            }
            return false;
        }

        // Candidates: invocations, `new`, and the OUTERMOST property access
        // of a chain. Not the callee half of an invocation, not a node
        // inside a call that is itself judged, not an enum value/constant.
        static List<SyntaxNode> Candidates(MethodDeclarationSyntax method, HashSet<string> constantTails, HashSet<string> byNames)
        {
            var invocations = method.DescendantNodes().OfType<InvocationExpressionSyntax>().ToHashSet();
            return method.DescendantNodes().Where(n =>
            {
                switch (n)
                {
                    case InvocationExpressionSyntax: return true;
                    case ObjectCreationExpressionSyntax: return true;
                    case MemberAccessExpressionSyntax { Name: IdentifierNameSyntax name }:
                        if (n.Parent is InvocationExpressionSyntax or MemberAccessExpressionSyntax) return false;
                        if (n.Parent is AssignmentExpressionSyntax { RawKind: (int)SyntaxKind.AddAssignmentExpression }) return false;
                        if (constantTails.Contains(Tail(name))) return false;
                        return !invocations.Any(i => i != n && i.DescendantNodes().Contains(n));
                    // A bare name: a method group (`+= Surface;`), a `using
                    // static` callee, a local read. A candidate only when it
                    // names one of the file's methods (that is the only
                    // bare name the sweep can say anything about).
                    case IdentifierNameSyntax id:
                        if (byNames.Contains(Tail(id)) && id.Parent is not InvocationExpressionSyntax) return true;
                        return false;
                    default: return false;
                }
            }).ToList();
        }

        // Leaf-first: a method is safe when every candidate in it is
        // harmless, guarded, or a call to a method that is itself safe. A
        // cycle is not safe.
        var verdicts = new Dictionary<string, bool>(StringComparer.Ordinal);
        bool IsSafe(MethodDeclarationSyntax m)
        {
            if (verdicts.TryGetValue(m.Identifier.ValueText, out var known)) return known;
            verdicts[m.Identifier.ValueText] = false;
            var ok = Candidates(m, constantTails, methodNames).All(n => !Ends(n) && (Harmless(n) || InCatchingTry(tries, n, emptyOnly: false)));
            verdicts[m.Identifier.ValueText] = ok;
            return ok;
        }
        bool Ends(SyntaxNode n) => processEnding.Contains(Tail(n));
        bool Harmless(SyntaxNode n) =>
            harmlessTail.Contains(Tail(n))
            || (n is InvocationExpressionSyntax call
                && byName.TryGetValue(Tail(call), out var callee) && IsSafe(callee));

        // The known-throwing calls must still be PRESENT, each guarded:
        // pinned as a COUNT, so one that stops being there is a red and
        // not a silent hole (the old wrap pin's table, kept).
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
        var unguarded = new List<string>();
        foreach (var (method, call, count) in expected)
        {
            var body = src.Method(method).Body!;
            var found = body.DescendantNodes().OfType<InvocationExpressionSyntax>()
                .Where(c => Tail(c) == call).ToList();
            if (found.Count != count)
                unguarded.Add($"{method}: expected {count} `{call}(...)` call(s) to guard, found {found.Count}");
            foreach (var c in found)
                if (!InCatchingTry(tries, c, emptyOnly: true))
                    unguarded.Add($"{method}: `{c}` is not inside a catching, empty, filter-less try with no lambda and no finally; a throw here ends the process");
        }

        // How a reached method may be entered. A method whose body can
        // throw is safe to reach ONLY through a guarded call; one that
        // guards its own body is safe to call bare; and a method handed
        // over as a METHOD GROUP (`tracker.Surfaced += Surface;`) is
        // entered on the watcher's own terms, so nothing at that edge
        // guards it and its body must stand on its own.
        bool BodyIsSafe(MethodDeclarationSyntax m) =>
            verdicts.TryGetValue(m.Identifier.ValueText, out var v) && v;

        foreach (var method in reached)
        {
            // The edges into this method from anywhere on the reach.
            var callSites = reached.SelectMany(caller =>
                    Candidates(caller, constantTails, methodNames).OfType<InvocationExpressionSyntax>()
                        .Where(c => Tail(c) == method.Identifier.ValueText)
                        .Select(c => (Caller: caller, Call: c)))
                .ToList();
            var groupEdges = reached.Where(caller =>
                    !ReferenceEquals(caller, method)
                    && Candidates(caller, constantTails, methodNames).OfType<IdentifierNameSyntax>()
                        .Any(id => id.Identifier.ValueText == method.Identifier.ValueText))
                .ToList();

            var enteredUnguarded =
                method.Identifier.ValueText == "WatchLoop"      // the root: never called
                || groupEdges.Count > 0                        // a method group: no guard at the edge
                || callSites.Any(site => !InCatchingTry(tries, site.Call, emptyOnly: false));

            // Entered bare, and the body is not safe on its own: every
            // unguarded thing in it is on the watch thread for real.
            if (enteredUnguarded && !BodyIsSafe(method))
            {
                // A method-group name is an EDGE (judged above), not a
                // thrower: it is dropped from the body sweep here.
                foreach (var node in Candidates(method, constantTails, methodNames)
                             .Where(n => n is not IdentifierNameSyntax))
                {
                    if (Ends(node))
                        unguarded.Add($"{method.Identifier.ValueText}: `{node}` ends the process and on the watch thread's reach; the watch must outlive every stall");
                    else if (!Harmless(node) && !InCatchingTry(tries, node, emptyOnly: false))
                        unguarded.Add($"{method.Identifier.ValueText}: `{node}` can throw and is not inside a catching, empty, filter-less try with no lambda and no finally; a throw here ends the process");
                }
            }
            // And the unguarded calls themselves.
            foreach (var site in callSites.Where(site => !InCatchingTry(tries, site.Call, emptyOnly: false)))
                if (!Harmless(site.Call))
                    unguarded.Add($"{site.Caller.Identifier.ValueText}: `{site.Call}` reaches `{method.Identifier.ValueText}`, which can throw, and the call is not guarded; a throw here ends the process");
        }
        Assert.True(unguarded.Count == 0, string.Join(Environment.NewLine, unguarded));
    }

    /// <summary>Every method the watch thread can reach from
    /// <paramref name="root"/>: by CALLEE TAIL, so a helper is followed
    /// however it is spelled, and through a METHOD GROUP too
    /// (`tracker.Surfaced += Surface;` is how the watch thread reaches the
    /// toast, and it is no invocation). The same walk
    /// <c>SettingsReloadReseedWiringTests</c> uses for the reload path, plus
    /// the subscription edge this file needs.</summary>
    private static IEnumerable<MethodDeclarationSyntax> ReachedFrom(ShellSource code, string root)
    {
        var byName = code.Root.DescendantNodes().OfType<MethodDeclarationSyntax>()
            .GroupBy(m => m.Identifier.ValueText, StringComparer.Ordinal)
            .ToDictionary(g => g.Key, g => g.First(), StringComparer.Ordinal);
        var reached = new HashSet<MethodDeclarationSyntax>();
        var queue = new Queue<string>();
        queue.Enqueue(root);
        while (queue.Count > 0)
        {
            if (!byName.TryGetValue(queue.Dequeue(), out var method) || !reached.Add(method)) continue;

            // Invocations: `RecordStall(...)`, `ExitNow()`, `x.Helper(...)`.
            foreach (var call in method.DescendantNodes().OfType<InvocationExpressionSyntax>())
            {
                var tail = call.CalleeText().Replace("?", "").Split('.').Last();
                if (byName.ContainsKey(tail)) queue.Enqueue(tail);
            }
            // Method groups: `handler += Method;`, `Task.Run(Method)`. A
            // bare name that is one of the file's methods and is not the
            // callee of an invocation is a reference to it.
            foreach (var id in method.DescendantNodes().OfType<IdentifierNameSyntax>())
            {
                if (id.Parent is InvocationExpressionSyntax) continue;
                var name = id.Identifier.ValueText;
                if (byName.ContainsKey(name)) queue.Enqueue(name);
            }
        }
        return reached;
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

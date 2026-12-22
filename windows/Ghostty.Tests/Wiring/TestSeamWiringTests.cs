using System.Collections.Generic;
using System.Linq;
using Ghostty.Tests.Wiring;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Text;
using Xunit;

namespace Ghostty.Tests.Wiring;

/// <summary>
/// The seam's gates ARE its safety, so they are what these pin.
///
/// The seam is a named pipe that drives the app's real handlers, and one of
/// its ops (send-text) hands arbitrary bytes to a live shell. Whatever can
/// talk to the pipe can therefore run commands as the user. Four things keep
/// that from being a hole, and each has a test here: the build gate (a
/// shipping binary has no seam at all), the session token (the pipe's name is
/// a secret, not an address), the pipe's ACL (this user and nobody else), and
/// send-text's own second opt-in.
///
/// What they can catch: the build gate deleted or widened to Release, the
/// token gate inverted or slackened back to a fixed name, the ACL flag
/// dropped, send-text ungated, the request reader losing its length cap, the
/// server started unconditionally, the window closing without the server
/// dying, and a command bypassing the UI-thread marshal.
///
/// What they cannot catch: whether a command really drives the same handlers
/// the pointer path does. That is what the seam acceptance script proves
/// against the running app. The reader's cap is likewise a wiring claim here
/// and a behavioural one only against a live pipe -- the shell assembly
/// cannot be loaded into this host, so nothing here executes seam code.
/// </summary>
public class TestSeamWiringTests
{
    /// <summary>
    /// Assert that <paramref name="span"/> sits inside this file's one
    /// <c>#if TESTSEAM</c> region.
    ///
    /// The rule itself lives in <see cref="SeamBuildGate"/>, shared with the
    /// other seam test files; this is the local spelling.
    /// </summary>
    private static void AssertInsideTheBuildGate(SyntaxNode root, TextSpan span, string what)
        => SeamBuildGate.AssertInsideTheBuildGate(root, span, what);

    private static void CtorCallsTestSeamStart()
    {
        var window = ShellSource.Load("MainWindow.xaml.cs");
        var calls = window.Root.Calls("Testing.TestSeam.Start");
        Assert.True(
            calls.Count == 1,
            $"expected exactly one TestSeam.Start call in MainWindow.xaml.cs, " +
            $"found {calls.Count}");

        var ctor = window.Root.DescendantNodes()
            .OfType<ConstructorDeclarationSyntax>()
            .Where(c => c.Identifier.ValueText == "MainWindow"
                        && c.Span.Contains(calls[0].Span))
            .ToList();
        Assert.True(
            ctor.Count == 1,
            "TestSeam.Start is not called from exactly one MainWindow constructor");

        // The call site is inside the build gate too. Compiling the seam out
        // while leaving the call behind does not build, but leaving the call
        // OUTSIDE the gate while the seam stays in is exactly how the gate
        // gets quietly reverted.
        AssertInsideTheBuildGate(
            window.Root, calls[0].Span, "the TestSeam.Start call");
    }

    [Fact]
    public void TheSeamIsGated_OnTheBuild_AndOnASessionToken()
    {
        CtorCallsTestSeamStart();

        var source = ShellSource.Load("Testing.TestSeam.cs");
        var start = source.Method("Start");

        // Everything the seam does lives behind the build gate. Start is the
        // door, so pinning Start pins the rest.
        AssertInsideTheBuildGate(source.Root, start.Span, "TestSeam.Start");

        // Two env reads, one per variable, both named through their consts so
        // a rename cannot split the gate from the name it reads.
        var reads = start.Calls("Environment.GetEnvironmentVariable");
        Assert.True(
            reads.Count == 2,
            $"expected exactly two env-var reads in TestSeam.Start (the session "
            + $"token and the send-text opt-in), found {reads.Count}");
        Assert.Equal(
            new[] { "EnvVar", "InputEnvVar" },
            reads.Select(r => r.ArgumentList.Arguments[0].ToString()).OrderBy(s => s).ToArray());

        foreach (var (constName, spelling) in new[]
        {
            ("EnvVar", "WINTTY_TEST_SEAM"),
            ("InputEnvVar", "WINTTY_TEST_SEAM_INPUT"),
        })
        {
            var field = source.Field(constName).Variable;
            Assert.True(
                field.Initializer is not null
                && field.Initializer.Value.ToString().Contains(spelling, StringComparison.Ordinal),
                $"the seam's {constName} const no longer names {spelling}");
        }

        // The gate is the FIRST thing Start does, and it demands a session
        // token rather than a magic word. A fixed opt-in value would put the
        // pipe back at a name anything on the box can guess and squat.
        var guard = start.Body!.Statements.OfType<IfStatementSyntax>().FirstOrDefault();
        Assert.True(guard is not null, "TestSeam.Start has no gate guard");
        var call = Assert.IsType<InvocationExpressionSyntax>(
            Assert.IsType<PrefixUnaryExpressionSyntax>(guard!.Condition).Operand);
        Assert.Equal("IsSessionToken", call.CalleeText());

        // And the token really is a token: an exact length and a closed
        // alphabet. "at least N" or an open alphabet would let "1" back in
        // and would also stop guaranteeing the value is safe to paste into a
        // pipe name.
        var predicate = source.Method("IsSessionToken").ToString();
        Assert.Contains("TokenLength", predicate, StringComparison.Ordinal);
        Assert.Contains("!=", predicate, StringComparison.Ordinal);
        Assert.Contains("IsAsciiHexDigit", predicate, StringComparison.Ordinal);
        Assert.Equal(
            "32", source.Field("TokenLength").Variable.Initializer!.Value.ToString());

        // The name is built from the token, so it cannot be a fixed const any
        // more. A literal pipe name reappearing here is the regression.
        var pipeName = source.Field("_pipeName");
        Assert.Null(pipeName.Variable.Initializer);
        var assignment = Assert.Single(start.AssignsTo("_pipeName"));
        Assert.Contains("PipeNamePrefix", assignment.Right.ToString(), StringComparison.Ordinal);
        Assert.Contains("sessionToken", assignment.Right.ToString(), StringComparison.Ordinal);

        // And the gate has to run before the server does: nothing may spawn
        // a pipe from Start ahead of it.
        var guardEnd = guard.Span.End;
        var server = start.Calls("ServeAsync");
        Assert.True(
            server.Count == 1 && server[0].Span.Start > guardEnd,
            "TestSeam.Start reaches the pipe server before the opt-in gate");
    }

    [Fact]
    public void ThePipeLifecycle_IsBoundedByTheWindow()
    {
        var source = ShellSource.Load("Testing.TestSeam.cs");

        // One server loop, and it is the only place a pipe exists.
        var serve = source.Method("ServeAsync");
        var creations = serve.DescendantNodes().OfType<ObjectCreationExpressionSyntax>()
            .Where(c => c.Type.ToString().Contains("NamedPipeServerStream"))
            .ToList();
        Assert.True(
            creations.Count == 1,
            "expected exactly one NamedPipeServerStream creation, in ServeAsync");

        // The ACL. Without CurrentUserOnly the DACL Windows puts on an
        // unsecured pipe grants Everyone and ANONYMOUS LOGON generic read,
        // which is enough for another account on the box (or an authenticated
        // SMB peer, since named pipes answer on \\host\pipe\) to take the one
        // server instance and hold it. ThePipeAclAdmitsThisUserAlone proves
        // the flag still means that; this proves it is still passed.
        //
        // Matched as a syntax node rather than as text: a substring search
        // over the argument would be satisfied by
        // `PipeOptions.Asynchronous /* | PipeOptions.CurrentUserOnly */`,
        // which is the removal it exists to catch.
        var options = creations[0].ArgumentList!.Arguments.Last().Expression;
        var flags = options.DescendantNodesAndSelf()
            .OfType<MemberAccessExpressionSyntax>()
            .Select(m => m.ToString())
            .ToList();
        Assert.Contains("PipeOptions.CurrentUserOnly", flags);
        Assert.Contains("PipeOptions.Asynchronous", flags);

        // The name comes off the field the token built, never a literal.
        Assert.Equal("_pipeName!", creations[0].ArgumentList!.Arguments[0].ToString());
        Assert.True(
            serve.Calls("pipe.WaitForConnectionAsync").Count == 1,
            "the server loop no longer waits for exactly one connection per pipe");
        Assert.True(
            serve.Calls("pipe.Dispose").Count == 1,
            "the server no longer disposes the pipe between connections");

        // A name owned by another opted-in instance STOPS the server: one
        // seam per machine. The creation-failure catch must return -- a
        // continue here recreates the same refused pipe as fast as the
        // loop can spin -- and the connection-level catch must NOT return,
        // because a client hanging up is not the server's death. Both
        // catches declare Exception and discriminate in the filter.
        var catches = serve.DescendantNodes()
            .OfType<Microsoft.CodeAnalysis.CSharp.Syntax.CatchClauseSyntax>()
            .Where(c => c.Filter is not null
                        && c.Filter!.FilterExpression.ToString().Contains("IOException"))
            .ToList();
        var creation = catches.Single(c => c.Filter!.FilterExpression.ToString()
            .Contains("UnauthorizedAccessException"));
        Assert.Contains(
            creation.Block.Statements,
            s => s is Microsoft.CodeAnalysis.CSharp.Syntax.ReturnStatementSyntax);
        var wait = serve.Calls("pipe.WaitForConnectionAsync").Single();
        Assert.True(
            creation.Span.End <= wait.Span.Start,
            "the name-taken refusal must guard the pipe creation, before the "
            + "connection wait it must never reach");
        var serving = catches.Single(c => c.Filter!.FilterExpression.ToString()
            .Contains("ObjectDisposedException"));
        Assert.DoesNotContain(
            serving.Block.Statements,
            s => s is Microsoft.CodeAnalysis.CSharp.Syntax.ReturnStatementSyntax);

        // Start subscribes the window's close to the server's cancellation,
        // so a closed window cannot leave a listening pipe behind.
        var start = source.Method("Start");
        Assert.True(
            start.DescendantNodes().OfType<Microsoft.CodeAnalysis.CSharp.Syntax
                .MemberAccessExpressionSyntax>().Count(m =>
                    m.Name.Identifier.ValueText == "Closed") == 1,
            "TestSeam.Start no longer subscribes exactly one window.Closed");
        Assert.True(
            start.Calls("Task.Run").Count == 1,
            "TestSeam.Start no longer runs the server as exactly one background task");

        // The marshal is the whole fidelity story: every command funnels
        // through the one dispatcher hop, and the drag handoff runs below
        // the drag tick's priority.
        var marshal = source.Method("RunOnUiThreadAsync");
        Assert.True(
            marshal.Calls("window.DispatcherQueue.TryEnqueue").Count == 1,
            "the UI marshal is no longer exactly one TryEnqueue");
        var execute = source.Method("ExecuteAsync");
        Assert.True(
            execute.Calls("RunOnUiThreadAsync").Count == 1,
            "commands no longer funnel through the single UI marshal");
    }

    /// <summary>
    /// send-text is the op that is not "drive the UI": it hands bytes to a
    /// live shell, which is running commands as the user. It carries its own
    /// opt-in so that reaching the pipe is not by itself a shell, and the
    /// refusal has to be the FIRST thing the handler does -- a check after
    /// the text has already been dispatched is not a gate.
    /// </summary>
    [Fact]
    public void SendText_IsBehindItsOwnSecondOptIn()
    {
        var source = ShellSource.Load("Testing.TestSeam.cs");
        var terminal = ShellSource.Load("Testing.TestSeamTerminalOps.cs");
        var sendText = terminal.Method("SendText");
        var first = Assert.IsType<IfStatementSyntax>(sendText.Body!.Statements[0]);
        Assert.Equal("!inputAllowed", first.Condition.ToString());
        Assert.Contains("send-text is off", first.Statement.ToString(), StringComparison.Ordinal);
        Assert.Contains("TestSeam.InputEnvVar", first.Statement.ToString(), StringComparison.Ordinal);

        // The flag it reads is set once, from the second env var, and nowhere
        // else: a second writer is how a gate ends up open by default.
        var writes = source.Root.AssignsTo("_inputAllowed").ToList();
        var write = Assert.Single(writes);
        var read = Assert.IsType<InvocationExpressionSyntax>(write.Right is BinaryExpressionSyntax b
            ? b.Left
            : write.Right);
        Assert.Equal("Environment.GetEnvironmentVariable", read.CalleeText());
        Assert.Equal("InputEnvVar", read.Arg(0));

        // terminal-character and terminal-key are the two other ops that
        // can put bytes into a shell (a character the consumed-close arm
        // does not drop is forwarded like typing, and terminal-key pairs
        // the KeyDown half of a press with that same character path), so
        // they sit behind the same gate, first.
        var character = terminal.Method("TerminalCharacter");
        var characterFirst = Assert.IsType<IfStatementSyntax>(character.Body!.Statements[0]);
        Assert.Equal("!inputAllowed", characterFirst.Condition.ToString());
        Assert.Contains("terminal-character is off", characterFirst.Statement.ToString(), StringComparison.Ordinal);

        var key = terminal.Method("TerminalKey");
        var keyFirst = Assert.IsType<IfStatementSyntax>(key.Body!.Statements[0]);
        Assert.Equal("!inputAllowed", keyFirst.Condition.ToString());
        Assert.Contains("terminal-key is off", keyFirst.Statement.ToString(), StringComparison.Ordinal);

        // ui-liveness is the fourth gated op: its echo arm types markers
        // into live shells through the same path, and the refusal is the
        // first thing its case does (pinned in its own file).
        var liveness = source.Case("ExecuteOnUiThreadAsync", "\"ui-liveness\"");
        var livenessFirst = Assert.IsType<IfStatementSyntax>(liveness.Statements
            .OfType<BlockSyntax>().SelectMany(b => b.Statements).First());
        Assert.Equal("!_inputAllowed", livenessFirst.Condition.ToString());

        // The IME, surface, terminal, clipboard and notification modules
        // each receive the host's flag from CreateRegistry; the only read
        // left in this file is ui-liveness. Nothing else here consults the
        // flag, so one write, one legacy read and five module handoffs is
        // the gate's width.
        var mentions = source.Root.DescendantNodes()
            .OfType<IdentifierNameSyntax>()
            .Count(i => i.Identifier.ValueText == "_inputAllowed");
        Assert.Equal(7, mentions); // one write, one legacy read, five module handoffs

        // The five handoffs go to exactly the modules with a gated op, and
        // no others, as the host's flag. A module that is handed the flag
        // without a gated op has widened the gate's width for nothing, and
        // one that is refused it cannot gate at all. The window is passed
        // only where a handler reads it.
        var createRegistry = source.Method("CreateRegistry");
        foreach (var (module, arguments) in new (string, string[])[]
        {
            ("TestSeamImeOps", new[] { "registry", "window", "_inputAllowed" }),
            ("TestSeamSurfaceOps", new[] { "registry", "window", "_inputAllowed" }),
            ("TestSeamTerminalOps", new[] { "registry", "window", "_inputAllowed" }),
            ("TestSeamClipboardOps", new[] { "registry", "window", "_inputAllowed" }),
            ("TestSeamNotificationOps", new[] { "registry", "_inputAllowed" }),
            ("TestSeamProfileOps", new[] { "registry", "window" }),
            ("TestSeamDragOps", new[] { "registry", "window" }),
            ("TestSeamPaletteOps", new[] { "registry", "window" }),
            ("TestSeamConfigOps", new[] { "registry", "window" }),
            ("TestSeamWindowOps", new[] { "registry", "window" }),
        })
        {
            var setup = createRegistry.Calls(module + ".Register").Single();
            Assert.Equal(arguments, setup.ArgumentList.Arguments.Select(a => a.ToString()).ToArray());
        }
    }

    /// <summary>
    /// The remaining input gates moved with their ops in the second slice:
    /// the terminal text, character, key, pointer and clipboard-answer
    /// handlers, plus notification-control. Each gated handler checks the
    /// opt-in first, before it parses arguments or resolves a surface, and
    /// names its own op and the env var; the read-only and pane-only ops in
    /// the same modules never consult the flag.
    /// </summary>
    [Fact]
    public void MovedInputGates_StayOnEveryGatedTerminalClipboardAndNotificationOp()
    {
        var terminal = ShellSource.Load("Testing.TestSeamTerminalOps.cs");
        foreach (var (methodName, message, laterCall) in new[]
        {
            ("SendText", "send-text is off", "request.String"),
            ("TerminalCharacter", "terminal-character is off", "request.String"),
            ("TerminalKey", "terminal-key is off", "request.Int"),
            ("Mouse", "{request.Op} is off", "TestSeam.TabAt"),
        })
        {
            var method = terminal.Method(methodName);
            var guard = Assert.IsType<IfStatementSyntax>(method.Body!.Statements[0]);
            Assert.Equal("!inputAllowed", guard.Condition.ToString());
            var error = guard.Statement.Calls("TestSeamResponse.Error").Single();
            Assert.Equal("request.Op", error.Arg(0));
            Assert.Contains(message, error.Arg(1), StringComparison.Ordinal);
            Assert.Contains("TestSeam.InputEnvVar", error.Arg(1), StringComparison.Ordinal);
            var later = method.Calls(laterCall).First();
            Assert.True(
                guard.Span.End < later.SpanStart,
                $"{methodName}'s gate must run before {laterCall}");
        }
        foreach (var ungated in new[]
        {
            "ScreenText", "ScreenHistory", "ScreenScroll", "TerminalRetire", "Scroll",
        })
        {
            Assert.DoesNotContain("inputAllowed", terminal.Method(ungated).ToString());
        }

        var clipboard = ShellSource.Load("Testing.TestSeamClipboardOps.cs");
        var answer = clipboard.Method("Answer");
        var answerGuard = Assert.IsType<IfStatementSyntax>(answer.Body!.Statements[0]);
        Assert.Equal("!inputAllowed", answerGuard.Condition.ToString());
        var answerError = answerGuard.Statement.Calls("TestSeamResponse.Error").Single();
        Assert.Equal("request.Op", answerError.Arg(0));
        Assert.Contains("clipboard-answer is off", answerError.Arg(1), StringComparison.Ordinal);
        Assert.Contains("TestSeam.InputEnvVar", answerError.Arg(1), StringComparison.Ordinal);
        Assert.True(
            answerGuard.Span.End < answer.Calls("TestSeam.TabAt").Single().SpanStart,
            "clipboard-answer's gate must run before the tab lookup");
        Assert.DoesNotContain("inputAllowed", clipboard.Method("Grants").ToString());

        var notifications = ShellSource.Load("Testing.TestSeamNotificationOps.cs");
        var control = notifications.Method("Control");
        var controlGuard = Assert.IsType<IfStatementSyntax>(control.Body!.Statements[0]);
        Assert.Equal("!inputAllowed", controlGuard.Condition.ToString());
        var controlError = controlGuard.Statement.Calls("TestSeamResponse.Error").Single();
        Assert.Equal("request.Op", controlError.Arg(0));
        Assert.Contains("notification-control is off", controlError.Arg(1), StringComparison.Ordinal);
        Assert.Contains("TestSeam.InputEnvVar", controlError.Arg(1), StringComparison.Ordinal);
        Assert.True(
            controlGuard.Span.End < control.Calls("request.String").First().SpanStart,
            "notification-control's gate must run before its argument reads");
        foreach (var readOnly in new[] { "Info", "Log", "Notices" })
        {
            Assert.DoesNotContain("inputAllowed", notifications.Method(readOnly).ToString());
        }
    }

    /// <summary>
    /// The IME and surface input gates moved into their modules with the ops.
    /// The host's mention count alone cannot see a deleted module gate, so
    /// every gated handler is pinned where it now lives: surface-focus's
    /// guard is first and names the opt-in, the IME Gate is the only refusal
    /// and carries the same opt-in, exactly the six input-producing IME
    /// handlers pass through it, the read-only IME handlers do not, the
    /// settle tuners refuse before tuning, and CreateRegistry hands both
    /// gating modules the host's _inputAllowed flag rather than a literal.
    /// </summary>
    [Fact]
    public void MovedInputGates_StayOnEveryGatedImeAndSurfaceOp()
    {
        var surface = ShellSource.Load("Testing.TestSeamSurfaceOps.cs");
        var focus = surface.Method("Focus");
        var focusGuard = Assert.IsType<IfStatementSyntax>(focus.Body!.Statements[0]);
        Assert.Equal("!inputAllowed", focusGuard.Condition.ToString());
        var focusError = focusGuard.Statement.Calls("TestSeamResponse.Error").Single();
        Assert.Equal("request.Op", focusError.Arg(0));
        Assert.Contains("surface-focus is off", focusError.Arg(1), StringComparison.Ordinal);
        Assert.Contains("TestSeam.InputEnvVar", focusError.Arg(1), StringComparison.Ordinal);
        var focusLookup = focus.Calls("TestSeam.LeafTerminal").Single();
        Assert.True(
            focusGuard.Span.End < focusLookup.SpanStart,
            "surface-focus's gate must run before the terminal lookup");

        var ime = ShellSource.Load("Testing.TestSeamImeOps.cs");
        var gate = ime.Method("Gate");
        var gateConditional = Assert.IsType<ConditionalExpressionSyntax>(
            gate.ExpressionBody!.Expression);
        Assert.Equal("inputAllowed", gateConditional.Condition.ToString());
        Assert.Equal("null", gateConditional.WhenTrue.ToString());
        var gateError = Assert.IsType<InvocationExpressionSyntax>(gateConditional.WhenFalse);
        Assert.Equal("TestSeamResponse.Error", gateError.CalleeText());
        Assert.Equal("request.Op", gateError.Arg(0));
        Assert.Contains("the IME input ops are off", gateError.Arg(1), StringComparison.Ordinal);
        Assert.Contains("TestSeam.InputEnvVar", gateError.Arg(1), StringComparison.Ordinal);

        var expectedFlags = new Dictionary<string, bool>
        {
            ["SetText"] = true,
            ["Started"] = true,
            ["Ended"] = true,
            ["Commit"] = true,
            ["Char"] = true,
            ["Key"] = true,
            ["Changed"] = false,
            ["Cancel"] = false,
            ["State"] = false,
        };
        var seen = new HashSet<string>(StringComparer.Ordinal);
        foreach (var call in ime.Root.Calls("RunTerminal"))
        {
            var handler = call.Ancestors().OfType<MethodDeclarationSyntax>().First();
            var name = handler.Identifier.ValueText;
            Assert.True(
                expectedFlags.ContainsKey(name),
                $"unexpected RunTerminal caller '{name}'");
            var gatedArg = call.ArgumentList.Arguments.Single(a =>
                a.NameColon?.Name.Identifier.ValueText == "gated");
            Assert.Equal(
                expectedFlags[name] ? "true" : "false",
                gatedArg.Expression.ToString());
            seen.Add(name);
        }
        Assert.Equal(
            expectedFlags.Keys.OrderBy(name => name, StringComparer.Ordinal).ToArray(),
            seen.OrderBy(name => name, StringComparer.Ordinal).ToArray());

        var run = ime.Method("RunTerminal");
        var runGate = run.Body!.Statements.OfType<IfStatementSyntax>()
            .Single(s => s.Condition.ToString().Contains("Gate(request)", StringComparison.Ordinal));
        Assert.Equal("gated && Gate(request) is { } gatedError", runGate.Condition.ToString());
        var runLookup = run.Calls("TestSeam.LeafTerminal").Single();
        Assert.True(
            runLookup.SpanStart < runGate.SpanStart,
            "the IME leaf lookup must still run before its input gate");

        foreach (var settleName in new[] { "SettleInterval", "SettleFallback", "SettleFinalGrace" })
        {
            var settle = ime.Method(settleName);
            var first = Assert.IsType<IfStatementSyntax>(settle.Body!.Statements[0]);
            Assert.Equal("Gate(request) is { } gated", first.Condition.ToString());
        }

        var seam = ShellSource.Load("Testing.TestSeam.cs");
        var createRegistry = seam.Method("CreateRegistry");
        foreach (var module in new[] { "TestSeamImeOps", "TestSeamSurfaceOps" })
        {
            var setup = createRegistry.Calls(module + ".Register").Single();
            Assert.Equal("registry", setup.Arg(0));
            Assert.Equal("window", setup.Arg(1));
            Assert.Equal("_inputAllowed", setup.Arg(2));
        }
    }

    /// <summary>
    /// A module owns its ops and nothing else. The tab-strip types (TabHost,
    /// VerticalTabStrip, TabStripEngine) are the host's and the drag
    /// module's business -- the drag ops walk the strip by design -- and the
    /// response helpers every op leans on (the state block, the leaf and tab
    /// lookups, the hex writer, Describe) live in TestSeam and are reached
    /// as TestSeam.X. A module that names a strip type has taken on the
    /// host-walking the legacy switch exists for, and one that grows its own
    /// copy of a shared helper has made two answers that can drift.
    /// </summary>
    [Fact]
    public void EveryModuleButDrag_ReachesTheStripsAndSharedHelpersOnlyThroughTheHost()
    {
        var host = ShellSource.Load("Testing.TestSeam.cs");
        var shared = new[]
        {
            "OkWithState", "OkWithFocus", "WriteState", "WriteHex", "LeafTerminal", "TabAt",
            "Describe", "WaitForLowPriorityAsync", "TokenDigest", "InputEnvVar",
        };
        foreach (var module in new[]
        {
            "Testing.TestSeamClipboardOps.cs", "Testing.TestSeamConfigOps.cs",
            "Testing.TestSeamImeOps.cs", "Testing.TestSeamNotificationOps.cs",
            "Testing.TestSeamPaletteOps.cs", "Testing.TestSeamProfileOps.cs",
            "Testing.TestSeamSurfaceOps.cs", "Testing.TestSeamTerminalOps.cs",
            "Testing.TestSeamWindowOps.cs",
        })
        {
            var source = ShellSource.Load(module);
            var stripTypes = source.Root.DescendantNodes()
                .OfType<IdentifierNameSyntax>()
                .Where(i => i.Identifier.ValueText is "TabHost" or "VerticalTabStrip" or "TabStripEngine")
                .Select(i => $"{module}:{i.GetLocation().GetLineSpan().StartLinePosition.Line + 1}")
                .ToList();
            Assert.True(
                stripTypes.Count == 0,
                "a module names a tab-strip type, which is the host's to walk: "
                + string.Join(", ", stripTypes));

            var locals = source.Root.DescendantNodes().OfType<MethodDeclarationSyntax>()
                .Where(m => shared.Contains(m.Identifier.ValueText, StringComparer.Ordinal))
                .Select(m => $"{module}:{m.Identifier.ValueText}")
                .ToList();
            Assert.True(
                locals.Count == 0,
                "a module declares its own copy of a shared helper: " + string.Join(", ", locals));
        }

        // The helpers the modules reach for are the host's own: each exists
        // there exactly once, so TestSeam.X resolves to one implementation.
        // InputEnvVar is a const, TokenDigest a property, the rest methods.
        foreach (var name in shared)
        {
            Member(host, name);
        }
    }

    /// <summary>
    /// An observer skips the settling layout pass because it changed nothing
    /// on screen; notification-control shows a real toast, so it is not one.
    /// The named read-only ops stay classified as observers.
    /// </summary>
    [Fact]
    public void ObserverClassification_DoesNotIncludeTheMutatingNotificationControlOp()
    {
        var seam = ShellSource.Load("Testing.TestSeam.cs");
        var isObserver = seam.Method("IsObserver").ToString();
        Assert.DoesNotContain("\"notification-control\"", isObserver);
        Assert.Contains("\"notification-log\"", isObserver);
        Assert.Contains("\"notification-info\"", isObserver);
        Assert.Contains("\"clipboard-grants\"", isObserver);
    }

    /// <summary>
    /// The profiles op is the enumeration half of a per-profile sweep: a
    /// harness asks what this machine's registry resolved and opens each
    /// answer through open-profile, so "every profile" stops being a
    /// hardcoded id list that quietly misses the shells a given box has.
    /// What must stay true for that to be safe: the op only READS the
    /// registry (an enumeration that opens anything would run a shell the
    /// driver never named), it reads the registry's own visible set rather
    /// than a reimplementation (a second discovery is a second thing to
    /// drift), and none of it reaches a shipping build.
    /// </summary>
    [Fact]
    public void TheProfilesOpListsTheRegistry_WithoutOpeningAnything()
    {
        var source = ShellSource.Load("Testing.TestSeamProfileOps.cs");
        var profiles = source.Method("Profiles");
        AssertInsideTheBuildGate(source.Root, profiles.Span, "the profiles op");

        // The registry's own enumeration, not a reimplementation: the case
        // reads App.ProfileRegistry and iterates its Profiles list.
        Assert.Contains("App.ProfileRegistry", profiles.ToString(), StringComparison.Ordinal);
        Assert.Contains(".Profiles", profiles.ToString(), StringComparison.Ordinal);

        // Read-only. An op named "profiles" that opened a tab, routed an
        // action or resolved-then-launched would run shells the driver
        // never asked for; the sweep opens what it wants through
        // open-profile, by id, where the driver can see it.
        Assert.Empty(profiles.Calls("window.OpenProfile"));
        Assert.Empty(profiles.Calls("window.TestSeamRouter.Invoke"));
        Assert.DoesNotContain(
            profiles.DescendantNodes().OfType<Microsoft.CodeAnalysis.CSharp.Syntax
                .MemberAccessExpressionSyntax>(),
            m => m.Name.Identifier.ValueText == "Resolve");

        // And the answer is the enumeration itself: one array whose rows
        // carry the id a driver can hand straight back to open-profile,
        // and the command, so a driver can classify a profile (a cold
        // WSL launch and a cmd launch are not the same wait).
        Assert.Contains("\"profiles\"", profiles.ToString(), StringComparison.Ordinal);
        Assert.Contains("\"id\"", profiles.ToString(), StringComparison.Ordinal);
        Assert.Contains("\"command\"", profiles.ToString(), StringComparison.Ordinal);
    }

    /// <summary>
    /// The request reader has a ceiling.
    ///
    /// StreamReader.ReadLineAsync does not: it buffers until a newline
    /// arrives, so a client that opens the pipe and streams bytes without one
    /// walks the whole terminal out of memory without ever dispatching an op.
    /// The cap has to sit under the reader, which means the reader cannot be
    /// a StreamReader.
    /// </summary>
    [Fact]
    public void Requests_AreLengthCapped_BeforeAnythingParsesThem()
    {
        var source = ShellSource.Load("Testing.TestSeam.cs");
        var serve = source.Method("ServeConnectionAsync");

        var reader = Assert.Single(
            serve.DescendantNodes().OfType<ObjectCreationExpressionSyntax>(),
            c => c.Type.ToString() == "BoundedLineReader");
        Assert.Equal("MaxRequestBytes", reader.ArgumentList!.Arguments[1].ToString());

        // No StreamReader over the pipe anywhere in the seam: the unbounded
        // reader coming back is the regression, and it comes back by someone
        // reaching for the obvious type.
        Assert.DoesNotContain(
            source.Root.DescendantNodes().OfType<ObjectCreationExpressionSyntax>(),
            c => c.Type.ToString() == "StreamReader");

        // The cap is a real number, not a sentinel that disables it.
        var cap = source.Field("MaxRequestBytes").Variable.Initializer!.Value.ToString();
        Assert.Equal("64 * 1024", cap);

        // An overlong line ends the connection rather than being trimmed and
        // parsed: the bytes after the cap are of unknown shape, and treating
        // whatever follows as the next request turns a length bug into a
        // parsing bug.
        var tooLong = Assert.Single(
            serve.DescendantNodes().OfType<IfStatementSyntax>(),
            i => i.Condition.ToString().Contains("LineStatus.TooLong", StringComparison.Ordinal));
        Assert.Contains(
            tooLong.Statement.DescendantNodesAndSelf(),
            n => n is ReturnStatementSyntax);
    }

    /// <summary>
    /// The build gate: a shipping Release defines no TESTSEAM, so every seam
    /// op compiles to nothing and a binary a user installs has no pipe to
    /// reach. The `#if` regions the other tests pin are only as good as the
    /// property that decides the symbol, and that property lives in MSBuild
    /// where no C# scan can see it.
    ///
    /// Read as XML rather than as text, so a commented-out property or a
    /// condition moved into an attribute cannot pass on a substring.
    /// </summary>
    [Fact]
    public void TheSeam_IsCompiledOutOfShippingBuilds()
    {
        var asm = System.Reflection.Assembly.GetExecutingAssembly();
        using var stream = asm.GetManifestResourceStream(
            "Ghostty.Tests.Build.Directory.Build.targets")!;
        var doc = System.Xml.Linq.XDocument.Load(stream);

        var enabled = Assert.Single(
            doc.Descendants(), e => e.Name.LocalName == "TestSeamEnabled");
        var condition = enabled.Attribute("Condition")?.Value;
        Assert.False(
            string.IsNullOrWhiteSpace(condition),
            "TestSeamEnabled has no Condition, so every build defines TESTSEAM "
            + "and the seam ships");
        // Debug, or an explicit opt-in. Anything else -- notably a condition
        // that also admits Release -- is the gate gone.
        Assert.Contains("'$(Configuration)' == 'Debug'", condition!, StringComparison.Ordinal);
        Assert.Contains("'$(TestSeam)' == 'true'", condition!, StringComparison.Ordinal);
        Assert.DoesNotContain("Release", condition!, StringComparison.Ordinal);

        // And the symbol is defined only when that property says so.
        //
        // Selected by CONDITION, not by value. Selecting on "the value
        // mentions TESTSEAM" matched a second element the moment
        // TESTSEAM_OPTIN arrived, and the file legitimately has more than one
        // constant in that family; the gate this test is about is the one
        // keyed off TestSeamEnabled.
        var define = Assert.Single(
            doc.Descendants(),
            e => e.Name.LocalName == "DefineConstants"
                 && (e.Attribute("Condition")?.Value
                        .Contains("TestSeamEnabled", StringComparison.Ordinal) ?? false));
        Assert.Equal(
            "'$(TestSeamEnabled)' == 'true'",
            define.Attribute("Condition")?.Value);
        Assert.Contains("TESTSEAM", define.Value, StringComparison.Ordinal);
    }

    /// <summary>
    /// What CurrentUserOnly actually produces, asked of the kernel rather
    /// than of the documentation.
    ///
    /// This is the one test here that runs rather than reads. It stands up a
    /// pipe with the seam's own options and reads back the DACL Windows put
    /// on it, because the finding that started this work was that the DEFAULT
    /// DACL grants Everyone and ANONYMOUS LOGON generic read -- which no
    /// amount of reading the constructor would have told anyone. If a future
    /// runtime changes what the flag means, the flag being present in the
    /// source stops being evidence and only this notices.
    /// </summary>
    [Fact]
    [System.Runtime.Versioning.SupportedOSPlatform("windows")]
    public void ThePipeAclAdmitsThisUserAlone()
    {
        // xunit 2.9 has no runtime skip. The whole suite is Windows-only in
        // practice, so this guard is for a hypothetical host rather than a
        // configuration anyone runs; on Windows it never returns early.
        if (!OperatingSystem.IsWindows()) return;

        var world = new System.Security.Principal.SecurityIdentifier(
            System.Security.Principal.WellKnownSidType.WorldSid, null);
        var anonymous = new System.Security.Principal.SecurityIdentifier(
            System.Security.Principal.WellKnownSidType.AnonymousSid, null);
        var me = System.Security.Principal.WindowsIdentity.GetCurrent().User!;

        // The unsecured pipe first, so this test is an oracle rather than an
        // assertion that could pass because the probe returned nothing useful.
        // This is the finding, reproduced: Everyone and ANONYMOUS LOGON in the
        // DACL of a pipe created exactly the way the seam used to create one.
        var unsecured = GrantedSids(System.IO.Pipes.PipeOptions.Asynchronous);
        Assert.Contains(world, unsecured);
        Assert.Contains(anonymous, unsecured);

        // And the same constructor with the flag the seam now passes.
        var secured = GrantedSids(
            System.IO.Pipes.PipeOptions.Asynchronous
            | System.IO.Pipes.PipeOptions.CurrentUserOnly);
        Assert.DoesNotContain(world, secured);
        Assert.DoesNotContain(anonymous, secured);
        Assert.Equal(new[] { me }, secured);
    }

    /// <summary>
    /// The SIDs an access-allowed ACE names on a pipe created with these
    /// options, read back off the handle.
    /// </summary>
    [System.Runtime.Versioning.SupportedOSPlatform("windows")]
    private static List<System.Security.Principal.SecurityIdentifier> GrantedSids(
        System.IO.Pipes.PipeOptions options)
    {
        var name = "wintty-seam-acl-" + System.Guid.NewGuid().ToString("N");
        using var pipe = new System.IO.Pipes.NamedPipeServerStream(
            name, System.IO.Pipes.PipeDirection.InOut, 1,
            System.IO.Pipes.PipeTransmissionMode.Byte, options);

        var descriptor = new System.Security.AccessControl.RawSecurityDescriptor(
            PipeSecurityProbe.Sddl(pipe.SafePipeHandle));
        Assert.NotNull(descriptor.DiscretionaryAcl);
        return descriptor.DiscretionaryAcl!
            .OfType<System.Security.AccessControl.CommonAce>()
            .Where(a => a.AceType == System.Security.AccessControl.AceType.AccessAllowed)
            .Select(a => a.SecurityIdentifier)
            .ToList();
    }

    /// <summary>
    /// The fuzz suite's gesture commands are only honest while they drive
    /// the strip's REAL pointer handlers: each op routes to its one strip
    /// walker, select goes through the manager's own activation, and the
    /// shared walk feeds DragMove under the seam's pointer id with the
    /// Low-priority handoff per tick -- never a second implementation of
    /// the grammar.
    /// </summary>
    [Fact]
    public void TheGestureOps_DriveTheStripsRealHandlers()
    {
        // The gesture ops live in their own module; select, which goes
        // through the manager, has not left the legacy switch.
        var drag = ShellSource.Load("Testing.TestSeamDragOps.cs");
        Assert.Single(drag.Root.Calls("strip.TestSeamDragPacedAsync"));
        Assert.Single(drag.Root.Calls("strip.TestSeamDragZoneAsync"));
        Assert.Single(drag.Root.Calls("strip.TestSeamDragToHeaderAsync"));
        var dispatch = ShellSource.Load("Testing.TestSeam.cs").Method("ExecuteOnUiThreadAsync");
        Assert.Single(dispatch.Calls("manager.Activate"));

        var strip = ShellSource.Load("Tabs.VerticalTabStrip.xaml.cs");
        var walk = strip.Method("SeamWalkAsync");
        var move = walk.Calls("DragMove").Single();
        Assert.Contains("TestSeamPointerId", move.ToString());
        Assert.Single(walk.Calls("Testing.TestSeam.WaitForLowPriorityAsync"));
        // Wall-clock pacing is the walker's own optional tick, for the
        // filming driver; the settle handoff above stays unconditional.
        Assert.Contains("Task.Delay(tickDelayMs)", walk.ToString());
        foreach (var name in new[]
        {
            "TestSeamDragPacedAsync", "TestSeamDragZoneAsync", "TestSeamDragToHeaderAsync",
        })
        {
            var walker = strip.Method(name);
            Assert.Single(walker.Calls("DragPress"));
            Assert.Single(walker.Calls("DragRelease"));
        }
    }

    /// <summary>
    /// Every walker that must cross aims with the machine's own numbers,
    /// at every site: Evaluate's inequality is strict (center PLUS the
    /// token), so a walker aiming AT a slot center stalls one token short
    /// of its final commit -- the exact regression the base walker
    /// shipped. The base and paced walkers must overshoot past the center
    /// in the travel direction by TabStripMotion.CrossingHysteresisPx (a
    /// literal would fall silently behind a token change), the zone walk
    /// overshoots by the same token, and the header walk re-reads the
    /// header's live center every tick, because crossings churn the list
    /// under the walk.
    /// </summary>
    [Fact]
    public void TheBoundaryAndHeaderWalks_AimWithTheMachinesOwnNumbers()
    {
        var strip = ShellSource.Load("Tabs.VerticalTabStrip.xaml.cs");
        foreach (var name in new[]
        {
            "TestSeamDragAsync", "TestSeamDragPacedAsync", "TestSeamDragZoneAsync",
        })
        {
            Assert.Contains(
                "TabStripMotion.CrossingHysteresisPx",
                strip.Method(name).ToString());
        }
        // The slot walkers must aim PAST the center in the travel
        // direction, not merely mention the token somewhere.
        foreach (var name in new[] { "TestSeamDragAsync", "TestSeamDragPacedAsync" })
        {
            Assert.Contains("Math.Sign(to - from)", strip.Method(name).ToString());
        }

        var header = strip.Method("TestSeamDragToHeaderAsync");
        var headerWalk = header.Calls("SeamWalkAsync").Single();
        Assert.Contains("HeaderCenterY(group)", headerWalk.ToString());
    }

    /// <summary>
    /// The palette settle wait is seam-only code: it exists so the palette
    /// ops can answer once the theme list has nothing in flight, and it
    /// reads the window's seam accessors to know that. It spent a commit
    /// outside the build gate, compiled into every shipping build as dead
    /// private code against the file's own header contract, and its
    /// insertion stacked a second summary onto the drag handoff's doc
    /// comment, leaving THAT method undocumented with no compiler warning
    /// to say so (doc generation is off). Both shapes are pinned here.
    /// </summary>
    [Fact]
    public void ThePaletteSettleWait_IsSeamOnly_AndTheDragHandoffKeepsItsOwnDoc()
    {
        // The settle wait moved with the palette ops into their own module,
        // so it is inside the build gate by the whole-file rule that
        // EverySeamModule_IsOneContiguousBuildGateRegion enforces on it.
        var module = ShellSource.Load("Testing.TestSeamPaletteOps.cs");
        var wait = module.Method("WaitForPaletteSettledAsync");
        AssertInsideTheBuildGate(
            module.Root, wait.Span, "WaitForPaletteSettledAsync");

        // The drag handoff is the one deliberate resident outside the gate
        // (the strip's own walkers call it, so gating it would take the
        // strip down in a build with no seam). Which methods may live there
        // is TheSeamHost_ShipsOnlyItsTwoDocumentedResidentsAfterTheGate's
        // claim, in TestSeamRegistryTests; here only its own doc is pinned,
        // because a position relative to the settle wait no longer exists
        // once the two are in different files.
        var low = ShellSource.Load("Testing.TestSeam.cs").Method("WaitForLowPriorityAsync");
        Assert.Equal(1, low.GetLeadingTrivia().Count(t =>
            t.IsKind(SyntaxKind.SingleLineDocumentationCommentTrivia)));
    }

    /// <summary>
    /// The filming driver aligns frames to the paced walk's own clock, so
    /// the commit timestamp must come from the manager index moving --
    /// gesture truth, not a schedule -- and the drag response must carry
    /// it out, along with the release stamp.
    /// </summary>
    [Fact]
    public void ThePacedWalk_TimestampsTheCommit_AndTheResponseCarriesIt()
    {
        var strip = ShellSource.Load("Tabs.VerticalTabStrip.xaml.cs");
        var paced = strip.Method("TestSeamDragPacedAsync").ToString();
        Assert.Contains("outcome.ReleaseMs = clock.ElapsedMilliseconds", paced);

        // The commit stamp must be taken INSIDE the walk closure, where
        // it lands on the tick the manager index moved -- the earliest
        // honest reading. The post-walk fallback alone stamps LATE,
        // which SHRINKS the measured gap and breaks the oracle's
        // "a flattering gap is impossible" polarity.
        var walked = strip.Method("TestSeamDragPacedAsync").DescendantNodes()
            .OfType<Microsoft.CodeAnalysis.CSharp.Syntax.LocalFunctionStatementSyntax>()
            .Single(f => f.Identifier.ValueText == "Walked").ToString();
        Assert.Contains("_manager.IndexOf(tab) != from", walked);
        Assert.Contains("outcome.CommitMs = clock.ElapsedMilliseconds", walked);

        var drag = ShellSource.Load("Testing.TestSeamDragOps.cs");
        var response = drag.Method("DragJson").ToString();
        Assert.Contains("\"commitMs\"", response);
        Assert.Contains("\"releaseMs\"", response);

        var seam = ShellSource.Load("Testing.TestSeam.cs");

        // And the state block names the active tab through the manager's
        // own index, for the guard scenario that asserts the fold moved
        // nothing.
        var state = seam.Method("WriteState");
        var active = state.Calls("manager.IndexOf").Single();
        Assert.Equal("manager.ActiveTab", active.ArgumentList.Arguments[0].ToString());
    }

    /// <summary>
    /// Every failure the seam reports names the exception's TYPE, and the
    /// op that actually failed.
    ///
    /// Reporting <c>ex.Message</c> alone was the whole of #942's diagnostic
    /// half: several types that reach these handlers carry an empty Message,
    /// so an acceptance run's first op answered
    /// <c>{"ok":false,"op":"ui","error":""}</c> -- something threw, and the
    /// seam would not say what. The op field lied as well: both failures in
    /// the UI-thread marshal reported the literal "ui" rather than the
    /// command that failed, so a driver reading the response alone could not
    /// even name the op.
    ///
    /// Counts are pinned on both sweeps. A guard that only checks the sites
    /// it knows about reports green the day a third reporting site is added
    /// with the old shape.
    /// </summary>
    [Fact]
    public void EveryReportedFailure_NamesTheExceptionType_AndTheFailingOp()
    {
        var seam = ShellSource.Load("Testing.TestSeam.cs");

        // Nothing hands Error a bare message. The parse arm's interpolated
        // "request is not JSON: {ex.Message}" is deliberately still allowed:
        // JsonException always carries one, and it arrives with its context.
        // Matched as a tree, not as the text "ex.Message": a new site spelled
        // `catch (COMException e) { Error(op, e.Message); }` is a different
        // identifier and would walk straight through a substring rule.
        Assert.DoesNotContain(
            SeamModules().SelectMany(module =>
                module.Source.Root.Calls("Error").Concat(module.Source.Root.Calls("TestSeamResponse.Error"))),
            c => c.ArgumentList.Arguments.Count > 1
                 && c.ArgumentList.Arguments[1].Expression is MemberAccessExpressionSyntax m
                 && m.Name.Identifier.ValueText == "Message");

        // The unfiltered general handlers split into three shapes, and every
        // one of them keeps the type in front of the client. The ones that
        // can still answer a client -- the dispatch's, the marshal's, and the
        // per-command infrastructure catch -- report through Error carrying
        // Describe's result. "Describe is called somewhere in the handler" is
        // satisfied by
        //     Debug.WriteLine(Describe(ex));
        //     done.SetResult(Error(op, "command failed"));
        // which restores #942's symptom exactly, so the argument is pinned.
        // The ones with no client left to answer -- the response write and
        // the accept loop -- record through Diag instead, still carrying
        // Describe; a bare Diag(ex.Message) there would be the same
        // empty-message hole, just off the pipe. A third shape reports beside
        // the rest of an answer: the palette readout keeps every other field
        // when one cannot be taken, and puts Describe's text in the answer's
        // lookError instead of failing it.
        //
        // Swept across every seam module, not the host alone: the handlers
        // live wherever their ops do, and a sweep that read only TestSeam.cs
        // would report green the day a module grew a bare one. The corpus is
        // whatever the tier composed, so this asserts no count: a composed
        // tier legitimately carries handlers of its own (a composed op module
        // is swept here the day it lands). What is pinned is that every
        // handler found lands in exactly one shape and satisfies that shape's
        // rule, plus the non-vacuity guards below the sweep.
        // Every handler is read through SeamModules(), and the module's tail
        // travels with it: a loaded ShellSource names itself by the caller's
        // dotted tail (ShellSource.Name is empty on a Load-ed instance), and
        // a failure message has to say which module the handler is in.
        var general = SeamModules()
            .SelectMany(module => module.Source.Root.DescendantNodes().OfType<CatchClauseSyntax>()
                .Select(c => (Module: module.Tail, Handler: c)))
            .Where(entry => entry.Handler.Filter is null
                            && entry.Handler.Declaration?.Type.ToString() == "Exception")
            .ToList();
        static string Where((string Module, CatchClauseSyntax Handler) entry)
            => $"{entry.Module}:{entry.Handler.GetLocation().GetLineSpan().StartLinePosition.Line + 1}";
        // Not a count, a floor: an empty corpus, or a host stripped of its
        // handlers, must not read green. The host keeps its five (the
        // dispatch, the marshal, the response write, the accept loop and the
        // per-command infrastructure catch); a module below names itself.
        Assert.NotEmpty(general);

        var answering = general.Where(e => e.Handler.Calls("Error").Any()).ToList();
        var recording = general.Where(e => !e.Handler.Calls("Error").Any() && e.Handler.Calls("Diag").Any()).ToList();
        var readout = general.Where(e => !e.Handler.Calls("Error").Any() && !e.Handler.Calls("Diag").Any()).ToList();
        // Every shape stays lived-in somewhere. The host floor below only
        // guarantees the host's own handlers, so a refactor that moves a whole
        // shape out of every module (the readout, say, when the palette
        // readout is pulled into a module of its own and that module stops
        // being embedded) would lose a class of error handling and the floor
        // would still pass. Checked before the floor, so a shape lost from the
        // host is named as the shape it is and not as a smaller host.
        Assert.True(answering.Any(),
            "no general handler answers a client through Error any more: the shape that reports a "
            + "fault back to the caller is gone from every module");
        Assert.True(recording.Any(),
            "no general handler records through Diag any more: the shape that keeps a fault on the "
            + "record when no client is left to answer is gone from every module");
        Assert.True(readout.Any(),
            "no general handler reports beside the rest of an answer any more (the readout shape: "
            + "Describe in an assignment, a sentinel in the reply, or a relay): it is gone from every module");

        const string host = "Testing.TestSeam.cs";
        var byModule = general.GroupBy(entry => entry.Module).ToDictionary(g => g.Key, g => g.Count());
        Assert.True(byModule.GetValueOrDefault(host) >= 5,
            $"the host carries {byModule.GetValueOrDefault(host)} general handlers, expected at least 5: "
            + string.Join(", ", byModule.Select(pair => $"{pair.Key}={pair.Value}")));
        // Matched on the callee, receiver allowed: the readout lives in the
        // palette module and reaches Describe as TestSeam.Describe, while a
        // handler in the host spells it bare. What must hold in both is that
        // the text put in the answer is Describe's, not the bare message.
        static bool Described(CatchClauseSyntax handler)
            => handler.DescendantNodes().OfType<AssignmentExpressionSyntax>()
                .Any(a => a.Right.DescendantNodesAndSelf().OfType<InvocationExpressionSyntax>()
                    .Any(i => (i.CalleeText() is "Describe" or "TestSeam.Describe")
                              && i.ArgumentList.Arguments.Count == 1
                              && i.ArgumentList.Arguments[0].ToString() == "ex"));
        // A best-effort read that failed writes its sentinel straight into
        // the answer's JSON, where the sentinel IS the failure's description
        // and a type name has nothing to add.
        static bool Degraded(CatchClauseSyntax handler)
            => handler.DescendantNodes().OfType<InvocationExpressionSyntax>()
                .Any(i => i.Expression.ToString().StartsWith("json.Write", StringComparison.Ordinal)
                          && i.ArgumentList.Arguments.Any(
                              a => a.ToString().Contains("-1", StringComparison.Ordinal)));
        // A relay: the handler hands the exception to the task its caller is
        // awaiting (TrySetException / SetException), and that caller's own
        // general handler reports it through one of the shapes above. This is
        // not a swallow: the fault travels to the client with its type, one
        // hop later, which is the shape a timer tick or a callback has to take
        // when it has no client of its own to answer. Both shapes answer; a
        // handler doing none of these swallows the exception silently, and
        // that is the defect this pin exists for.
        static bool Relayed(CatchClauseSyntax handler)
            => handler.CallsEndingWith("TrySetException").Concat(handler.CallsEndingWith("SetException"))
                .Any(i => i.ArgumentList.Arguments.Count == 1
                          && i.ArgumentList.Arguments[0].ToString() == "ex");
        foreach (var entry in answering)
        {
            Assert.True(entry.Handler.Call("Error").Arg(1) == "Describe(ex)",
                $"{Where(entry)}: an answering handler reports '{entry.Handler.Call("Error").Arg(1)}' where Describe(ex) belongs, "
                + "so a failure is reported without its type");
        }
        foreach (var entry in recording)
        {
            var diag = Assert.Single(entry.Handler.Calls("Diag"));
            Assert.True(diag.ToString().Contains("Describe(ex)", StringComparison.Ordinal),
                $"{Where(entry)}: a recording handler writes Diag without Describe(ex), "
                + "so an empty-message exception leaves no type behind");
        }
        foreach (var entry in readout)
        {
            Assert.True(Described(entry.Handler) || Degraded(entry.Handler) || Relayed(entry.Handler),
                $"{Where(entry)}: a general handler answers with neither Describe(ex), a sentinel written into the reply, "
                + "nor a relay to the awaiting caller's handler: it swallows the exception without a type and without a "
                + "visible degradation");
        }
        // The fork's own readout is named, so its loss is a failure rather
        // than a smaller bucket: the palette module keeps every other field
        // when one cannot be taken, and puts Describe's text into the answer's
        // lookError. Matched on the callee, receiver allowed: the palette
        // reaches Describe as TestSeam.Describe, while a handler in the host
        // spells it bare.
        var paletteReadout = readout.Where(e => e.Module == "Testing.TestSeamPaletteOps.cs").ToList();
        Assert.True(paletteReadout.Count == 1,
            $"the palette readout is {paletteReadout.Count} where 1 belongs: a composed tier may add handlers, "
            + "but the fork's own readout must stay exactly once");
        var inAnswer = paletteReadout[0];
        Assert.Contains(inAnswer.Handler.DescendantNodes().OfType<AssignmentExpressionSyntax>(),
            a => a.Right.DescendantNodesAndSelf().OfType<InvocationExpressionSyntax>()
                .Any(i => (i.CalleeText() is "Describe" or "TestSeam.Describe")
                          && i.ArgumentList.Arguments.Count == 1
                          && i.ArgumentList.Arguments[0].ToString() == "ex"));

        // Describe leads with the type, whatever the message turns out to
        // be, and reaches for the frame that threw.
        var describe = seam.Method("Describe");
        // The type SEEDS the builder, so it is unconditional. Merely finding
        // `ex.GetType().Name` somewhere in the method also passes for
        //     if (!string.IsNullOrWhiteSpace(ex.Message)) text.Append(ex.GetType().Name)...
        // which answers an empty-message exception with no type at all.
        var seeded = Assert.Single(
            describe.DescendantNodes().OfType<ObjectCreationExpressionSyntax>().ToList(),
            o => o.Type.ToString() == "StringBuilder");
        Assert.Equal("ex.GetType().Name", seeded.ArgumentList!.Arguments[0].ToString());

        // And the frame is appended, not merely computed.
        Assert.Single(describe.Calls("TopFrame"));
        Assert.Contains(
            describe.DescendantNodes().OfType<InvocationExpressionSyntax>(),
            i => i.ArgumentList.Arguments.Count == 1
                 && i.ArgumentList.Arguments[0].ToString() == "frame");

        // The marshal reports under the caller's op, never a fixed literal.
        var marshal = seam.Method("RunOnUiThreadAsync");
        Assert.Contains(marshal.ParameterList.Parameters, p => p.Identifier.ValueText == "op");
        var reports = marshal.Calls("Error");
        Assert.Equal(2, reports.Count);
        foreach (var report in reports) Assert.Equal("op", report.Arg(0));

        // And the op it reports under is the one the request named.
        Assert.Equal("opName", seam.Method("ExecuteAsync").Call("RunOnUiThreadAsync").Arg(1));
    }

    /// <summary>
    /// The menu, scroll, overview-key and search-key ops stand in for a
    /// right-click, a wheel and two keys, so what they must not do is grow a
    /// second implementation of any of them, and nothing they add may reach a
    /// shipping build. The pane menu runs the right-click's own press and
    /// release halves, capture gate and armed flag included, and the pointer
    /// handlers call the same two halves; the tab menu is the item's own
    /// ContextFlyout shown at the item; dismiss closes flyouts and nothing
    /// else; scroll is the wheel handler's discrete notch into the same native
    /// call; the two key ops run the one handler the control's KeyDown uses,
    /// and report whether focus sits where a real key would land.
    /// </summary>
    [Fact]
    public void TheMenuScrollAndKeyOps_TakeTheProductsOwnPaths()
    {
        var seam = ShellSource.Load("Testing.TestSeam.cs");
        var menu = seam.Case("ExecuteOnUiThreadAsync", "\"menu\"");
        AssertInsideTheBuildGate(seam.Root, menu.Span, "the menu op");
        Assert.Single(menu.Calls(
            "manager.ActiveTab.PaneHost.ActiveLeaf.Terminal().TestSeamRightClick"));
        Assert.Single(menu.Calls("host.TestSeamOpenTabMenu"));
        Assert.Single(menu.Calls("OpenFlyoutPopups"));

        // Dismiss reaches only popups whose presenter is a menu's or a
        // flyout's, so it cannot close the palette, the switcher or the
        // overview. Compared as whole names: a substring test for
        // "FlyoutPresenter" is satisfied by MenuFlyoutPresenter alone.
        Assert.Single(seam.Method("OpenFlyoutPopups").Calls("FlyoutPresenterOf"));
        var presenterTypes = seam.Method("FlyoutPresenterOf").DescendantNodes()
            .OfType<BinaryPatternSyntax>()
            .SelectMany(p => new[] { p.Left.ToString(), p.Right.ToString() })
            .ToList();
        Assert.Equal(
            new[]
            {
                "Microsoft.UI.Xaml.Controls.MenuFlyoutPresenter",
                "Microsoft.UI.Xaml.Controls.FlyoutPresenter",
            },
            presenterTypes);

        // The right-click: the seam calls the two halves in order, and the
        // pointer handlers call exactly the same two, so a broken capture
        // gate or flag breaks both.
        var terminal = ShellSource.Load("Controls.TerminalControl.xaml.cs");
        var rightClick = terminal.Method("TestSeamRightClick");
        Assert.Single(rightClick.Calls("BeginRightClickMenu"));
        Assert.Single(rightClick.Calls("CompleteRightClickMenu"));
        Assert.Single(terminal.Method("OnPointerPressed").Calls("BeginRightClickMenu"));
        Assert.Single(terminal.Method("OnPointerReleased").Calls("CompleteRightClickMenu"));
        Assert.Contains("NativeMethods.SurfaceMouseCaptured",
            terminal.Method("BeginRightClickMenu").ToString());
        var raise = terminal.Method("CompleteRightClickMenu").Call("ContextMenuRequested?.Invoke");
        Assert.Equal("position", raise.Arg(1));
        // Three sites raise the pane menu: the pointer release carries a
        // position; the keyboard invocation and the IME sink's own context
        // request do not, so the flyout anchors to the control. A count is not
        // enough any more — assert which site carries what.
        Assert.Equal("null", terminal.Method("OnContextRequested")
            .Call("ContextMenuRequested?.Invoke").Arg(1));
        Assert.Equal("null", terminal.Method("OnImeSinkContextRequested")
            .Call("ContextMenuRequested?.Invoke").Arg(1));
        // ... and nothing else raises it, which is what the count protected
        // before the per-site arguments replaced it.
        Assert.Equal(3, terminal.Root.Calls("ContextMenuRequested?.Invoke").Count);

        var tabs = ShellSource.Load("Tabs.TabHost.xaml.cs");
        var openTab = tabs.Method("TestSeamOpenTabMenu");
        var show = openTab.Call("flyout.ShowAt");
        Assert.Equal("item", Assert.Single(show.ArgumentList.Arguments).ToString());
        Assert.Contains("item.ContextFlyout", openTab.ToString());

        var terminalOps = ShellSource.Load("Testing.TestSeamTerminalOps.cs");
        var scroll = terminalOps.Method("Scroll");
        AssertInsideTheBuildGate(terminalOps.Root, scroll.Span, "the scroll op");
        Assert.Single(scroll.Calls("terminal.TestSeamScroll"));
        var wheel = terminal.Method("TestSeamScroll").Call("NativeMethods.SurfaceMouseScroll");
        Assert.Equal("0.0", wheel.Arg(1));
        Assert.Equal("notches", wheel.Arg(2));
        Assert.Equal("0", wheel.Arg(3));
        // Same native entry the pointer handler feeds.
        Assert.Single(terminal.Method("OnPointerWheelChanged")
            .Calls("NativeMethods.SurfaceMouseScroll"));

        // The overview's keys go through the one handler its KeyDown uses,
        // and the op reads focus before pressing.
        var overviewKey = seam.Case("ExecuteOnUiThreadAsync", "\"overview-key\"");
        AssertInsideTheBuildGate(seam.Root, overviewKey.Span, "the overview-key op");
        Assert.Single(overviewKey.Calls("window.TestSeamOverviewUI.TestSeamKey"));
        Assert.Contains("window.TestSeamOverviewUI.TestSeamHoldsFocus", overviewKey.ToString());
        var overview = ShellSource.Load("Tabs.TabOverviewControl.xaml.cs");
        Assert.Equal("key", overview.Method("TestSeamKey").Call("HandleKey").Arg(0));
        Assert.Equal("e.Key", overview.Method("OnKeyDown").Call("HandleKey").Arg(0));

        // The needle box likewise.
        var searchKey = seam.Case("ExecuteOnUiThreadAsync", "\"search-key\"");
        AssertInsideTheBuildGate(seam.Root, searchKey.Span, "the search-key op");
        Assert.Single(searchKey.Calls("bar.TestSeamNeedleKey"));
        Assert.Contains("bar.TestSeamNeedleFocused", searchKey.ToString());
        var searchBar = ShellSource.Load("Controls.Search.SearchBarControl.xaml.cs");
        Assert.Single(searchBar.Method("TestSeamNeedleKey").Calls("HandleNeedleKey"));
        var fromKeyDown = searchBar.Method("OnNeedleKeyDown").Call("HandleNeedleKey");
        Assert.Equal("e.Key", fromKeyDown.Arg(0));
        Assert.Equal("shift", fromKeyDown.Arg(1));

        // Every product-side helper these ops use is compiled out of a
        // shipping build; the refactored handlers they share stay in.
        var frame = ShellSource.Load("MainWindow.FrameChords.cs");
        foreach (var (file, member) in new (ShellSource, string)[]
        {
            (terminal, "TestSeamRightClick"), (terminal, "TestSeamScroll"),
            (terminal, "TestSeamViewport"), (terminal, "TestSeamSearchBar"),
            (tabs, "TestSeamOpenTabMenu"),
            (overview, "TestSeamKey"), (overview, "TestSeamHoldsFocus"),
            (searchBar, "TestSeamNeedleKey"), (searchBar, "TestSeamNeedleFocused"),
            (frame, "TestSeamOverviewOpen"), (frame, "TestSeamOverviewUI"),
        })
        {
            AssertInsideTheBuildGate(file.Root, Member(file, member).Span, member);
        }
        foreach (var (file, member) in new (ShellSource, string)[]
        {
            (terminal, "BeginRightClickMenu"), (terminal, "CompleteRightClickMenu"),
            (overview, "HandleKey"), (searchBar, "HandleNeedleKey"),
        })
        {
            Assert.DoesNotContain("#if", Member(file, member).GetLeadingTrivia().ToFullString());
        }
    }

    /// <summary>
    /// Every seam source under Testing/, discovered from the embedded corpus
    /// rather than a hand-kept list: a new module is swept the day it lands.
    /// For sweeps whose claim is about the whole seam rather than one file.
    /// Each source comes with the dotted tail it was loaded from, so a sweep
    /// can name the module a finding sits in.
    ///
    /// The handler sweep over this corpus asserts no count. The corpus is
    /// whatever the tier composed, and a composed tier carries handlers of
    /// its own, so a number pinned here would be the fork's shape enforced on
    /// every tier. Instead the sweep is guarded three ways: it refuses an
    /// empty result and a host with fewer than its five handlers (below), it
    /// requires every module named below to be present (the floor that
    /// follows), and it holds each handler it finds to the rule of its shape.
    /// </summary>
    private static IEnumerable<(string Tail, ShellSource Source)> SeamModules()
    {
        var tails = ShellSource.AllUnder("Ghostty.Tests.Interop.Sources.Ghostty.Testing.")
            .Select(entry => entry.Tail)
            .Where(tail => tail.EndsWith(".cs", StringComparison.Ordinal))
            .Select(tail => "Testing." + tail)
            .OrderBy(tail => tail, StringComparer.Ordinal)
            .ToList();
        Assert.Contains("Testing.TestSeam.cs", tails);
        // Every op module, by name. The sweeps over this corpus claim the
        // whole seam (every general handler, every bare-message site), and a
        // sweep over a corpus that lost a module is a sweep over less code:
        // a module that stopped being embedded would turn every sweep green
        // without ever being read. Load then refuses a tail that matches
        // nothing, so the corpus and the names cannot drift apart quietly.
        foreach (var module in new[]
        {
            "Testing.TestSeamClipboardOps.cs", "Testing.TestSeamConfigOps.cs",
            "Testing.TestSeamDragOps.cs", "Testing.TestSeamImeOps.cs",
            "Testing.TestSeamNotificationOps.cs", "Testing.TestSeamPaletteOps.cs",
            "Testing.TestSeamProfileOps.cs", "Testing.TestSeamSurfaceOps.cs",
            "Testing.TestSeamTerminalOps.cs", "Testing.TestSeamWindowOps.cs",
        })
        {
            Assert.Contains(module, tails);
        }
        return tails.Select(tail => (tail, ShellSource.Load(tail)));
    }

    /// <summary>The one method, property or field with this name in the file.</summary>
    private static MemberDeclarationSyntax Member(ShellSource file, string name)
        => Assert.Single(file.Root.DescendantNodes().OfType<MemberDeclarationSyntax>(),
            m => m switch
            {
                MethodDeclarationSyntax method => method.Identifier.ValueText == name,
                PropertyDeclarationSyntax property => property.Identifier.ValueText == name,
                FieldDeclarationSyntax field => field.Declaration.Variables
                    .Any(v => v.Identifier.ValueText == name),
                _ => false,
            });
}

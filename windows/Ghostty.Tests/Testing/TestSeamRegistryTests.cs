#if TESTSEAM
using System;
using System.Collections.Generic;
using System.Linq;
using System.Text.Json;
using System.Threading.Tasks;
using Ghostty.Testing;
using Ghostty.Tests.Wiring;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Xunit;

namespace Ghostty.Tests.Testing;

public class TestSeamRegistryTests
{
    /// <summary>
    /// Every wire op that existed before the registry split. Sorted with
    /// ordinal order, the same order the source registrations are compared in.
    /// </summary>
    private static readonly string[] PreChangeOps =
    {
        "chord",
        "clipboard-answer",
        "clipboard-grants",
        "close",
        "collapse",
        "config-state",
        "consumed-close-arms",
        "consumed-close-drive",
        "cycle",
        "drag",
        "drag-header",
        "drag-join",
        "drag-paced",
        "drag-zone",
        "element-rects",
        "focus",
        "focus-pane",
        "get-state",
        "get-theme",
        "group",
        "header-rect",
        "high-contrast",
        "host-key",
        "ime-cancel",
        "ime-changed",
        "ime-char",
        "ime-commit",
        "ime-ended",
        "ime-key",
        "ime-set-text",
        "ime-settle-fallback",
        "ime-settle-final-grace",
        "ime-settle-interval",
        "ime-started",
        "ime-state",
        "ime-trace",
        "ime-trace-clear",
        "layout-frame",
        "menu",
        "mouse",
        "mouse-pos",
        "notices",
        "notification-control",
        "notification-info",
        "notification-log",
        "open-profile",
        "overview-key",
        "palette-key",
        "palette-open",
        "palette-type",
        "pin",
        "probe",
        "profiles",
        "reload-config",
        "screen-history",
        "screen-scroll",
        "screen-text",
        "scroll",
        "search-key",
        "seed-tabs",
        "select",
        "selected-paint",
        "send-text",
        "split",
        "surface-colors",
        "surface-dormant",
        "surface-fault",
        "surface-focus",
        "surface-mem",
        "surface-refresh",
        "surface-size",
        "surface-state",
        "switcher-cells",
        "system-color-scheme",
        "tab-color",
        "tab-idle",
        "tab-labels",
        "tab-status",
        "terminal-character",
        "terminal-key",
        "terminal-retire",
        "toggle-layout",
        "toggle-sidebar",
        "ui-liveness",
        "unpin",
        "vstrip-resolve",
    };

    /// <summary>
    /// Which file owns which op, pinned as one table: the host's legacy
    /// switch and every module. PreChangeOps pins the SET; this pins the
    /// SPLIT, so an op that drifts back onto the switch, or from one module
    /// into another, fails by name while the set still reads complete.
    /// The legacy rows are the tab, layout and host-walking ops, which read
    /// the strips and the window directly and are not module material.
    /// </summary>
    private static readonly (string Owner, string[] Ops)[] PinnedOpHomes =
    {
        ("TestSeam", new[]
        {
            "chord", "close", "collapse", "consumed-close-arms", "consumed-close-drive",
            "cycle", "element-rects", "focus", "focus-pane", "get-state", "group",
            "header-rect", "layout-frame", "menu", "overview-key", "pin", "search-key",
            "seed-tabs", "select", "selected-paint", "split", "switcher-cells", "tab-color",
            "tab-idle", "tab-labels", "tab-status", "toggle-layout", "toggle-sidebar",
            "ui-liveness", "unpin", "vstrip-resolve",
        }),
        ("TestSeamClipboardOps", new[] { "clipboard-answer", "clipboard-grants" }),
        ("TestSeamConfigOps", new[]
        {
            "config-state", "high-contrast", "reload-config", "system-color-scheme",
        }),
        ("TestSeamDragOps", new[]
        {
            "drag", "drag-header", "drag-join", "drag-paced", "drag-zone",
        }),
        ("TestSeamImeOps", new[]
        {
            "ime-cancel", "ime-changed", "ime-char", "ime-commit", "ime-ended", "ime-key",
            "ime-set-text", "ime-settle-fallback", "ime-settle-final-grace",
            "ime-settle-interval", "ime-started", "ime-state", "ime-trace", "ime-trace-clear",
        }),
        ("TestSeamNotificationOps", new[]
        {
            "notices", "notification-control", "notification-info", "notification-log",
        }),
        ("TestSeamPaletteOps", new[] { "get-theme", "palette-key", "palette-open", "palette-type" }),
        ("TestSeamProfileOps", new[] { "open-profile", "profiles" }),
        ("TestSeamSurfaceOps", new[]
        {
            "surface-colors", "surface-dormant", "surface-fault", "surface-focus",
            "surface-mem", "surface-refresh", "surface-size", "surface-state",
        }),
        ("TestSeamTerminalOps", new[]
        {
            "host-key", "mouse", "mouse-pos", "screen-history", "screen-scroll",
            "screen-text", "scroll", "send-text", "terminal-character", "terminal-key",
            "terminal-retire",
        }),
        ("TestSeamWindowOps", new[] { "probe" }),
    };

    /// <summary>
    /// The read-only ops, pinned. This is the exact classification the
    /// legacy IsObserver recognises plus surface-state, the one moved op
    /// registered as an observer. A flip in either place fails the observer
    /// oracle by op name.
    /// </summary>
    private static readonly string[] PinnedObserverOps =
    {
        "clipboard-grants",
        "layout-frame",
        "notification-info",
        "notification-log",
        "selected-paint",
        "surface-state",
    };

    [Fact]
    public async Task UnknownOp_ReturnsTheUnknownOpError()
    {
        var registry = new TestSeamOpRegistry();
        registry.Register("known", false,
            request => Task.FromResult(TestSeamResponse.Ok(request.Op)));

        var response = await TestSeamDispatcher.ExecuteAsync(
            "{\"op\":\"not-an-op\"}",
            registry,
            (_, _) => throw new InvalidOperationException("an unknown op must not execute"));

        using var document = JsonDocument.Parse(response);
        var root = document.RootElement;
        Assert.False(root.GetProperty("ok").GetBoolean());
        Assert.Equal("not-an-op", root.GetProperty("op").GetString());
        Assert.Equal("unknown op 'not-an-op'", root.GetProperty("error").GetString());
    }

    [Fact]
    public void DuplicateOpRegistration_IsRejected()
    {
        var registry = new TestSeamOpRegistry();
        TestSeamOpHandler handler = request =>
            Task.FromResult(TestSeamResponse.Ok(request.Op));

        registry.Register("duplicate", false, handler);
        var error = Assert.Throws<InvalidOperationException>(
            () => registry.Register("duplicate", false, handler));

        Assert.Equal("op 'duplicate' is already registered", error.Message);
        Assert.Equal(1, registry.Count);
    }

    /// <summary>
    /// The registered set must equal the pinned pre-change set exactly: no
    /// gap, no extra, no duplicate. Read from the registration call sites
    /// rather than from a built registry, because the real one is built
    /// around a live MainWindow and cannot be constructed here. Only
    /// registrations reachable from CreateRegistry count: the host's own
    /// calls and the module Register methods CreateRegistry actually invokes.
    /// A literal first argument is the only spelling this accepts, so an op
    /// registered through a variable or a loop fails loudly with file and
    /// line instead of vanishing from the oracle.
    /// </summary>
    [Fact]
    public void EveryPreChangeOp_IsRegisteredExactlyOnce()
    {
        var registrations = RegistryRegistrations();
        var actual = registrations
            .GroupBy(registration => registration.Name, StringComparer.Ordinal)
            .ToDictionary(group => group.Key, group => group.Count(), StringComparer.Ordinal);

        var duplicates = actual
            .Where(pair => pair.Value != 1)
            .Select(pair => $"{pair.Key} x{pair.Value}")
            .OrderBy(text => text, StringComparer.Ordinal)
            .ToArray();
        var missing = PreChangeOps
            .Where(op => !actual.ContainsKey(op))
            .OrderBy(op => op, StringComparer.Ordinal)
            .ToArray();
        var extra = actual.Keys
            .Where(op => !PreChangeOps.Contains(op, StringComparer.Ordinal))
            .OrderBy(op => op, StringComparer.Ordinal)
            .ToArray();

        Assert.True(
            duplicates.Length == 0 && missing.Length == 0 && extra.Length == 0,
            $"registered ops differ from the pinned set. "
            + $"registered more than once: [{string.Join(", ", duplicates)}] "
            + $"missing: [{string.Join(", ", missing)}] "
            + $"extra: [{string.Join(", ", extra)}]");

        Assert.Equal(PreChangeOps.Length, registrations.Count);
    }

    /// <summary>
    /// Each op is registered in exactly one place: the file PinnedOpHomes
    /// names. EveryPreChangeOp reads the set; this reads the split, and is
    /// the one that goes red when an op is re-registered in a second home
    /// (the registry would throw at Start) or moves without its pin moving
    /// with it.
    /// </summary>
    [Fact]
    public void EveryOp_IsRegisteredInItsPinnedHome()
    {
        // The registration's file is its tail under the shell prefix,
        // "Testing.TestSeamTerminalOps.cs"; the owner is the type that file
        // declares, which is the name without directory or extension.
        static string OwnerOf(string file) => file["Testing.".Length..].Replace(".cs", "", StringComparison.Ordinal);

        var homes = RegistryRegistrations()
            .GroupBy(registration => OwnerOf(registration.File), StringComparer.Ordinal)
            .ToDictionary(
                group => group.Key,
                group => group.Select(registration => registration.Name)
                    .OrderBy(name => name, StringComparer.Ordinal).ToArray(),
                StringComparer.Ordinal);
        var expected = PinnedOpHomes.ToDictionary(
            row => row.Owner,
            row => row.Ops.OrderBy(op => op, StringComparer.Ordinal).ToArray(),
            StringComparer.Ordinal);

        Assert.Equal(
            expected.Keys.OrderBy(key => key, StringComparer.Ordinal).ToArray(),
            homes.Keys.OrderBy(key => key, StringComparer.Ordinal).ToArray());
        foreach (var (owner, ops) in expected)
        {
            Assert.True(
                homes.TryGetValue(owner, out var actual),
                $"{owner} registers nothing; expected {ops.Length} ops");
            Assert.True(
                actual!.SequenceEqual(ops, StringComparer.Ordinal),
                $"{owner} registers [{string.Join(", ", actual)}], "
                + $"pinned [{string.Join(", ", ops)}]");
        }

        // The pinned homes are the whole seam: no op is pinned twice across
        // homes, and together they are exactly the pre-change set.
        var pinned = PinnedOpHomes.SelectMany(row => row.Ops).ToList();
        Assert.Equal(pinned.Count, pinned.Distinct(StringComparer.Ordinal).Count());
        Assert.Equal(
            PreChangeOps.OrderBy(op => op, StringComparer.Ordinal).ToArray(),
            pinned.OrderBy(op => op, StringComparer.Ordinal).ToArray());
    }

    /// <summary>
    /// Every seam module's Register method is invoked from CreateRegistry
    /// exactly once, with the shared registry, the window, and the host's
    /// input opt-in where the module takes one. A module whose literal
    /// registrations still sit in its method would otherwise satisfy the
    /// pinned-set oracle while its ops vanished from the real registry.
    /// </summary>
    [Fact]
    public void EverySeamModule_IsWiredFromCreateRegistry()
    {
        var sources = SeamSources();
        var host = sources.Single(source => source.Name == "Testing.TestSeam.cs");
        var createRegistry = host.Method("CreateRegistry");
        var modules = ModuleRegisterSites();
        Assert.Equal(
            new[]
            {
                "TestSeamClipboardOps", "TestSeamConfigOps", "TestSeamDragOps",
                "TestSeamImeOps", "TestSeamNotificationOps", "TestSeamPaletteOps",
                "TestSeamProfileOps", "TestSeamSurfaceOps", "TestSeamTerminalOps",
                "TestSeamWindowOps",
            },
            modules.Select(module => module.TypeName)
                .OrderBy(name => name, StringComparer.Ordinal)
                .ToArray());

        foreach (var module in modules)
        {
            var calls = RegisterCallsUnder(createRegistry)
                .Where(call => call.Expression is MemberAccessExpressionSyntax member
                               && member.Expression is IdentifierNameSyntax receiver
                               && receiver.Identifier.ValueText == module.TypeName)
                .ToList();
            Assert.True(
                calls.Count == 1,
                $"CreateRegistry must call {module.TypeName}.Register exactly once, found {calls.Count}");

            var call = calls[0];
            var parameters = module.Method.ParameterList.Parameters;
            Assert.Equal(parameters.Count, call.ArgumentList.Arguments.Count);
            for (var index = 0; index < parameters.Count; index++)
            {
                var parameterName = parameters[index].Identifier.ValueText;
                var expected = parameterName switch
                {
                    "registry" => "registry",
                    "window" => "window",
                    "inputAllowed" => "_inputAllowed",
                    _ => null,
                };
                Assert.True(
                    expected is not null,
                    $"{module.TypeName}.Register has an unrecognized parameter '{parameterName}'; "
                    + "pin how CreateRegistry passes it before adding the module");
                Assert.Equal(
                    expected,
                    call.ArgumentList.Arguments[index].Expression.ToString());
            }
        }

        // And no module Register is called from anywhere but CreateRegistry.
        foreach (var file in sources)
        {
            foreach (var call in RegisterInvocations(file))
            {
                if (call.Expression is not MemberAccessExpressionSyntax member
                    || member.Expression is not IdentifierNameSyntax receiver
                    || modules.All(module => module.TypeName != receiver.Identifier.ValueText))
                {
                    continue;
                }
                Assert.True(
                    file.Name == host.Name
                    && call.SpanStart >= createRegistry.SpanStart
                    && call.Span.End <= createRegistry.Span.End,
                    $"{file.Name}:{LineOf(call)}: {receiver.Identifier.ValueText}.Register "
                    + "is called outside CreateRegistry");
            }
        }
    }

    /// <summary>
    /// The observer flags on the moved modules and the legacy IsObserver
    /// classification are both pinned to the same baseline. An observer
    /// skips the settle pass; flipping one flag changes timing the harness
    /// relies on.
    /// </summary>
    [Fact]
    public void RegisteredObserverFlags_MatchPinnedClassification()
    {
        var observers = RegistryRegistrations()
            .Where(registration => registration.Observer)
            .Select(registration => registration.Name)
            .OrderBy(name => name, StringComparer.Ordinal)
            .ToArray();
        Assert.Equal(
            PinnedObserverOps.OrderBy(op => op, StringComparer.Ordinal).ToArray(),
            observers);
    }

    /// <summary>
    /// The files under Testing/ that are deliberately NOT one gated region,
    /// and the reason each is allowed to be. Neither opens a pipe, reads the
    /// session token, or reaches a shell.
    /// </summary>
    /// <remarks>
    /// TestSeamStripRow is a plain record plus a measuring helper that the tab
    /// strips' ordinary internal methods return, so gating it would take those
    /// strip members down in a build with no seam.
    ///
    /// TestSeam.cs keeps exactly two residents AFTER its #endif, by design and
    /// pinned by TheSeamHost_ShipsOnlyItsTwoDocumentedResidentsAfterTheGate: WaitForLowPriorityAsync,
    /// which the strips' own drag walkers call, and the TestSeamDragOutcome
    /// data class. It is checked by its own rule below rather than exempted,
    /// because the rule for it is narrower, not looser.
    /// </remarks>
    private static readonly string[] NotOneGatedRegion =
        { "Testing.TestSeamStripRow.cs", "Testing.TestSeam.cs" };

    /// <summary>
    /// Every seam module under Testing/ other than the two documented above
    /// is exactly one contiguous <c>#if TESTSEAM</c> region spanning the whole
    /// file: nothing but whitespace before the directive or after its
    /// <c>#endif</c>. A module that drops the guard, leaves a line outside it,
    /// or grows an <c>#else</c> branch compiles real seam code into a shipping
    /// build, where nothing else would notice.
    /// </summary>
    /// <remarks>
    /// Read from the raw source text, not from a parsed tree: the parse these
    /// tests use defines TESTSEAM, so an unguarded file and a guarded one
    /// produce identical trees. Directives alone are not enough either: two
    /// well-ordered directives say nothing about whether the code sits BETWEEN
    /// them, so the region is also required to be the whole file.
    /// </remarks>
    [Fact]
    public void EverySeamModule_IsOneContiguousBuildGateRegion()
    {
        var seamSources = ShellSource.AllUnder("Ghostty.Tests.Interop.Sources.Ghostty.Testing.")
            .Where(kv => kv.Tail.EndsWith(".cs", StringComparison.Ordinal))
            .ToList();

        // Load-bearing: an empty sweep would read as full coverage.
        Assert.Contains(seamSources, kv => kv.Tail == "TestSeamProtocol.cs");
        Assert.Contains(seamSources, kv => kv.Tail == "TestSeamImeOps.cs");
        Assert.Contains(seamSources, kv => kv.Tail == "TestSeamTerminalOps.cs");
        Assert.Contains(seamSources, kv => kv.Tail == "TestSeamClipboardOps.cs");
        Assert.Contains(seamSources, kv => kv.Tail == "TestSeamNotificationOps.cs");
        Assert.Contains(seamSources, kv => kv.Tail == "TestSeamConfigOps.cs");
        Assert.Contains(seamSources, kv => kv.Tail == "TestSeamWindowOps.cs");

        var offenders = new List<string>();
        foreach (var (tail, text) in seamSources)
        {
            if (NotOneGatedRegion.Contains("Testing." + tail, StringComparer.Ordinal)) continue;

            var directives = ConditionalDirectives(text);
            var lines = text.Replace("\r\n", "\n").Split('\n');
            var firstLine = Array.FindIndex(lines, l => !string.IsNullOrWhiteSpace(l));
            var lastLine = Array.FindLastIndex(lines, l => !string.IsNullOrWhiteSpace(l));
            var isWholeFile = firstLine >= 0
                              && lines[firstLine].Trim() == "#if TESTSEAM"
                              && lines[lastLine].Trim() == "#endif";

            if (directives.Count != 2 || !isWholeFile)
            {
                offenders.Add(
                    $"{tail}: directives [{string.Join(" | ", directives)}], "
                    + $"first line '{lines[firstLine].Trim()}', "
                    + $"last line '{lines[lastLine].Trim()}' "
                    + "(expected exactly #if TESTSEAM first and #endif last)");
            }
        }

        Assert.True(
            offenders.Count == 0,
            "seam module is not one contiguous #if TESTSEAM region: "
            + string.Join("; ", offenders));
    }

    /// <summary>
    /// The host file's narrower rule. TestSeam.cs is one <c>#if TESTSEAM</c>
    /// region, and only its two documented residents may follow the
    /// <c>#endif</c>: the drag handoff the tab strips call, and the drag
    /// outcome type. Anything else after that directive is seam code that
    /// ships. A third type, a second method, or an extra directive there
    /// fails here by name.
    /// </summary>
    [Fact]
    public void TheSeamHost_ShipsOnlyItsTwoDocumentedResidentsAfterTheGate()
    {
        var text = ShellSource.AllUnder("Ghostty.Tests.Interop.Sources.Ghostty.Testing.")
            .Single(kv => kv.Tail == "TestSeam.cs").Text;

        var directives = ConditionalDirectives(text);
        Assert.Equal(new[] { "#if TESTSEAM", "#endif" }, directives);

        // Parse WITHOUT TESTSEAM: what is left standing is exactly what a
        // shipping build compiles from this file.
        var shipping = (Microsoft.CodeAnalysis.CSharp.Syntax.CompilationUnitSyntax)
            Microsoft.CodeAnalysis.CSharp.CSharpSyntaxTree.ParseText(text).GetRoot();
        // The shipped file is one namespace holding exactly the two
        // documented types. Anything else at namespace level -- another
        // type, a delegate, a nested namespace -- would compile into a
        // shipping build, so the whole surface is pinned by name.
        var topLevel = shipping.Members
            .Select(m => m switch
            {
                BaseNamespaceDeclarationSyntax ns => "namespace " + ns.Name,
                DelegateDeclarationSyntax del => "delegate " + del.Identifier.ValueText,
                TypeDeclarationSyntax type => "type " + type.Identifier.ValueText,
                _ => m.Kind().ToString(),
            })
            .ToList();
        Assert.Equal(new[] { "namespace Ghostty.Testing" }, topLevel);

        var ns = Assert.IsAssignableFrom<BaseNamespaceDeclarationSyntax>(shipping.Members[0]);
        var shippedDeclarations = ns.Members
            .Select(m => m switch
            {
                BaseNamespaceDeclarationSyntax nested => "namespace " + nested.Name,
                DelegateDeclarationSyntax del => "delegate " + del.Identifier.ValueText,
                TypeDeclarationSyntax type => "type " + type.Identifier.ValueText,
                _ => m.Kind().ToString(),
            })
            .ToList();
        Assert.Equal(new[] { "type TestSeam", "type TestSeamDragOutcome" }, shippedDeclarations);

        var types = ns.Members.OfType<TypeDeclarationSyntax>().ToList();
        var seamClass = Assert.Single(
            types, t => t.Identifier.ValueText == "TestSeam");
        var outcomeClass = Assert.Single(
            types, t => t.Identifier.ValueText == "TestSeamDragOutcome");

        var shippedMembers = seamClass.Members
            .Select(m => m switch
            {
                MethodDeclarationSyntax method => "method " + method.Identifier.ValueText,
                FieldDeclarationSyntax field => "field " + string.Join(", ", field.Declaration.Variables.Select(v => v.Identifier.ValueText)),
                PropertyDeclarationSyntax property => "property " + property.Identifier.ValueText,
                ConstructorDeclarationSyntax _ => "constructor",
                EventDeclarationSyntax ev => "event " + ev.Identifier.ValueText,
                TypeDeclarationSyntax type => "type " + type.Identifier.ValueText,
                _ => m.Kind().ToString(),
            })
            .ToList();
        Assert.Equal(new[] { "method WaitForLowPriorityAsync" }, shippedMembers);

        // The outcome is data the strip's walkers fill in. Its one method
        // records a refusal on it; anything beyond that set -- fields,
        // properties, constructors, events, nested types included -- is new
        // behaviour shipping outside the gate, so every member is pinned.
        var outcomeMembers = outcomeClass.Members
            .Select(m => m switch
            {
                MethodDeclarationSyntax method => "method " + method.Identifier.ValueText,
                FieldDeclarationSyntax field => "field " + string.Join(", ", field.Declaration.Variables.Select(v => v.Identifier.ValueText)),
                PropertyDeclarationSyntax property => "property " + property.Identifier.ValueText,
                ConstructorDeclarationSyntax _ => "constructor",
                EventDeclarationSyntax ev => "event " + ev.Identifier.ValueText,
                TypeDeclarationSyntax type => "type " + type.Identifier.ValueText,
                _ => m.Kind().ToString(),
            })
            .ToList();
        Assert.Equal(
            new[]
            {
                "field Ok", "field Error", "field Landed", "field Pinned",
                "field Armed", "field Group", "field CommitMs", "field ReleaseMs",
                "field Order", "method Fail",
            },
            outcomeMembers);
    }

    /// <summary>
    /// Every conditional-compilation directive in the source, in order, as
    /// written. The parsed tree is discarded: only the trivia is read.
    /// </summary>
    private static List<string> ConditionalDirectives(string text)
        => Microsoft.CodeAnalysis.CSharp.CSharpSyntaxTree.ParseText(text).GetRoot()
            .DescendantTrivia()
            .Where(t => t.IsKind(SyntaxKind.IfDirectiveTrivia)
                        || t.IsKind(SyntaxKind.EndIfDirectiveTrivia)
                        || t.IsKind(SyntaxKind.ElseDirectiveTrivia)
                        || t.IsKind(SyntaxKind.ElifDirectiveTrivia))
            .Select(t => t.ToString().Trim())
            .ToList();

    private sealed record ModuleRegisterSite(
        ShellSource Source, MethodDeclarationSyntax Method, string TypeName);

    private sealed record RegistryRegistration(
        string Name, bool Observer, string File, int Line);

    /// <summary>The seam sources under Testing/, sorted by dotted name.</summary>
    private static List<ShellSource> SeamSources() =>
        ShellSource.AllFiles()
            .Where(file => file.Name.StartsWith("Testing.", StringComparison.Ordinal))
            .OrderBy(file => file.Name, StringComparer.Ordinal)
            .ToList();

    private static int LineOf(SyntaxNode node) =>
        node.GetLocation().GetLineSpan().StartLinePosition.Line + 1;

    private static IEnumerable<InvocationExpressionSyntax> RegisterInvocations(ShellSource file) =>
        file.Root.DescendantNodes().OfType<InvocationExpressionSyntax>()
            .Where(call => call.Expression switch
            {
                MemberAccessExpressionSyntax member => member.Name.Identifier.ValueText == "Register",
                IdentifierNameSyntax identifier => identifier.Identifier.ValueText == "Register",
                _ => false,
            });

    private static List<InvocationExpressionSyntax> RegisterCallsUnder(SyntaxNode scope) =>
        scope.DescendantNodes().OfType<InvocationExpressionSyntax>()
            .Where(call => call.Expression is MemberAccessExpressionSyntax member
                           && member.Name.Identifier.ValueText == "Register")
            .ToList();

    /// <summary>
    /// The static Register methods of the seam's op modules: each is the
    /// module entry point taking a TestSeamOpRegistry first.
    /// </summary>
    private static List<ModuleRegisterSite> ModuleRegisterSites()
    {
        var sites = new List<ModuleRegisterSite>();
        foreach (var file in SeamSources())
        {
            foreach (var method in file.Root.DescendantNodes().OfType<MethodDeclarationSyntax>())
            {
                if (method.Identifier.ValueText != "Register"
                    || !method.Modifiers.Any(modifier => modifier.IsKind(SyntaxKind.StaticKeyword))
                    || method.ParameterList.Parameters.Count == 0
                    || method.ParameterList.Parameters[0].Type?.ToString() != "TestSeamOpRegistry")
                {
                    continue;
                }
                var owner = method.Ancestors().OfType<TypeDeclarationSyntax>().FirstOrDefault();
                Assert.True(
                    owner is not null,
                    $"{file.Name}:{LineOf(method)}: a module Register method must sit inside a type");
                sites.Add(new ModuleRegisterSite(file, method, owner!.Identifier.ValueText));
            }
        }
        // Load-bearing: an empty discovery would make every wiring claim
        // vacuously true.
        Assert.True(
            sites.Count >= 5,
            $"expected at least the five seam module Register methods, found {sites.Count}");
        Assert.Equal(
            sites.Count,
            sites.Select(site => site.TypeName).Distinct(StringComparer.Ordinal).Count());
        return sites;
    }

    /// <summary>
    /// Parse every reachable registration call. Reachable means the host's
    /// own registry.Register calls inside CreateRegistry, plus the calls
    /// inside each module Register method that CreateRegistry actually
    /// invokes (once per invocation, so a duplicate module call shows up as
    /// duplicate ops). Any registration spelled with a non-literal op name,
    /// an unqualified call, a foreign receiver, or outside those sites fails
    /// loudly here with its file and line. Observer flags are checked
    /// against PinnedObserverOps as they are read.
    /// </summary>
    private static List<RegistryRegistration> RegistryRegistrations()
    {
        var sources = SeamSources();
        var host = sources.Single(source => source.Name == "Testing.TestSeam.cs");
        var createRegistry = host.Method("CreateRegistry");
        var modules = ModuleRegisterSites();
        var moduleByType = modules.ToDictionary(site => site.TypeName, StringComparer.Ordinal);

        var pinnedObservers = PinnedObserverOps
            .OrderBy(op => op, StringComparer.Ordinal)
            .ToArray();
        var isObserverLiterals = host.Method("IsObserver")
            .DescendantNodes().OfType<LiteralExpressionSyntax>()
            .Where(literal => literal.IsKind(SyntaxKind.StringLiteralExpression))
            .Select(literal => literal.Token.ValueText)
            .OrderBy(op => op, StringComparer.Ordinal)
            .ToArray();
        Assert.Equal(pinnedObservers, isObserverLiterals);

        var legacyCalls = new List<InvocationExpressionSyntax>();
        var moduleCalls = new List<(ModuleRegisterSite Site, InvocationExpressionSyntax Call)>();
        var setupCallsByType = moduleByType.Keys.ToDictionary(
            key => key, _ => new List<InvocationExpressionSyntax>(), StringComparer.Ordinal);

        foreach (var file in sources)
        {
            foreach (var call in RegisterInvocations(file))
            {
                if (call.Expression is IdentifierNameSyntax)
                {
                    Assert.Fail(
                        $"{file.Name}:{LineOf(call)}: unqualified Register call; "
                        + "op registration must be registry.Register with a string literal");
                }
                var member = (MemberAccessExpressionSyntax)call.Expression;
                if (member.Expression is not IdentifierNameSyntax receiver)
                {
                    Assert.Fail(
                        $"{file.Name}:{LineOf(call)}: unrecognized Register receiver "
                        + $"'{member.Expression}'; the oracle only follows registry.Register "
                        + "and module Register calls from CreateRegistry");
                    continue;
                }
                var receiverName = receiver.Identifier.ValueText;
                if (receiverName == "registry")
                {
                    if (file.Name == host.Name
                        && call.SpanStart >= createRegistry.SpanStart
                        && call.Span.End <= createRegistry.Span.End)
                    {
                        legacyCalls.Add(call);
                        continue;
                    }
                    var moduleSite = modules.FirstOrDefault(site =>
                        site.Source.Name == file.Name
                        && call.SpanStart >= site.Method.SpanStart
                        && call.Span.End <= site.Method.Span.End);
                    if (moduleSite is not null)
                    {
                        moduleCalls.Add((moduleSite, call));
                        continue;
                    }
                    Assert.Fail(
                        $"{file.Name}:{LineOf(call)}: registry.Register call outside "
                        + "CreateRegistry and the module Register methods");
                }
                if (moduleByType.ContainsKey(receiverName))
                {
                    if (file.Name != host.Name
                        || call.SpanStart < createRegistry.SpanStart
                        || call.Span.End > createRegistry.Span.End)
                    {
                        Assert.Fail(
                            $"{file.Name}:{LineOf(call)}: {receiverName}.Register "
                            + "is called outside CreateRegistry");
                    }
                    setupCallsByType[receiverName].Add(call);
                    continue;
                }
                Assert.Fail(
                    $"{file.Name}:{LineOf(call)}: unrecognized Register receiver "
                    + $"'{receiverName}'; the seam registry only accepts registry.Register "
                    + "or a module Register invoked from CreateRegistry");
            }
        }

        var registrations = new List<RegistryRegistration>();
        foreach (var call in legacyCalls)
        {
            registrations.Add(ParseRegistration(host, call, legacyHost: true, pinnedObservers));
        }
        foreach (var site in modules)
        {
            var invocationCount = setupCallsByType[site.TypeName].Count;
            if (invocationCount == 0) continue; // EveryPreChangeOp reports its ops missing.
            var calls = moduleCalls
                .Where(entry => entry.Site.TypeName == site.TypeName)
                .Select(entry => entry.Call)
                .ToList();
            for (var count = 0; count < invocationCount; count++)
            {
                foreach (var call in calls)
                {
                    registrations.Add(ParseRegistration(
                        site.Source, call, legacyHost: false, pinnedObservers));
                }
            }
        }
        return registrations;
    }

    private static RegistryRegistration ParseRegistration(
        ShellSource file,
        InvocationExpressionSyntax call,
        bool legacyHost,
        string[] pinnedObservers)
    {
        var args = call.ArgumentList.Arguments;
        if (args.Count < 2)
        {
            Assert.Fail(
                $"{file.Name}:{LineOf(call)}: Register call needs a name and an observer argument");
            return new RegistryRegistration("", false, file.Name, LineOf(call));
        }
        var nameLiteral = args[0].Expression as LiteralExpressionSyntax;
        if (nameLiteral is null || !nameLiteral.IsKind(SyntaxKind.StringLiteralExpression))
        {
            Assert.Fail(
                $"{file.Name}:{LineOf(call)}: Register op name must be a string literal, "
                + $"found '{args[0].Expression}'");
            return new RegistryRegistration("", false, file.Name, LineOf(call));
        }
        var name = nameLiteral.Token.ValueText;
        var expectedObserver = pinnedObservers.Contains(name, StringComparer.Ordinal);
        bool actualObserver;
        if (legacyHost)
        {
            if (args[1].Expression is not InvocationExpressionSyntax observerCall
                || observerCall.CalleeText() != "IsObserver"
                || observerCall.ArgumentList.Arguments.Count != 1
                || observerCall.ArgumentList.Arguments[0].Expression
                    is not LiteralExpressionSyntax observerLiteral
                || !observerLiteral.IsKind(SyntaxKind.StringLiteralExpression)
                || observerLiteral.Token.ValueText != name)
            {
                Assert.Fail(
                    $"{file.Name}:{LineOf(call)}: legacy registration of '{name}' "
                    + $"must pass IsObserver(\"{name}\")");
                return new RegistryRegistration(name, false, file.Name, LineOf(call));
            }
            actualObserver = expectedObserver;
        }
        else if (args[1].Expression is LiteralExpressionSyntax boolean
                 && (boolean.IsKind(SyntaxKind.TrueLiteralExpression)
                     || boolean.IsKind(SyntaxKind.FalseLiteralExpression)))
        {
            actualObserver = boolean.IsKind(SyntaxKind.TrueLiteralExpression);
        }
        else
        {
            Assert.Fail(
                $"{file.Name}:{LineOf(call)}: module registration of '{name}' must pass "
                + $"a literal true/false observer flag, found '{args[1].Expression}'");
            return new RegistryRegistration(name, false, file.Name, LineOf(call));
        }
        Assert.True(
            actualObserver == expectedObserver,
            $"{file.Name}:{LineOf(call)}: op '{name}' is registered observer={actualObserver}, "
            + $"pinned {expectedObserver}");
        return new RegistryRegistration(name, actualObserver, file.Name, LineOf(call));
    }
}
#endif

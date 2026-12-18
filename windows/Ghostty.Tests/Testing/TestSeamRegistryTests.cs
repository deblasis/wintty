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
    /// around a live MainWindow and cannot be constructed here. A literal
    /// first argument is the only spelling this accepts, so an op registered
    /// through a variable or a loop is a failure to be fixed, not a blind
    /// spot to be tolerated.
    /// </summary>
    [Fact]
    public void EveryPreChangeOp_IsRegisteredExactlyOnce()
    {
        var registrations = RegisteredOpNames();
        var actual = registrations
            .GroupBy(name => name, StringComparer.Ordinal)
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
    /// pinned by ThePaletteSettleWait_IsSeamOnly: WaitForLowPriorityAsync,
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
        // The file is `namespace Ghostty.Testing;`, so its types sit one
        // level down. Match on the base type so the block form and the
        // file-scoped form are both descended into.
        var types = shipping.Members
            .OfType<Microsoft.CodeAnalysis.CSharp.Syntax.BaseNamespaceDeclarationSyntax>()
            .SelectMany(ns => ns.Members)
            .OfType<Microsoft.CodeAnalysis.CSharp.Syntax.TypeDeclarationSyntax>()
            .ToList();
        var seamClass = Assert.Single(
            types, t => t.Identifier.ValueText == "TestSeam");
        var outcomeClass = Assert.Single(
            types, t => t.Identifier.ValueText == "TestSeamDragOutcome");

        var shippedMembers = seamClass.Members
            .Select(m => m switch
            {
                Microsoft.CodeAnalysis.CSharp.Syntax.MethodDeclarationSyntax method => "method " + method.Identifier.ValueText,
                Microsoft.CodeAnalysis.CSharp.Syntax.FieldDeclarationSyntax field => "field",
                _ => m.Kind().ToString(),
            })
            .ToList();
        Assert.Equal(new[] { "method WaitForLowPriorityAsync" }, shippedMembers);

        // The outcome is data the strip's walkers fill in. Its one method
        // records a refusal on it; anything beyond that set is new behaviour
        // shipping outside the gate, so the set is pinned exactly.
        Assert.Equal(
            new[] { "Fail" },
            outcomeClass.Members
                .OfType<Microsoft.CodeAnalysis.CSharp.Syntax.MethodDeclarationSyntax>()
                .Select(m => m.Identifier.ValueText).ToArray());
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

    /// <summary>
    /// Every op name passed as a string literal to a Register call, across
    /// every seam source under Testing/.
    /// </summary>
    private static List<string> RegisteredOpNames()
    {
        var registrations = new List<string>();
        foreach (var file in ShellSource.AllFiles()
                     .Where(f => f.Name.StartsWith("Testing.", StringComparison.Ordinal)))
        {
            foreach (var call in file.Root.DescendantNodes().OfType<InvocationExpressionSyntax>())
            {
                if (call.Expression is not MemberAccessExpressionSyntax member
                    || member.Name.Identifier.ValueText != "Register")
                {
                    continue;
                }
                if (call.ArgumentList.Arguments.Count == 0
                    || call.ArgumentList.Arguments[0].Expression
                        is not LiteralExpressionSyntax literal
                    || !literal.IsKind(SyntaxKind.StringLiteralExpression))
                {
                    continue;
                }
                registrations.Add(literal.Token.ValueText);
            }
        }
        return registrations;
    }
}
#endif

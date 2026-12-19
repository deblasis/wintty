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
    /// Every op's direct argument reads, pinned as written at the call site:
    /// each name in first-read order, with its default, or bare when the
    /// reader has none. An op's row is what its own handler reads; what a
    /// shared reader reads for it is the reader's row.
    /// A reader that appears twice for one op (screen-text reads leaf for the
    /// lookup and again for the answer) is one entry. high-contrast reads its
    /// four colour names through a literal array; the array's names are pinned
    /// here and the test resolves them from that array. Three helpers read
    /// arguments on behalf of the ops that call them, LeafTerminal (tab, leaf)
    /// and DriveConsumedCloseAsync (key, index) in the host and LiveSurface
    /// (index) in the surface module; each is pinned once under its own name,
    /// and the test fails any op whose handler hands the raw arguments to a
    /// method that reads them and is not one of those.
    /// </summary>
    private static readonly (string Op, string[] Arguments)[] PinnedOpArguments =
    {
        ("LeafTerminal", new string[] { "tab=manager.IndexOf(manager.ActiveTab)", "leaf=-1" }),
        ("DriveConsumedCloseAsync", new string[] { "key", "index=-1" }),
        ("LiveSurface", new string[] { "index=-1" }),

        ("chord", new string[] { "key=-1", "ctrl=false", "shift=false", "alt=false", "win=false" }),
        ("clipboard-answer", new string[] { "index=manager.IndexOf(manager.ActiveTab)", "leaf=-1" }),
        ("clipboard-grants", new string[] {  }),
        ("close", new string[] { "index=-1" }),
        ("collapse", new string[] { "index=-1", "collapsed=true", "via" }),
        ("config-state", new string[] {  }),
        ("consumed-close-arms", new string[] {  }),
        ("consumed-close-drive", new string[] { "surface", "held" }),
        ("cycle", new string[] { "forward=true" }),
        ("drag", new string[] { "from=-1", "to=-1" }),
        ("drag-header", new string[] { "from=-1", "group" }),
        ("drag-join", new string[] { "from=-1", "to=-1", "hold=true" }),
        ("drag-paced", new string[] { "from=-1", "to=-1", "tickMs=45" }),
        ("drag-zone", new string[] { "from=-1", "release" }),
        ("element-rects", new string[] {  }),
        ("focus", new string[] { "target" }),
        ("focus-pane", new string[] { "index=-1" }),
        ("get-state", new string[] {  }),
        ("get-theme", new string[] {  }),
        ("group", new string[] { "indices" }),
        ("header-rect", new string[] { "index=-1", "part" }),
        ("high-contrast", new string[] { "off=false", "background", "foreground", "selectionBackground", "selectionForeground" }),
        ("host-key", new string[] { "vk=-1", "shift=false", "ctrl=false", "alt=false", "win=false", "action", "extended=false", "unshifted=0", "char" }),
        ("ime-cancel", new string[] {  }),
        ("ime-changed", new string[] {  }),
        ("ime-char", new string[] { "char" }),
        ("ime-commit", new string[] {  }),
        ("ime-ended", new string[] {  }),
        ("ime-key", new string[] { "key" }),
        ("ime-set-text", new string[] { "text" }),
        ("ime-settle-fallback", new string[] { "ms=1000" }),
        ("ime-settle-final-grace", new string[] { "ms=50" }),
        ("ime-settle-interval", new string[] { "ms=20" }),
        ("ime-started", new string[] { "start=0" }),
        ("ime-state", new string[] {  }),
        ("ime-trace", new string[] {  }),
        ("ime-trace-clear", new string[] {  }),
        ("layout-frame", new string[] {  }),
        ("menu", new string[] { "target", "index=-1" }),
        ("mouse", new string[] { "index=manager.IndexOf(manager.ActiveTab)", "shift=false", "ctrl=false", "alt=false", "x=-1", "y=-1", "action", "button=1" }),
        ("mouse-pos", new string[] { "index=manager.IndexOf(manager.ActiveTab)", "shift=false", "ctrl=false", "alt=false", "x=-1", "y=-1", "action", "button=1" }),
        ("notices", new string[] {  }),
        ("notification-control", new string[] { "title", "body", "surfaceKey" }),
        ("notification-info", new string[] {  }),
        ("notification-log", new string[] { "afterId=0" }),
        ("open-profile", new string[] { "id" }),
        ("overview-key", new string[] { "key" }),
        ("palette-key", new string[] { "key", "repeat=1", "intervalMs=0" }),
        ("palette-open", new string[] {  }),
        ("palette-type", new string[] { "text", "perCharMs=0", "thenKey", "settle=true" }),
        ("pin", new string[] { "index=-1", "via" }),
        ("probe", new string[] {  }),
        ("profiles", new string[] {  }),
        ("reload-config", new string[] {  }),
        ("screen-history", new string[] { "index=manager.IndexOf(manager.ActiveTab)", "leaf=-1" }),
        ("screen-scroll", new string[] { "index=-1", "leaf=-1", "row=-1" }),
        ("screen-text", new string[] { "index=-1", "leaf=-1" }),
        ("scroll", new string[] { "notches=0", "index=manager.IndexOf(manager.ActiveTab)" }),
        ("search-key", new string[] { "key", "shift=false" }),
        ("seed-tabs", new string[] { "count=-1", "titles", "profile" }),
        ("select", new string[] { "index=-1" }),
        ("selected-paint", new string[] {  }),
        ("send-text", new string[] { "text", "index=manager.IndexOf(manager.ActiveTab)" }),
        ("split", new string[] { "orientation", "leaf=-1" }),
        ("surface-colors", new string[] { "index=-1" }),
        ("surface-dormant", new string[] { "mode" }),
        ("surface-fault", new string[] {  }),
        ("surface-focus", new string[] { "focused=false" }),
        ("surface-mem", new string[] {  }),
        ("surface-refresh", new string[] {  }),
        ("surface-size", new string[] { "index=-1" }),
        ("surface-state", new string[] { "index=-1", "leaf=-1" }),
        ("switcher-cells", new string[] {  }),
        ("system-color-scheme", new string[] { "dark=true" }),
        ("tab-color", new string[] { "index=-1", "color" }),
        ("tab-idle", new string[] { "index=-1", "idle=true" }),
        ("tab-labels", new string[] {  }),
        ("tab-status", new string[] {  }),
        ("terminal-character", new string[] { "char" }),
        ("terminal-key", new string[] { "vk=-1", "shift=false", "ctrl=false", "alt=false", "win=false", "action", "extended=false", "unshifted=0", "char" }),
        ("terminal-retire", new string[] {  }),
        ("toggle-layout", new string[] { "await=true" }),
        ("toggle-sidebar", new string[] {  }),
        ("ui-liveness", new string[] {  }),
        ("unpin", new string[] { "index=-1", "via" }),
        ("vstrip-resolve", new string[] { "appLight=false" }),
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
            .GroupBy(registration => OwnerOf(registration.Source.Name), StringComparer.Ordinal)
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
    /// Every op reads exactly the arguments PinnedOpArguments names, in that
    /// order, with that default as written. The wire surface of an op is its
    /// names and defaults: a driver that omits an argument gets the default,
    /// so a changed default or a renamed argument is a silent change of what
    /// an existing harness does. Read from each handler the way both sides of
    /// the move spell it, ArgX(args, name, default) on the legacy switch and
    /// request.X(name, default) in a module.
    ///
    /// Fail closed. A reader whose name is not a literal is resolved only
    /// through a literal array the handler declares (high-contrast's colour
    /// names); any other shape, a handler that hands the raw arguments to a
    /// method other than the two pinned shared readers, a pinned op with no
    /// registration and a registration with no row are all failures that
    /// name the op, never an empty pass.
    /// </summary>
    [Fact]
    public void EveryOp_ReadsExactlyItsPinnedArguments_InOrder()
    {
        var pinned = PinnedOpArguments.ToDictionary(
            row => row.Op, row => row.Arguments, StringComparer.Ordinal);
        Assert.Equal(
            PreChangeOps.OrderBy(op => op, StringComparer.Ordinal).ToArray(),
            pinned.Keys.Where(op => !SharedReaders.Contains(op, StringComparer.Ordinal))
                .OrderBy(op => op, StringComparer.Ordinal).ToArray());

        var registrations = RegistryRegistrations();
        Assert.Equal(PreChangeOps.Length, registrations.Select(r => r.Name).Distinct(StringComparer.Ordinal).Count());
        foreach (var registration in registrations)
        {
            Assert.True(
                pinned.TryGetValue(registration.Name, out var expected),
                $"{registration.Source.Name}:{registration.Line}: op '{registration.Name}' has no pinned row");
            var where = $"{registration.Source.Name}:{registration.Line}: op '{registration.Name}'";
            var actual = ArgumentReads(registration.Handler, registration.Name, where);
            Assert.True(
                actual.SequenceEqual(expected, StringComparer.Ordinal),
                $"{where} reads [{string.Join(", ", actual)}], "
                + $"pinned [{string.Join(", ", expected)}]");
            // Every method this handler hands the raw arguments to that
            // reads any itself is a shared reader, and must be one of the
            // pinned readers; its own reads are checked below. A callee that
            // merely receives the request (the IME Gate, the surface
            // WaitAndAnswer) reads nothing and is not one.
            foreach (var reader in SharedReadersCalled(registration))
            {
                Assert.True(
                    SharedReaders.Contains(reader, StringComparer.Ordinal),
                    $"{registration.Source.Name}:{registration.Line}: op '{registration.Name}' hands the raw "
                    + $"arguments to '{reader}', which reads them and is not a pinned shared reader; "
                    + "pin that reader's arguments or read them in the handler");
            }
        }

        foreach (var reader in SharedReaders)
        {
            var actual = ArgumentReads(ReaderDeclaration(reader), reader, reader);
            Assert.True(
                actual.SequenceEqual(pinned[reader], StringComparer.Ordinal),
                $"'{reader}' reads [{string.Join(", ", actual)}], "
                + $"pinned [{string.Join(", ", pinned[reader])}]");
        }
    }

    /// <summary>
    /// The methods that read arguments on behalf of the ops calling them:
    /// LeafTerminal (tab, leaf) and DriveConsumedCloseAsync (key, index) in
    /// the host, LiveSurface (index) in the surface module. Each is pinned
    /// once in PinnedOpArguments under its own name.
    /// </summary>
    private static readonly string[] SharedReaders =
        { "LeafTerminal", "DriveConsumedCloseAsync", "LiveSurface" };

    /// <summary>
    /// The one method with this name declared anywhere under Testing/. A
    /// shared reader is found by name, so which file it lives in is not
    /// part of the claim; that it is one method is.
    /// </summary>
    private static MethodDeclarationSyntax ReaderDeclaration(string name)
    {
        var declarations = SeamSources()
            .SelectMany(source => source.Root.DescendantNodes().OfType<MethodDeclarationSyntax>()
                .Select(method => (source.Name, method)))
            .Where(entry => entry.method.Identifier.ValueText == name)
            .ToList();
        Assert.True(
            declarations.Count == 1,
            $"shared reader '{name}' is declared {declarations.Count} times under Testing/, expected once: "
            + string.Join(", ", declarations.Select(entry => entry.Name)));
        return declarations[0].method;
    }

    private static readonly string[] ReaderNames = { "String", "Strings", "Int", "Ints", "Bool" };

    /// <summary>
    /// The argument reads in <paramref name="handler"/>: each name at its
    /// first read, in first-read order, spelled <c>name=default</c> or bare
    /// <c>name</c> when the reader has no default. A non-literal name is
    /// resolved through a literal array indexed by the loop variable;
    /// anything else fails by <paramref name="where"/>.
    /// </summary>
    private static List<string> ArgumentReads(SyntaxNode handler, string op, string where)
    {
        var reads = new List<(int At, string Spelling)>();
        foreach (var call in handler.DescendantNodes().OfType<InvocationExpressionSyntax>())
        {
            if (!IsReader(call.CalleeText()))
            {
                continue;
            }
            var arguments = call.ArgumentList.Arguments;
            var onLegacy = call.CalleeText().StartsWith("Arg", StringComparison.Ordinal);
            if (onLegacy && (arguments.Count < 2 || arguments[0].ToString() != "args"))
            {
                Assert.Fail($"{where}: '{call.CalleeText()}' does not read the request's args");
            }
            var nameIndex = onLegacy ? 1 : 0;
            var nameNode = arguments[nameIndex].Expression;
            var defaultExpression = arguments.Count > nameIndex + 1
                ? arguments[nameIndex + 1].Expression
                : null;

            // The spelling is the table's: a bare name, or name=default as
            // written at the call site.
            if (nameNode is not LiteralExpressionSyntax nameLiteral
                || !nameLiteral.IsKind(SyntaxKind.StringLiteralExpression))
            {
                // request.String(names[i]): the names are a literal array the
                // handler declares, read in order. Both spellings are read, a
                // collection expression (["a", "b"]) and an implicit array
                // (new[] { "a", "b" }); the initializer must be one of them
                // and every element a string literal, or this fails by op.
                var match = System.Text.RegularExpressions.Regex.Match(nameNode.ToString(), @"^(\w+)\[\w+\]$");
                Assert.True(
                    match.Success,
                    $"{where}: reads an argument through '{nameNode}', which is neither a "
                    + "literal name nor a literal array indexed by a loop variable; pin it by name");
                var initializers = handler.DescendantNodes().OfType<VariableDeclaratorSyntax>()
                    .Where(v => v.Identifier.ValueText == match.Groups[1].Value)
                    .Select(v => v.Initializer?.Value)
                    .Where(value => value is not null)
                    .ToList();
                Assert.True(
                    initializers.Count == 1,
                    $"{where}: '{match.Groups[1].Value}' is declared {initializers.Count} times; "
                    + "the array a reader is indexed by must be one declared literal array");
                var elements = initializers[0] switch
                {
                    CollectionExpressionSyntax collection => collection.Elements
                        .OfType<ExpressionElementSyntax>()
                        .Select(element => element.Expression)
                        .ToList(),
                    ImplicitArrayCreationExpressionSyntax implicitArray => implicitArray.Initializer.Expressions.ToList(),
                    _ => new List<ExpressionSyntax>(),
                };
                Assert.True(
                    elements.Count > 0
                    && elements.All(element => element is LiteralExpressionSyntax literal
                        && literal.IsKind(SyntaxKind.StringLiteralExpression)),
                    $"{where}: '{match.Groups[1].Value}' is not a non-empty array of string literals");
                var declared = elements.Select(element => ((LiteralExpressionSyntax)element).Token.ValueText).ToList();
                reads.AddRange(declared.Select((name, index) => (call.SpanStart + index, name)));
                continue;
            }
            var name = nameLiteral.Token.ValueText;
            reads.Add((call.SpanStart, defaultExpression is null ? name : $"{name}={defaultExpression}"));
        }

        var seen = new HashSet<string>(StringComparer.Ordinal);
        var result = new List<string>();
        foreach (var (_, spelling) in reads.OrderBy(read => read.At))
        {
            var name = spelling.Split('=')[0];
            if (seen.Add(name))
            {
                result.Add(spelling);
            }
        }
        return result;
    }

    /// <summary>
    /// The names of the methods that <paramref name="registration"/>'s
    /// handler hands the raw arguments (<c>args</c>, <c>request</c> or
    /// <c>request.Args</c>) to and that read an argument themselves.
    /// Resolved to the method's declaration in the same file, or to the
    /// host's when the callee is a TestSeam member, so a callee that only
    /// forwards the request is not mistaken for a reader. A callee that
    /// cannot be resolved fails by op: an unknown reader is the one shape
    /// this test exists to refuse.
    /// </summary>
    private static List<string> SharedReadersCalled(RegistryRegistration registration)
    {
        var readers = new List<string>();
        foreach (var call in registration.Handler.DescendantNodes().OfType<InvocationExpressionSyntax>()
                     .Where(call => call.ArgumentList.Arguments.Any(argument =>
                         argument.Expression.ToString() is "args" or "request" or "request.Args"))
                     .Where(call => !IsReader(call.CalleeText())))
        {
            var callee = call.CalleeText();
            var name = callee.Split('.')[^1];
            var declarations = SeamSources()
                .SelectMany(source => source.Root.DescendantNodes().OfType<MethodDeclarationSyntax>()
                    .Where(method => method.Identifier.ValueText == name)
                    .Select(method => (source.Name, method)))
                .ToList();
            // The reader is declared in the op's own file or, for a
            // TestSeam member, in the host; a name shared by both is a
            // shape to look at, never a silent pick.
            var inOwnFile = declarations.Where(entry => entry.Name == registration.Source.Name).ToList();
            var declared = inOwnFile.Count == 1 ? inOwnFile[0]
                : declarations.Count == 1 ? declarations[0]
                : default;
            Assert.True(
                declared != default,
                $"{registration.Source.Name}:{registration.Line}: op '{registration.Name}' hands the raw arguments "
                + $"to '{callee}', which resolves to {declarations.Count} methods under Testing/ "
                + $"({inOwnFile.Count} in its own file); a shared reader must be one declared method");
            if (ArgumentReads(declared.method, registration.Name, $"{registration.Source.Name}:{registration.Line}: {callee}").Count > 0)
            {
                readers.Add(name);
            }
        }
        return readers;
    }

    private static bool IsReader(string callee) =>
        (callee.Length > 3 && callee.StartsWith("Arg", StringComparison.Ordinal)
         && ReaderNames.Contains(callee[3..], StringComparer.Ordinal))
        || (callee.StartsWith("request.", StringComparison.Ordinal)
            && ReaderNames.Contains(callee["request.".Length..], StringComparer.Ordinal));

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
        string Name, bool Observer, ShellSource Source, int Line, SyntaxNode Handler);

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
            return new RegistryRegistration("", false, file, LineOf(call), null!);
        }
        var nameLiteral = args[0].Expression as LiteralExpressionSyntax;
        if (nameLiteral is null || !nameLiteral.IsKind(SyntaxKind.StringLiteralExpression))
        {
            Assert.Fail(
                $"{file.Name}:{LineOf(call)}: Register op name must be a string literal, "
                + $"found '{args[0].Expression}'");
            return new RegistryRegistration("", false, file, LineOf(call), null!);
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
                return new RegistryRegistration(name, false, file, LineOf(call), null!);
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
            return new RegistryRegistration(name, false, file, LineOf(call), null!);
        }
        Assert.True(
            actualObserver == expectedObserver,
            $"{file.Name}:{LineOf(call)}: op '{name}' is registered observer={actualObserver}, "
            + $"pinned {expectedObserver}");
        return new RegistryRegistration(
            name, actualObserver, file, LineOf(call), HandlerOf(file, call, args[2].Expression, legacyHost, name));
    }

    /// <summary>
    /// The syntax node whose body is the op's handler: the legacy switch's
    /// case for that op, or the module method the registered delegate names
    /// (a method group such as <c>handlers.Key</c>, or a lambda whose body
    /// calls one). An unresolvable shape fails loudly rather than yielding a
    /// node with no reads, which would read as an op that takes no arguments.
    /// </summary>
    private static SyntaxNode HandlerOf(
        ShellSource file, InvocationExpressionSyntax call, ExpressionSyntax handler,
        bool legacyHost, string op)
    {
        var where = $"{file.Name}:{LineOf(call)}: op '{op}'";
        if (legacyHost)
        {
            if (handler is not IdentifierNameSyntax legacy || legacy.Identifier.ValueText != "legacy")
            {
                Assert.Fail($"{where} is registered with '{handler}', expected the legacy dispatcher");
            }
            var sections = file.Method("ExecuteOnUiThreadAsync").DescendantNodes().OfType<SwitchSectionSyntax>()
                .Where(section => section.Labels.OfType<CaseSwitchLabelSyntax>()
                    .Any(label => label.Value.ToString() == $"\"{op}\""))
                .ToList();
            Assert.True(sections.Count == 1, $"{where}: expected one case \"{op}\" in ExecuteOnUiThreadAsync, found {sections.Count}");
            return sections[0];
        }
        if (handler is SimpleLambdaExpressionSyntax lambda)
        {
            // request => Task.FromResult(X(request)) / request => X(window, request):
            // the reads live in X, so follow the one method of this file it
            // names. Only a bare callee counts: Task.FromResult is the
            // wrapper, not the handler.
            var methods = file.Root.DescendantNodes().OfType<MethodDeclarationSyntax>().ToList();
            var callee = lambda.DescendantNodes().OfType<InvocationExpressionSyntax>()
                .Select(invocation => invocation.CalleeText())
                .FirstOrDefault(name => methods.Any(method => method.Identifier.ValueText == name));
            Assert.True(callee is not null, $"{where}: lambda handler calls no method of {file.Name}");
            return methods.Single(method => method.Identifier.ValueText == callee);
        }
        var methodName = handler switch
        {
            IdentifierNameSyntax identifier => identifier.Identifier.ValueText,
            MemberAccessExpressionSyntax member => member.Name.Identifier.ValueText,
            _ => null,
        };
        Assert.True(
            methodName is not null,
            $"{where}: handler '{handler}' is neither a method group nor a lambda; pin its shape");
        return file.Method(methodName);
    }
}
#endif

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
        "palette-pin",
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
        "window-opacity",
    };

    /// <summary>
    /// Every argument read of every op and shared reader, regenerated from
    /// the tree and never edited by hand: one entry per read occurrence in
    /// source order, spelled name:Kind=default, or name:Kind when the
    /// reader has no default. Kind is the reader (String, Strings, Int,
    /// Ints, Bool) or a direct member read (TryGetProperty, GetProperty).
    /// A repeated read is its own entry, so a second read of one argument
    /// with another default is a mismatch, and the kind is part of the
    /// entry, so a reader swapped for another is a mismatch too.
    /// </summary>
    private static readonly (string Op, string[] Arguments)[] PinnedOpArguments =
    {
        ("LeafTerminal", new string[] { "tab:Int=manager.IndexOf(manager.ActiveTab)", "leaf:Int=-1" }),
        ("DriveConsumedCloseAsync", new string[] { "key:String", "index:Int=-1", "index:Int=-1" }),
        ("LiveSurface", new string[] { "index:Int=-1" }),
        ("RunTerminal", new string[] {  }),  // reads no argument directly; hands the arguments to a pinned reader
        ("TraceJson", new string[] {  }),  // reads no argument directly; hands the arguments to a pinned reader

        ("chord", new string[] { "key:Int=-1", "ctrl:Bool=false", "shift:Bool=false", "alt:Bool=false", "win:Bool=false" }),
        ("clipboard-answer", new string[] { "index:Int=manager.IndexOf(manager.ActiveTab)", "leaf:Int=-1" }),
        ("clipboard-grants", new string[] {  }),  // reads no argument
        ("close", new string[] { "index:Int=-1" }),
        ("collapse", new string[] { "index:Int=-1", "collapsed:Bool=true", "via:String" }),
        ("config-state", new string[] {  }),  // reads no argument
        ("consumed-close-arms", new string[] {  }),  // reads no argument
        ("consumed-close-drive", new string[] { "surface:String", "held:String" }),
        ("cycle", new string[] { "forward:Bool=true" }),
        ("drag", new string[] { "from:Int=-1", "to:Int=-1" }),
        ("drag-header", new string[] { "from:Int=-1", "group:String" }),
        ("drag-join", new string[] { "from:Int=-1", "to:Int=-1", "hold:Bool=true" }),
        ("drag-paced", new string[] { "from:Int=-1", "to:Int=-1", "tickMs:Int=45" }),
        ("drag-zone", new string[] { "from:Int=-1", "release:String" }),
        ("element-rects", new string[] {  }),  // reads no argument
        ("focus", new string[] { "target:String" }),
        ("focus-pane", new string[] { "index:Int=-1" }),
        ("get-state", new string[] {  }),  // reads no argument
        ("get-theme", new string[] {  }),  // reads no argument
        ("group", new string[] { "indices:Ints" }),
        ("header-rect", new string[] { "index:Int=-1", "part:String" }),
        ("high-contrast", new string[] { "off:Bool=false", "background:String", "foreground:String", "selectionBackground:String", "selectionForeground:String" }),
        ("host-key", new string[] { "vk:Int=-1", "shift:Bool=false", "ctrl:Bool=false", "alt:Bool=false", "win:Bool=false", "action:String", "extended:Bool=false", "unshifted:Int=0", "char:String" }),
        ("ime-cancel", new string[] {  }),  // reads no argument
        ("ime-changed", new string[] {  }),  // reads no argument
        ("ime-char", new string[] { "char:String" }),
        ("ime-commit", new string[] {  }),  // reads no argument
        ("ime-ended", new string[] {  }),  // reads no argument
        ("ime-key", new string[] { "key:String" }),
        ("ime-set-text", new string[] { "text:String" }),
        ("ime-settle-fallback", new string[] { "ms:Int=1000" }),
        ("ime-settle-final-grace", new string[] { "ms:Int=50" }),
        ("ime-settle-interval", new string[] { "ms:Int=20" }),
        ("ime-started", new string[] { "start:Int=0" }),
        ("ime-state", new string[] {  }),  // reads no argument
        ("ime-trace", new string[] {  }),  // reads no argument
        ("ime-trace-clear", new string[] {  }),  // reads no argument
        ("layout-frame", new string[] {  }),  // reads no argument
        ("menu", new string[] { "target:String", "index:Int=-1" }),
        ("mouse", new string[] { "index:Int=manager.IndexOf(manager.ActiveTab)", "shift:Bool=false", "ctrl:Bool=false", "alt:Bool=false", "x:Int=-1", "y:Int=-1", "action:String", "button:Int=1" }),
        ("mouse-pos", new string[] { "index:Int=manager.IndexOf(manager.ActiveTab)", "shift:Bool=false", "ctrl:Bool=false", "alt:Bool=false", "x:Int=-1", "y:Int=-1", "action:String", "button:Int=1" }),
        ("notices", new string[] {  }),  // reads no argument
        ("notification-control", new string[] { "title:String", "body:String", "surfaceKey:String" }),
        ("notification-info", new string[] {  }),  // reads no argument
        ("notification-log", new string[] { "afterId:Int=0" }),
        ("open-profile", new string[] { "id:String" }),
        ("overview-key", new string[] { "key:String" }),
        ("palette-key", new string[] { "key:String", "repeat:Int=1", "intervalMs:Int=0" }),
        ("palette-open", new string[] {  }),  // reads no argument
        ("palette-pin", new string[] { "pinned:Bool=true" }),
        ("palette-type", new string[] { "text:String", "perCharMs:Int=0", "thenKey:String", "settle:Bool=true" }),
        ("pin", new string[] { "index:Int=-1", "via:String" }),
        ("probe", new string[] {  }),  // reads no argument
        ("profiles", new string[] {  }),  // reads no argument
        ("reload-config", new string[] {  }),  // reads no argument
        ("screen-history", new string[] { "index:Int=manager.IndexOf(manager.ActiveTab)", "leaf:Int=-1", "leaf:Int=-1" }),
        ("screen-scroll", new string[] { "index:Int=-1", "leaf:Int=-1", "row:Int=-1", "leaf:Int=-1" }),
        ("screen-text", new string[] { "index:Int=-1", "leaf:Int=-1", "leaf:Int=-1" }),
        ("scroll", new string[] { "notches:Int=0", "index:Int=manager.IndexOf(manager.ActiveTab)" }),
        ("search-key", new string[] { "key:String", "shift:Bool=false" }),
        ("seed-tabs", new string[] { "count:Int=-1", "titles:Strings", "profile:String" }),
        ("select", new string[] { "index:Int=-1" }),
        ("selected-paint", new string[] {  }),  // reads no argument
        ("send-text", new string[] { "text:String", "index:Int=manager.IndexOf(manager.ActiveTab)" }),
        ("split", new string[] { "orientation:String", "leaf:Int=-1" }),
        ("surface-colors", new string[] { "index:Int=-1" }),
        ("surface-dormant", new string[] { "mode:String" }),
        ("surface-fault", new string[] { "count:TryGetProperty" }),
        ("surface-focus", new string[] { "focused:Bool=false" }),
        ("surface-mem", new string[] {  }),  // reads no argument
        ("surface-refresh", new string[] {  }),  // reads no argument
        ("surface-size", new string[] { "index:Int=-1" }),
        ("surface-state", new string[] { "index:Int=-1", "leaf:Int=-1" }),
        ("switcher-cells", new string[] {  }),  // reads no argument
        ("system-color-scheme", new string[] { "dark:Bool=true" }),
        ("tab-color", new string[] { "index:Int=-1", "color:String" }),
        ("tab-idle", new string[] { "index:Int=-1", "idle:Bool=true" }),
        ("tab-labels", new string[] {  }),  // reads no argument
        ("tab-status", new string[] {  }),  // reads no argument
        ("terminal-character", new string[] { "char:String" }),
        ("terminal-key", new string[] { "vk:Int=-1", "shift:Bool=false", "ctrl:Bool=false", "alt:Bool=false", "win:Bool=false", "action:String", "extended:Bool=false", "unshifted:Int=0", "char:String" }),
        ("terminal-retire", new string[] {  }),  // reads no argument
        ("toggle-layout", new string[] { "await:Bool=true" }),
        ("toggle-sidebar", new string[] {  }),  // reads no argument
        ("ui-liveness", new string[] { "seedAncestorOpacity:TryGetProperty" }),
        ("unpin", new string[] { "index:Int=-1", "via:String" }),
        ("vstrip-resolve", new string[] { "appLight:Bool=false" }),
        ("window-opacity", new string[] { "direction:String" }),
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
            "window-opacity",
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
        ("TestSeamPaletteOps", new[] { "get-theme", "palette-key", "palette-open", "palette-pin", "palette-type" }),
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
    /// Every op reads exactly the arguments PinnedOpArguments names: every
    /// read occurrence in source order, with its reader kind and its default
    /// as written. A repeated read is its own entry, so a second read of one
    /// argument with a different default is a mismatch rather than a
    /// collapse; the kind is part of the entry, so a Strings reader swapped
    /// for a String one is a mismatch too. A driver that omits an argument
    /// gets the default, so either change silently changes what an existing
    /// harness does.
    ///
    /// Fail closed. The argument name must be a string literal at each read
    /// (an array-indexed or computed name is refused); every use of the raw
    /// arguments in a handler must be a pinned read, request.Op, or an
    /// argument handed to a call this test resolves, and any method that
    /// reads the arguments directly or through a chain of calls must be one
    /// of the pinned shared readers. A pinned op with no registration and a
    /// registration with no row are both failures that name the op, never an
    /// empty pass.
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
            RequireHandoffsGoToSharedReaders(registration.Handler, registration.Source, where);
        }

        foreach (var (source, reader) in SharedReaderSites())
        {
            var actual = ArgumentReads(reader, reader.Identifier.ValueText, ReaderWhere(source, reader));
            Assert.True(
                actual.SequenceEqual(pinned[reader.Identifier.ValueText], StringComparer.Ordinal),
                $"'{reader.Identifier.ValueText}' reads [{string.Join(", ", actual)}], "
                + $"pinned [{string.Join(", ", pinned[reader.Identifier.ValueText])}]");
            // A reader may itself hand the raw arguments on, but only to
            // another pinned reader (RunTerminal and TraceJson reach
            // LeafTerminal that way).
            RequireHandoffsGoToSharedReaders(reader, source, ReaderWhere(source, reader));
        }
    }

    /// <summary>
    /// The methods that touch the request's arguments on behalf of the ops
    /// calling them, each pinned once in PinnedOpArguments under its own
    /// name: LeafTerminal (tab, leaf), DriveConsumedCloseAsync (key, index)
    /// and LiveSurface (index) read directly; RunTerminal and TraceJson
    /// read nothing themselves and hand the arguments on to LeafTerminal. A
    /// method that reads the arguments, directly or through such a chain,
    /// must be on this list.
    /// </summary>
    private static readonly string[] SharedReaders =
        { "LeafTerminal", "DriveConsumedCloseAsync", "LiveSurface", "RunTerminal", "TraceJson" };

    /// <summary>
    /// The one method declared under Testing/ for each shared reader, with
    /// its file. A shared reader is found by name, so which file it lives in
    /// is not part of the claim; that it is one method is.
    /// </summary>
    private static List<(ShellSource Source, MethodDeclarationSyntax Method)> SharedReaderSites()
    {
        var sites = new List<(ShellSource, MethodDeclarationSyntax)>();
        var sources = SeamSources();
        foreach (var reader in SharedReaders)
        {
            var declarations = sources
                .SelectMany(source => source.Root.DescendantNodes().OfType<MethodDeclarationSyntax>()
                    .Where(method => method.Identifier.ValueText == reader)
                    .Select(method => (source, method)))
                .ToList();
            Assert.True(
                declarations.Count == 1,
                $"shared reader '{reader}' is declared {declarations.Count} times under Testing/, expected once: "
                + string.Join(", ", declarations.Select(entry => entry.source.Name)));
            sites.Add((declarations[0].source, declarations[0].method));
        }
        return sites;
    }

    private static string ReaderWhere(ShellSource source, MethodDeclarationSyntax method) =>
        $"{source.Name}:{LineOf(method)}: shared reader '{method.Identifier.ValueText}'";

    private static readonly string[] ReaderNames = { "String", "Strings", "Int", "Ints", "Bool" };

    private static readonly string[] DirectReads = { "TryGetProperty", "GetProperty" };

    /// <summary>The raw arguments a handler or reader is handed.</summary>
    private sealed record RawArgument(string Name, bool IsRequest);

    /// <summary>
    /// The raw-argument parameter of a handler: a method's JsonElement or
    /// TestSeamRequest parameter, or the legacy dispatcher's args for a
    /// switch section. A handler without exactly one is refused.
    /// </summary>
    private static RawArgument RawOf(SyntaxNode handler, string where)
    {
        if (handler is not MethodDeclarationSyntax method)
        {
            return new RawArgument("args", false);
        }
        var raw = method.ParameterList.Parameters
            .Where(parameter => parameter.Type?.ToString() is string type
                && (type.EndsWith("JsonElement", StringComparison.Ordinal)
                    || type.EndsWith("TestSeamRequest", StringComparison.Ordinal)))
            .ToList();
        Assert.True(
            raw.Count == 1,
            $"{where}: expected exactly one raw-argument parameter (JsonElement or TestSeamRequest), found {raw.Count}");
        return new RawArgument(
            raw[0].Identifier.ValueText,
            raw[0].Type!.ToString()!.EndsWith("TestSeamRequest", StringComparison.Ordinal));
    }

    /// <summary>Whether an expression is the raw arguments themselves.</summary>
    private static bool IsRawArgument(ExpressionSyntax expression, RawArgument raw) =>
        expression is IdentifierNameSyntax identifier && identifier.Identifier.ValueText == raw.Name
        || (raw.IsRequest
            && expression is MemberAccessExpressionSyntax access
            && access.Name.Identifier.ValueText == "Args"
            && access.Expression is IdentifierNameSyntax receiver
            && receiver.Identifier.ValueText == raw.Name);

    private static bool IsReader(string callee) =>
        (callee.Length > 3 && callee.StartsWith("Arg", StringComparison.Ordinal)
         && ReaderNames.Contains(callee[3..], StringComparer.Ordinal))
        || (callee.StartsWith("request.", StringComparison.Ordinal)
            && ReaderNames.Contains(callee["request.".Length..], StringComparer.Ordinal));

    /// <summary>
    /// Every argument read in <paramref name="handler"/>, in source order,
    /// one entry per read occurrence: <c>name:Kind=default</c>, or
    /// <c>name:Kind</c> when the reader has no default. Kind is the reader
    /// (String, Strings, Int, Ints, Bool) or the direct member read
    /// (TryGetProperty, GetProperty). The name must be a string literal at
    /// each read; an array-indexed or computed name is refused. Every use of
    /// the raw arguments is first required to be one of the pinned shapes
    /// (see <see cref="RequireKnownRawArgumentUses"/>), so a read through an
    /// alias cannot sit outside the list.
    /// </summary>
    private static List<string> ArgumentReads(SyntaxNode handler, string op, string where)
    {
        var raw = RawOf(handler, where);
        RequireKnownRawArgumentUses(handler, raw, where);

        var reads = new List<(int At, string Spelling)>();
        foreach (var call in handler.DescendantNodes().OfType<InvocationExpressionSyntax>())
        {
            var callee = call.CalleeText();
            var arguments = call.ArgumentList.Arguments;
            string kind;
            ExpressionSyntax nameNode;
            ExpressionSyntax? defaultExpression;
            if (callee.Length > 3 && callee.StartsWith("Arg", StringComparison.Ordinal)
                && ReaderNames.Contains(callee[3..], StringComparer.Ordinal))
            {
                kind = callee[3..];
                Assert.True(arguments.Count >= 2, $"{where}: '{callee}' needs a name");
                nameNode = arguments[1].Expression;
                defaultExpression = arguments.Count > 2 ? arguments[2].Expression : null;
            }
            else if (callee.StartsWith("request.", StringComparison.Ordinal)
                     && ReaderNames.Contains(callee["request.".Length..], StringComparer.Ordinal))
            {
                kind = callee["request.".Length..];
                Assert.True(arguments.Count >= 1, $"{where}: '{callee}' needs a name");
                nameNode = arguments[0].Expression;
                defaultExpression = arguments.Count > 1 ? arguments[1].Expression : null;
            }
            else if (IsDirectRead(call, raw, out kind, out nameNode))
            {
                defaultExpression = null;
            }
            else
            {
                continue;
            }

            Assert.True(
                nameNode is LiteralExpressionSyntax nameLiteral
                && nameLiteral.IsKind(SyntaxKind.StringLiteralExpression),
                $"{where}: reads an argument through '{nameNode}', which is not a string literal; "
                + "the pin follows literal argument names only");
            var name = ((LiteralExpressionSyntax)nameNode).Token.ValueText;
            reads.Add((call.SpanStart,
                defaultExpression is null ? $"{name}:{kind}" : $"{name}:{kind}={defaultExpression}"));
        }
        return reads.OrderBy(read => read.At).Select(read => read.Spelling).ToList();
    }

    /// <summary>
    /// An invocation of TryGetProperty or GetProperty on the raw arguments
    /// (<c>args.TryGetProperty(...)</c>, <c>request.Args.GetProperty(...)</c>).
    /// </summary>
    private static bool IsDirectRead(
        InvocationExpressionSyntax call, RawArgument raw, out string kind, out ExpressionSyntax nameNode)
    {
        kind = "";
        nameNode = call;
        if (call.Expression is not MemberAccessExpressionSyntax member
            || !DirectReads.Contains(member.Name.Identifier.ValueText, StringComparer.Ordinal)
            || !IsRawArgument(member.Expression, raw))
        {
            return false;
        }
        Assert.True(
            call.ArgumentList.Arguments.Count >= 1,
            $"{member.Name.Identifier.ValueText} on the raw arguments needs a property name");
        kind = member.Name.Identifier.ValueText;
        nameNode = call.ArgumentList.Arguments[0].Expression;
        return true;
    }

    /// <summary>
    /// Every use of the raw arguments in <paramref name="handler"/> is one
    /// of: the receiver of a pinned reader call or of a direct
    /// TryGetProperty/GetProperty; request.Op; the first argument of a
    /// legacy reader; or an argument handed to some other call, which
    /// <see cref="RequireHandoffsGoToSharedReaders"/> then resolves. Any
    /// other use -- a local alias, another member, a comparison, a return --
    /// fails by op, because that is how a read escapes the list.
    /// </summary>
    private static void RequireKnownRawArgumentUses(SyntaxNode handler, RawArgument raw, string where)
    {
        foreach (var use in handler.DescendantNodes().OfType<IdentifierNameSyntax>()
                     .Where(identifier => identifier.Identifier.ValueText == raw.Name))
        {
            var shape = use.Parent switch
            {
                MemberAccessExpressionSyntax member when member.Expression == use => MemberShape(member),
                ArgumentSyntax { Parent: ArgumentListSyntax { Parent: InvocationExpressionSyntax invocation } } argument
                    => ArgumentShape(argument, invocation),
                _ => RawUse.Unknown,
            };
            Assert.True(
                shape != RawUse.Unknown,
                $"{where}: '{raw.Name}' is used as '{use.Parent}' which is not a pinned read, request.Op, "
                + "or an argument handed to a call; an argument read must go through a reader "
                + "(request.X, ArgX, TryGetProperty, GetProperty)");
        }

        RawUse MemberShape(MemberAccessExpressionSyntax member)
        {
            var name = member.Name.Identifier.ValueText;
            if (raw.IsRequest && name == "Op") return RawUse.Op;
            if (raw.IsRequest && name == "Args")
            {
                // request.Args handed on, or read through TryGetProperty/GetProperty.
                return member.Parent switch
                {
                    MemberAccessExpressionSyntax outer when outer.Expression == member
                        && DirectReads.Contains(outer.Name.Identifier.ValueText, StringComparer.Ordinal)
                        && outer.Parent is InvocationExpressionSyntax read && read.Expression == outer
                        => RawUse.DirectRead,
                    ArgumentSyntax argument => ArgumentShape(argument, InvokedBy(argument)),
                    _ => RawUse.Unknown,
                };
            }
            if (DirectReads.Contains(name, StringComparer.Ordinal)
                && member.Parent is InvocationExpressionSyntax direct && direct.Expression == member
                && !raw.IsRequest)
            {
                return RawUse.DirectRead;
            }
            if (raw.IsRequest && ReaderNames.Contains(name, StringComparer.Ordinal)
                && member.Parent is InvocationExpressionSyntax reader && reader.Expression == member)
            {
                return RawUse.Reader;
            }
            return RawUse.Unknown;
        }

        RawUse ArgumentShape(ArgumentSyntax argument, InvocationExpressionSyntax invocation)
        {
            if (IsReader(invocation.CalleeText()))
            {
                // Only the legacy readers take the raw arguments, as their first argument.
                return invocation.ArgumentList.Arguments.IndexOf(argument) == 0
                       && invocation.CalleeText().StartsWith("Arg", StringComparison.Ordinal)
                    ? RawUse.Reader
                    : RawUse.Unknown;
            }
            return RawUse.Handoff;
        }

        static InvocationExpressionSyntax? InvokedBy(ArgumentSyntax argument) =>
            argument.Parent is ArgumentListSyntax list ? list.Parent as InvocationExpressionSyntax : null;
    }

    private enum RawUse { Unknown, Op, Reader, DirectRead, Handoff }

    /// <summary>
    /// Every call in <paramref name="handler"/> that is handed the raw
    /// arguments resolves to one declared method, and that method reads the
    /// arguments only if it is one of the pinned shared readers -- directly,
    /// or through a chain of such calls, which is followed to its end with a
    /// visited set so a cycle cannot spin and a two-hop helper cannot hide.
    /// A call that cannot be resolved fails by op.
    /// </summary>
    private static void RequireHandoffsGoToSharedReaders(SyntaxNode handler, ShellSource file, string where)
    {
        var sources = SeamSources();
        foreach (var callee in RawHandoffs(handler, RawOf(handler, where), where))
        {
            // A callee that reads nothing, directly or down its chain, is a
            // pass-through and fine; one that reads must be a pinned reader.
            if (!ReadsArguments(
                    ResolveCallee(callee, file, sources, where), sources, where,
                    new HashSet<MethodDeclarationSyntax>(), out var chain))
            {
                continue;
            }
            // The chain is reported whole; the method that reads is its last link.
            var leaf = chain.Split(", which hands them to ")[^1].Split(", which reads ")[0].Trim();
            Assert.True(
                SharedReaders.Contains(leaf, StringComparer.Ordinal),
                $"{where} hands the raw arguments to '{chain}', and '{leaf}' reads them but is not a pinned shared reader; "
                + "pin that reader's arguments or read them in the handler");
        }
    }

    /// <summary>The callees, as written, of calls that take the raw arguments.</summary>
    private static List<string> RawHandoffs(SyntaxNode handler, RawArgument raw, string where) =>
        handler.DescendantNodes().OfType<InvocationExpressionSyntax>()
            .Where(call => !IsReader(call.CalleeText())
                           && !IsDirectRead(call, raw, out _, out _)
                           && call.ArgumentList.Arguments.Any(argument => IsRawArgument(argument.Expression, raw)))
            .Select(call => call.CalleeText())
            .ToList();

    /// <summary>
    /// The method a callee names: declared once under Testing/, or once in
    /// the caller's own file when the name is shared. A callee with a
    /// receiver must resolve into a type of that name, so
    /// <c>TestSeam.LeafTerminal</c> cannot be satisfied by an unrelated
    /// method that happens to share the name. Anything else fails by op.
    /// </summary>
    private static (ShellSource Source, MethodDeclarationSyntax Method) ResolveCallee(
        string callee, ShellSource caller, List<ShellSource> sources, string where)
    {
        var name = callee.Split('.')[^1];
        var declarations = sources
            .SelectMany(source => source.Root.DescendantNodes().OfType<MethodDeclarationSyntax>()
                .Where(method => method.Identifier.ValueText == name)
                .Select(method => (source, method)))
            .ToList();
        var own = declarations.Where(entry => entry.source.Name == caller.Name).ToList();
        (ShellSource Source, MethodDeclarationSyntax Method)? declared =
            own.Count == 1 ? own[0] : declarations.Count == 1 ? declarations[0] : null;
        if (declared is null)
        {
            Assert.Fail(
                $"{where}: hands the raw arguments to '{callee}', which resolves to {declarations.Count} methods "
                + $"under Testing/ ({own.Count} in its own file); a call taking the raw arguments must be one "
                + "declared method");
        }
        var receiver = callee.Contains('.', StringComparison.Ordinal) ? callee.Split('.')[^2] : null;
        var owner = declared!.Value.Method.Ancestors().OfType<TypeDeclarationSyntax>().FirstOrDefault()
            ?.Identifier.ValueText;
        Assert.True(
            receiver is null || owner == receiver,
            $"{where}: hands the raw arguments to '{callee}', but the method of that name is declared in "
            + $"'{owner}', not '{receiver}'; the call cannot be followed");
        return declared.Value;
    }

    /// <summary>
    /// Whether a method reads the raw arguments, directly or through the
    /// calls it hands them to; <paramref name="reader"/> names the method
    /// that does.
    /// </summary>
    private static bool ReadsArguments(
        (ShellSource Source, MethodDeclarationSyntax Method) declared, List<ShellSource> sources, string where,
        HashSet<MethodDeclarationSyntax> visited, out string reader)
    {
        reader = declared.Method.Identifier.ValueText;
        if (!visited.Add(declared.Method)) return false;
        var inner = ReaderWhere(declared.Source, declared.Method);
        var direct = ArgumentReads(declared.Method, reader, inner);
        if (direct.Count > 0)
        {
            reader = $"{reader}, which reads [{string.Join(", ", direct)}] of the raw arguments";
            return true;
        }
        var raw = RawOf(declared.Method, inner);
        foreach (var callee in RawHandoffs(declared.Method, raw, inner))
        {
            if (ReadsArguments(ResolveCallee(callee, declared.Source, sources, inner), sources, inner, visited, out var inner2))
            {
                reader = $"{reader}, which hands them to {inner2}";
                return true;
            }
        }
        return false;
    }

    /// <summary>
    /// Every seam module's Register method is invoked from CreateRegistry
    /// exactly once, with the shared registry, the window, and the host's
    /// input opt-in where the module takes one, as a direct statement of
    /// CreateRegistry's body ahead of its single return. A module whose
    /// literal registrations still sit in its method would otherwise satisfy
    /// the pinned-set oracle while its ops vanished from the real registry,
    /// and a call inside an if, a loop, a try or a lambda -- or after the
    /// return -- is counted by a span check while running never. So the
    /// call must stand on its own line of the body, and it must be reached
    /// before the one <c>return registry;</c>.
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

        var returns = CreateRegistryReturns(createRegistry);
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
            RequireDirectCallBeforeReturn(createRegistry, returns, call, $"{module.TypeName}.Register");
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
    /// CreateRegistry's returns, which must be exactly one
    /// <c>return registry;</c>, anywhere in the method: an earlier return
    /// nested in an if would leave every call after it unreachable.
    /// </summary>
    private static ReturnStatementSyntax CreateRegistryReturns(MethodDeclarationSyntax createRegistry)
    {
        var returns = createRegistry.DescendantNodes().OfType<ReturnStatementSyntax>().ToList();
        var single = Assert.Single(returns);
        Assert.Equal("registry", single.Expression?.ToString());
        return single;
    }

    /// <summary>
    /// A registration call is a statement of CreateRegistry's body itself,
    /// not nested in an if, loop, try or lambda, and it precedes the return.
    /// </summary>
    private static void RequireDirectCallBeforeReturn(
        MethodDeclarationSyntax createRegistry, ReturnStatementSyntax returns,
        InvocationExpressionSyntax call, string what)
    {
        var statement = call.Ancestors().OfType<StatementSyntax>().FirstOrDefault();
        Assert.True(
            statement is ExpressionStatementSyntax { Expression: InvocationExpressionSyntax direct } && direct == call
            && statement.Parent == createRegistry.Body,
            $"CreateRegistry:{LineOf(call)}: {what} is not a direct statement of CreateRegistry's body "
            + "(it is nested in a conditional, loop, try or lambda), so it may never run; "
            + "register every module unconditionally");
        Assert.True(
            call.Span.End <= returns.SpanStart,
            $"CreateRegistry:{LineOf(call)}: {what} comes after the method's return, so it never runs");
    }

    /// <summary>
    /// The observer flags are derived, on both sides, from what the source
    /// computes. A module passes a literal; the legacy registrations pass
    /// IsObserver(op), whose body is read here and evaluated rather than
    /// trusted: it must be one <c>op is "a" or "b" ...</c> pattern of string
    /// literals and nothing else, and the op is an observer exactly when its
    /// name is among them. A negation, an added <c>&amp;&amp;</c>, a helper
    /// call or a widened pattern either fails that shape or moves an op out
    /// of the pinned six. An observer skips the settle pass; flipping one
    /// changes timing the harness relies on.
    /// </summary>
    /// <remarks>
    /// Three of the six names -- clipboard-grants, notification-info,
    /// notification-log -- are module ops that pass a literal and never reach
    /// IsObserver at runtime. They stay in the pattern and in the pin so the
    /// classifier, the literal flags and PinnedObserverOps are one set: the
    /// predicate is still the definition of which ops are observers.
    /// </remarks>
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
    /// The op names IsObserver classifies as observers, read from its body.
    /// The body must be an expression-bodied <c>op is "a" or "b"</c> over the
    /// method's one parameter: an or-chain of string-literal constants and
    /// nothing else -- no not, and, negation, boolean operator or call.
    /// Anything else fails here, so only the literal names can define the set.
    /// </summary>
    private static HashSet<string> ObserverNamesOf(ShellSource host)
    {
        var method = host.Method("IsObserver");
        var parameter = Assert.Single(method.ParameterList.Parameters).Identifier.ValueText;
        Assert.Equal("string", method.ParameterList.Parameters[0].Type?.ToString());
        var body = Assert.IsType<ArrowExpressionClauseSyntax>(method.ExpressionBody);

        static IEnumerable<string> Leaves(PatternSyntax pattern) => pattern switch
        {
            BinaryPatternSyntax binary when binary.OperatorToken.IsKind(SyntaxKind.OrKeyword)
                => Leaves(binary.Left).Concat(Leaves(binary.Right)),
            ConstantPatternSyntax constant when constant.Expression is LiteralExpressionSyntax literal
                && literal.IsKind(SyntaxKind.StringLiteralExpression)
                => new[] { literal.Token.ValueText },
            _ => Array.Empty<string>(),
        };

        var shape = body.Expression is IsPatternExpressionSyntax isPattern
                    && isPattern.Expression is IdentifierNameSyntax named
                    && named.Identifier.ValueText == parameter
            ? isPattern.Pattern
            : null;
        Assert.True(
            shape is not null,
            "TestSeam.IsObserver must be exactly 'op is \"a\" or \"b\" ...' over its parameter; "
            + $"found '{body.Expression}'");
        var pattern = shape!;
        var leaves = Leaves(pattern).ToList();
        var count = pattern.DescendantNodesAndSelf()
            .Count(node => node is ConstantPatternSyntax);
        Assert.True(
            leaves.Count > 0 && leaves.Count == count,
            $"TestSeam.IsObserver's pattern '{pattern}' is not an or-chain of string literals; "
            + "only the literal names may define which ops are observers");
        return leaves.ToHashSet(StringComparer.Ordinal);
    }

    /// <summary>
    /// The files under Testing/ that are deliberately NOT one gated region,
    /// each mapped to the test that pins what its ungated surface may
    /// contain. An exemption is only as good as its companion: a file
    /// skipped by the whole-file rule with nothing pinning its shipped
    /// members could carry seam code into every Release build unnoticed.
    /// </summary>
    /// <remarks>
    /// The two halves are different guards and this is where they split.
    /// The companion named here is the guard against an ungated MEMBER:
    /// it reads the exempt file and pins its whole shipped surface, so
    /// TestSeamStripRow_ShipsExactlyItsPinnedSurface rejects an extra type,
    /// an attribute on the row, an added member or a changed modifier.
    /// EveryExemptionFromTheWholeFileRule_HasACompanionPin guards the LIST:
    /// that each exemption names a [Fact] and that the exempt set is exactly
    /// these two files. It never opens an exempt file, and it passes an
    /// ungated member added to one, so it is not the guard for that.
    ///
    /// TestSeamStripRow is a plain record plus a measuring helper that the tab
    /// strips' ordinary internal methods return, so gating it would take those
    /// strip members down in a build with no seam; it compiles into every
    /// build and its whole surface is pinned as a shipping build sees it.
    ///
    /// TestSeam.cs keeps exactly two residents AFTER its #endif: the drag
    /// handoff WaitForLowPriorityAsync, which the strips' own drag walkers
    /// call, and the TestSeamDragOutcome data class. It is checked by its own
    /// rule rather than the whole-file one because the rule for it is
    /// narrower, not looser.
    /// </remarks>
    private static readonly Dictionary<string, string> NotOneGatedRegion = new(StringComparer.Ordinal)
    {
        ["Testing.TestSeamStripRow.cs"] = nameof(TestSeamStripRow_ShipsExactlyItsPinnedSurface),
        ["Testing.TestSeam.cs"] = nameof(TheSeamHost_ShipsOnlyItsTwoDocumentedResidentsAfterTheGate),
    };

    /// <summary>
    /// Every exemption from the whole-file rule names a companion that is a
    /// [Fact] of this class, and the exempt set is exactly the two files
    /// above. A companion that is not a test, and a third file added to the
    /// exemption, are both refused here by name.
    /// </summary>
    /// <remarks>
    /// What this does NOT guard is the content of an exempt file: it checks
    /// the list, and never opens the files. An ungated member added to
    /// TestSeamStripRow.cs passes this test, because the file is exempt from
    /// the whole-file rule and nothing here looks inside it. The guard for
    /// that is the companion itself, the surface pin each exemption names.
    /// </remarks>
    [Fact]
    public void EveryExemptionFromTheWholeFileRule_HasACompanionPin()
    {
        var pins = typeof(TestSeamRegistryTests)
            .GetMethods(System.Reflection.BindingFlags.Public | System.Reflection.BindingFlags.Instance)
            .Where(method => method.GetCustomAttributes(typeof(FactAttribute), inherit: false).Any())
            .Select(method => method.Name)
            .ToHashSet(StringComparer.Ordinal);
        foreach (var (file, pin) in NotOneGatedRegion)
        {
            // The key already carries its Testing. prefix.
            Assert.True(pins.Contains(pin), $"{file} is exempt from the whole-file rule but '{pin}' is not a [Fact]");
        }
        Assert.Equal(
            new[] { "Testing.TestSeam.cs", "Testing.TestSeamStripRow.cs" },
            NotOneGatedRegion.Keys.OrderBy(key => key, StringComparer.Ordinal).ToArray());
    }

    /// <summary>
    /// Every seam-named source anywhere in the shell (a file named
    /// TestSeam*.cs, not only under Testing/) other than the two with a
    /// companion pin is exactly one contiguous <c>#if TESTSEAM</c> region
    /// spanning the whole file: nothing but whitespace before the directive
    /// or after its <c>#endif</c>. A module that drops the guard, leaves a
    /// line outside it, or grows an <c>#else</c> branch compiles real seam
    /// code into a shipping build, where nothing else would notice.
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
        var seamSources = ShellSource.AllUnder("Ghostty.Tests.Interop.Sources.Ghostty.")
            .Where(kv => kv.Tail.EndsWith(".cs", StringComparison.Ordinal))
            .Where(kv => kv.Tail.Split('.')[^2].StartsWith("TestSeam", StringComparison.Ordinal))
            .ToList();

        // Load-bearing: an empty sweep would read as full coverage, and the
        // sweep must reach Testing/ and any other folder alike.
        Assert.Contains(seamSources, kv => kv.Tail == "Testing.TestSeamProtocol.cs");
        Assert.Contains(seamSources, kv => kv.Tail == "Testing.TestSeamImeOps.cs");
        Assert.Contains(seamSources, kv => kv.Tail == "Testing.TestSeamTerminalOps.cs");
        Assert.Contains(seamSources, kv => kv.Tail == "Testing.TestSeamClipboardOps.cs");
        Assert.Contains(seamSources, kv => kv.Tail == "Testing.TestSeamNotificationOps.cs");
        Assert.Contains(seamSources, kv => kv.Tail == "Testing.TestSeamConfigOps.cs");
        Assert.Contains(seamSources, kv => kv.Tail == "Testing.TestSeamWindowOps.cs");
        Assert.Equal(13, seamSources.Count);

        var offenders = new List<string>();
        foreach (var (tail, text) in seamSources)
        {
            if (NotOneGatedRegion.ContainsKey(tail)) continue;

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
    /// The whole shipped surface of TestSeamStripRow.cs, the companion pin
    /// for its exemption from the whole-file rule. That file has no
    /// <c>#if TESTSEAM</c>: everything in it compiles into every build, so
    /// the exemption is safe only while exactly this surface is all there
    /// is. Parsed as a shipping build sees it: the one namespace, its two
    /// types and nothing more, the row's summary (attributes, modifiers,
    /// keyword) and its parameters with no other member, and the helper's
    /// class and three methods by modifier. An extra type, an attribute on
    /// the row, a member added to it, or a changed modifier fails here by
    /// name. Method bodies are not read: they are the host test's concern.
    /// </summary>
    [Fact]
    public void TestSeamStripRow_ShipsExactlyItsPinnedSurface()
    {
        var (tail, text) = ShellSource.AllUnder("Ghostty.Tests.Interop.Sources.Ghostty.Testing.")
            .Single(kv => kv.Tail == "TestSeamStripRow.cs");
        Assert.Equal("TestSeamStripRow.cs", tail);
        // No gate in this file at all: everything in it ships in every build.
        Assert.Empty(ConditionalDirectives(text));

        var shipping = (Microsoft.CodeAnalysis.CSharp.Syntax.CompilationUnitSyntax)ParseWithoutTestSeam(text);
        Assert.Equal(new[] { "namespace Ghostty.Testing" }, shipping.Members.Select(ShippingSummary));
        var ns = Assert.IsAssignableFrom<BaseNamespaceDeclarationSyntax>(shipping.Members[0]);
        Assert.Equal(
            new[] { "TestSeamStripRow", "TestSeamStripRowMeasure" },
            ns.Members.OfType<TypeDeclarationSyntax>().Select(type => type.Identifier.ValueText).ToArray());

        var row = Assert.IsType<RecordDeclarationSyntax>(ns.Members[0]);
        var measure = Assert.IsType<ClassDeclarationSyntax>(ns.Members[1]);
        Assert.Equal("internal readonly record struct TestSeamStripRow", ShippingSummary(row));

        // The row is its positional parameters and nothing else: the fields
        // a filmstrip reads off a frame, in order, with their types.
        Assert.Equal(
            new[]
            {
                "string Kind", "string Label", "string? Group", "bool Active", "bool Shown",
                "double Alpha", "Rect Bounds",
            },
            row.ParameterList.Parameters.Select(p => p.Type?.ToString() + " " + p.Identifier.ValueText).ToArray());
        Assert.Empty(row.Members);

        Assert.Equal("internal static", ModifiersText(measure));
        Assert.Equal(
            new[] { "method Row", "method AlphaTo", "method BoundsIn" },
            measure.Members.Select(member => "method " + ((MethodDeclarationSyntax)member).Identifier.ValueText).ToArray());
        var methods = measure.Members.OfType<MethodDeclarationSyntax>().ToList();
        Assert.Equal("internal static", ModifiersText(methods[0]));
        Assert.Equal("private static", ModifiersText(methods[1]));
        Assert.Equal("private static", ModifiersText(methods[2]));
    }

    /// <summary>
    /// The host file's narrower rule. TestSeam.cs is one <c>#if TESTSEAM</c>
    /// region, and only its two documented residents may follow the
    /// <c>#endif</c>: the drag handoff the tab strips call, and the drag
    /// outcome type. Anything else after that directive is seam code that
    /// ships. The whole ungated surface is pinned, not only by name: the
    /// types' modifiers, every member's modifiers, type and initialiser,
    /// and the bodies of the two methods. A new attribute, a constructor,
    /// an extra statement in a handoff or an initialised field all fail here
    /// by name.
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
        var shipping = (Microsoft.CodeAnalysis.CSharp.Syntax.CompilationUnitSyntax)ParseWithoutTestSeam(text);
        Assert.Equal(new[] { "namespace Ghostty.Testing" }, shipping.Members.Select(ShippingSummary));
        var ns = Assert.IsAssignableFrom<BaseNamespaceDeclarationSyntax>(shipping.Members[0]);
        Assert.Equal(
            new[] { "internal sealed class TestSeamDragOutcome", "internal static class TestSeam" },
            ns.Members.Select(ShippingSummary).OrderBy(summary => summary, StringComparer.Ordinal).ToArray());

        var seamClass = Assert.IsType<ClassDeclarationSyntax>(
            ns.Members.Single(member => member is TypeDeclarationSyntax type && type.Identifier.ValueText == "TestSeam"));
        var outcomeClass = Assert.IsType<ClassDeclarationSyntax>(
            ns.Members.Single(member => member is TypeDeclarationSyntax type && type.Identifier.ValueText == "TestSeamDragOutcome"));

        Assert.Equal(
            new[] { "internal static Task WaitForLowPriorityAsync(DispatcherQueue queue)" },
            seamClass.Members.Select(ShippingSummary).ToArray());
        var handoff = Assert.IsType<MethodDeclarationSyntax>(Assert.Single(seamClass.Members));
        var body = handoff.Body!.Statements;
        Assert.Equal(3, body.Count);
        var done = Assert.IsType<LocalDeclarationStatementSyntax>(body[0]);
        Assert.Equal(
            "vardone=newTaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously)",
            Flat(done.ToString()).TrimEnd(';'));
        var enqueue = Assert.IsType<IfStatementSyntax>(body[1]);
        Assert.Equal("!queue.TryEnqueue(DispatcherQueuePriority.Low, () => done.SetResult())", enqueue.Condition.ToString());
        Assert.Equal(
            "done.SetException(new InvalidOperationException(\"dispatcher unavailable\"))",
            ((ExpressionStatementSyntax)enqueue.Statement).Expression.ToString());
        Assert.Equal("done.Task", Assert.IsType<ReturnStatementSyntax>(body[2]).Expression?.ToString());

        // The outcome is data the strip's walkers fill in. Its one method
        // records a refusal on it; anything beyond that set -- an
        // attribute, a constructor, an initialised field changed, a
        // statement added to Fail -- is new behaviour shipping outside the
        // gate, so every member is pinned whole.
        Assert.Equal(
            new[]
            {
                "public bool Ok = true",
                "public string? Error",
                "public int Landed = -1",
                "public bool Pinned",
                "public bool? Armed",
                "public string? Group",
                "public long CommitMs = -1",
                "public long ReleaseMs = -1",
                "public List<string> Order = new()",
                "public TestSeamDragOutcome Fail(string reason)",
            },
            outcomeClass.Members.Select(ShippingSummary).ToArray());
        var fail = Assert.IsType<MethodDeclarationSyntax>(outcomeClass.Members[^1]);
        Assert.Equal(
            new[] { "Ok = false", "Error = reason", "return this" },
            fail.Body!.Statements.Select(statement => statement.ToString().TrimEnd(';', ' ')).ToArray());
    }

    /// <summary>
    /// A type's keywords as written: <c>record struct</c> for a record
    /// struct, <c>class</c> or <c>struct</c> for the others.
    /// </summary>
    private static string TypeKeyword(TypeDeclarationSyntax type) => type switch
    {
        RecordDeclarationSyntax record => record.Keyword.ValueText
            + (record.ClassOrStructKeyword.ValueText is { Length: > 0 } extra ? " " + extra : ""),
        _ => type.Keyword.ValueText,
    };

    /// <summary>
    /// A declaration as a shipping build sees it: attributes, modifiers,
    /// kind and name, so any of them changing is a different summary.
    /// </summary>
    private static string ShippingSummary(MemberDeclarationSyntax member)
    {
        var attributes = member.AttributeLists
            .Select(list => "[" + string.Join(", ", list.Attributes.Select(a => a.ToString())) + "]")
            .ToList();
        string ModifierText() => string.Join(" ", Modifiers(member).Select(token => token.Text));
        var summary = member switch
        {
            BaseNamespaceDeclarationSyntax namespaceDeclaration => "namespace " + namespaceDeclaration.Name,
            DelegateDeclarationSyntax delegateDeclaration => "delegate " + delegateDeclaration.Identifier.ValueText,
            TypeDeclarationSyntax type => ModifierText() + " " + TypeKeyword(type) + " " + type.Identifier.ValueText,
            MethodDeclarationSyntax method => ModifierText() + " " + method.ReturnType + " " + method.Identifier.ValueText
                                             + method.ParameterList,
            FieldDeclarationSyntax field => ModifierText() + " " + field.Declaration,
            PropertyDeclarationSyntax property => ModifierText() + " " + property.Type + " " + property.Identifier,
            ConstructorDeclarationSyntax constructor => ModifierText() + " constructor",
            EventDeclarationSyntax eventDeclaration => "event " + eventDeclaration.Identifier.ValueText,
            _ => member.Kind().ToString(),
        };
        return attributes.Count == 0 ? summary : string.Join(" ", attributes) + " " + summary;
    }

    /// <summary>
    /// The seam's hooks in the product: product sources that name a TestSeam*
    /// member outside any <c>#if TESTSEAM</c> region. These compile into
    /// every build. They are inert without the seam -- nothing in a Release
    /// build calls them from outside the process, and the pipe and the op
    /// registry do not exist there -- and they predate the seam's move into
    /// modules, so they are recorded rather than wrapped here. What this
    /// pins is the inventory: the per-file count of ungated lines, measured
    /// once, so the set can shrink and cannot grow without a red test and a
    /// deliberate edit of the table.
    /// </summary>
    /// <remarks>
    /// Counted as the review measured it: a non-comment line naming
    /// TestSeam while not inside an <c>#if TESTSEAM</c> region. The count is
    /// of lines, so a line changed and a line moved are not growth; a new
    /// reference, a hook added to a new file, or a gate removed from an
    /// existing one is.
    /// </remarks>
    [Fact]
    public void ProductFiles_UngatedSeamReferences_DoNotGrow()
    {
        var actual = ShellSource.AllUnder("Ghostty.Tests.Interop.Sources.Ghostty.")
            .Where(entry => entry.Tail.EndsWith(".cs", StringComparison.Ordinal))
            // Testing/ is the seam itself, gated by the whole-file rule; the
            // inventory is of the product around it.
            .Where(entry => !entry.Tail.StartsWith("Testing.", StringComparison.Ordinal))
            // Keyed by the embedded tail (the path with its separators folded
            // to dots), which is exactly how the corpus names a source.
            .Select(entry => (File: entry.Tail, entry.Text))
            .Select(entry => (entry.File, Lines: UngatedSeamLines(entry.Text)))
            .Where(entry => entry.Lines > 0)
            .ToDictionary(entry => entry.File, entry => entry.Lines, StringComparer.Ordinal);

        var grew = actual.Where(pair => !PinnedUngatedSeamLines.TryGetValue(pair.Key, out var pinned) || pinned != pair.Value)
            .Select(pair => $"{pair.Key}: {pair.Value} ungated TestSeam lines (pinned {PinnedUngatedSeamLines.GetValueOrDefault(pair.Key)})")
            .OrderBy(text => text, StringComparer.Ordinal)
            .ToList();
        Assert.True(
            grew.Count == 0,
            "ungated TestSeam references in product files differ from the pinned inventory: " + string.Join("; ", grew));

        // Load-bearing: the inventory is the measured whole, so every pinned
        // line is still there to be counted and the total is the measured one.
        Assert.Equal(162, actual.Values.Sum());
        Assert.Equal(13, actual.Count);
    }

    /// <summary>
    /// Ungated lines naming TestSeam per product source, as measured when the
    /// seam's ops moved into modules (windows commit b109793558), keyed by the
    /// embedded tail: the path under windows/Ghostty with its separators
    /// folded to dots. Not under Testing/, which is the seam itself.
    /// </summary>
    private static readonly Dictionary<string, int> PinnedUngatedSeamLines = new(StringComparer.Ordinal)
    {
        ["Tabs.VerticalTabStrip.xaml.cs"] = 61,
        ["MainWindow.xaml.cs"] = 40,
        ["Controls.CommandPalette.CommandPaletteControl.xaml.cs"] = 16,
        ["Tabs.TabHost.xaml.cs"] = 11,
        ["Tabs.VerticalTabNavRow.cs"] = 7,
        ["MainWindow.FrameChords.cs"] = 6,
        ["Tabs.VerticalTabHost.xaml.cs"] = 5,
        ["Controls.TerminalControl.xaml.cs"] = 4,
        ["Tabs.VerticalTabPinnedRow.cs"] = 4,
        ["Shell.LayoutCoordinator.cs"] = 3,
        ["Tabs.ITabHost.cs"] = 2,
        ["Tabs.VerticalTabGroupHeaderRow.cs"] = 2,
        ["Tabs.TabSwitcherPopup.xaml.cs"] = 1,
    };

    /// <summary>
    /// Lines that name TestSeam while no <c>#if TESTSEAM</c> region is open,
    /// excluding comment lines. Only the TESTSEAM conditional is tracked;
    /// any other <c>#if</c> leaves the state as it was.
    /// </summary>
    private static int UngatedSeamLines(string text)
    {
        var inside = 0;
        var open = new Stack<int>();
        var count = 0;
        foreach (var line in text.Replace("\r\n", "\n").Split('\n'))
        {
            var trimmed = line.Trim();
            if (trimmed.StartsWith("#if", StringComparison.Ordinal))
            {
                open.Push(inside);
                if (trimmed == "#if TESTSEAM") inside = 1;
                continue;
            }
            if (trimmed.StartsWith("#endif", StringComparison.Ordinal))
            {
                inside = open.Count > 0 ? open.Pop() : 0;
                continue;
            }
            if (inside == 0
                && line.Contains("TestSeam", StringComparison.Ordinal)
                && !trimmed.StartsWith("//", StringComparison.Ordinal)
                && !trimmed.StartsWith("/*", StringComparison.Ordinal)
                && !trimmed.StartsWith("*", StringComparison.Ordinal))
            {
                count++;
            }
        }
        return count;
    }

    /// <summary>A statement without whitespace, so a line break inside an argument list is not a difference.</summary>
    private static string Flat(string text) => new string(text.Where(c => !char.IsWhiteSpace(c)).ToArray());

    /// <summary>
    /// The source parsed with no preprocessor symbol, which is what a
    /// shipping build compiles: everything in an <c>#if TESTSEAM</c> region
    /// is gone from the tree, and what remains is the shipped surface.
    /// </summary>
    private static Microsoft.CodeAnalysis.CSharp.Syntax.CompilationUnitSyntax ParseWithoutTestSeam(string text) =>
        (Microsoft.CodeAnalysis.CSharp.Syntax.CompilationUnitSyntax)
        Microsoft.CodeAnalysis.CSharp.CSharpSyntaxTree.ParseText(text).GetRoot();

    /// <summary>The modifiers of a member or type, in order, as text.</summary>
    private static string ModifiersText(MemberDeclarationSyntax member) =>
        string.Join(" ", Modifiers(member).Select(token => token.Text));

    private static SyntaxTokenList Modifiers(MemberDeclarationSyntax member) => member switch
    {
        TypeDeclarationSyntax type => type.Modifiers,
        MethodDeclarationSyntax method => method.Modifiers,
        FieldDeclarationSyntax field => field.Modifiers,
        PropertyDeclarationSyntax property => property.Modifiers,
        ConstructorDeclarationSyntax constructor => constructor.Modifiers,
        EventDeclarationSyntax eventDeclaration => eventDeclaration.Modifiers,
        DelegateDeclarationSyntax delegateDeclaration => delegateDeclaration.Modifiers,
        _ => default,
    };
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
        // IsObserver is read, evaluated and compared, never trusted: the set
        // it classifies must be exactly the pinned six.
        var observers = ObserverNamesOf(host);
        Assert.Equal(pinnedObservers, observers.OrderBy(op => op, StringComparer.Ordinal).ToArray());
        var returns = CreateRegistryReturns(createRegistry);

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
                        // Arguments[0] prints with its own quotes, as written.
                        RequireDirectCallBeforeReturn(createRegistry, returns, call, $"registry.Register({call.ArgumentList.Arguments[0]})");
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
                    RequireDirectCallBeforeReturn(createRegistry, returns, call, $"{receiverName}.Register");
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
            registrations.Add(ParseRegistration(host, call, legacyHost: true, pinnedObservers, observers));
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
                        site.Source, call, legacyHost: false, pinnedObservers, observers));
                }
            }
        }
        return registrations;
    }

    private static RegistryRegistration ParseRegistration(
        ShellSource file,
        InvocationExpressionSyntax call,
        bool legacyHost,
        string[] pinnedObservers,
        HashSet<string> observers)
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
            // Derived from the predicate, not copied from the pin: the flag
            // a legacy op gets is what IsObserver computes for its name.
            actualObserver = observers.Contains(name);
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

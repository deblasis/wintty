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

    [Fact]
    public void EveryPreChangeOp_IsRegisteredExactlyOnce()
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

        var duplicates = registrations
            .GroupBy(name => name, StringComparer.Ordinal)
            .Where(group => group.Count() != 1)
            .Select(group => $"{group.Key} x{group.Count()}")
            .OrderBy(text => text, StringComparer.Ordinal)
            .ToArray();
        Assert.True(
            duplicates.Length == 0,
            "ops registered more than once: " + string.Join(", ", duplicates));

        Assert.Equal(
            PreChangeOps,
            registrations.OrderBy(name => name, StringComparer.Ordinal).ToArray());
    }
}
#endif

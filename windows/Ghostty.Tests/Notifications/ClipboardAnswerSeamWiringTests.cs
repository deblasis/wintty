using System;
using System.Collections.Generic;
using System.Linq;
using System.Reflection;
using Ghostty.Tests.Shell;
using Ghostty.Tests.Wiring;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Text;
using Xunit;

namespace Ghostty.Tests.Notifications;

/// <summary>
/// The seam's clipboard-answer op and the grant it drives. Source pins: the shell assembly
/// cannot load into this host. What they keep true is that the op is inside the TESTSEAM gate
/// and behind the input opt-in, that the service is built on the grant with the dialog as its
/// inner (so an armed grant is consulted before any prompt is shown), and that the read-only
/// report op arms nothing. The grant's own behaviour is unit-tested in Ghostty.Tests.Clipboard.
/// </summary>
public class ClipboardAnswerSeamWiringTests
{
    [Fact]
    public void TheOpSitsInsideTheBuildGate_AndBehindTheInputOptIn()
    {
        // The op lives in its own module, which is one whole-file TESTSEAM
        // region; the host hands the module the input opt-in at registration.
        var module = ShellSource.Load("Testing.TestSeamClipboardOps.cs");
        var op = module.Method("Answer");
        SeamBuildGate.AssertInsideTheBuildGate(module.Root, op.Span, "the clipboard-answer op");

        // The gate is the first thing the handler does, and names the opt-in.
        var first = Assert.IsType<IfStatementSyntax>(op.Body!.Statements[0]);
        Assert.Equal("!inputAllowed", first.Condition.ToString());
        Assert.Contains("InputEnvVar", first.Statement.ToString());

        var text = op.ToString();
        Assert.Contains("SeamClipboardGrant.Current.Arm(", text);
        Assert.Contains("SurfaceHandle", text);
    }

    [Fact]
    public void TheLogOpReportsGrantsAndPendingWithoutArmingAnything()
    {
        var module = ShellSource.Load("Testing.TestSeamClipboardOps.cs");
        var op = module.Method("Grants");
        SeamBuildGate.AssertInsideTheBuildGate(module.Root, op.Span, "the clipboard-grants op");

        var text = op.ToString();
        Assert.Contains("\"grants\"", text);
        Assert.Contains("\"pending\"", text);
        Assert.DoesNotContain(".Arm(", text);
    }

    [Fact]
    public void TheClipboardServiceIsBuiltOnTheGrant_WithTheDialogAsItsInner()
    {
        var host = ReadEmbedded("GhosttyHost.cs");
        var start = host.IndexOf("new DialogClipboardConfirmer(", StringComparison.Ordinal);
        Assert.True(start >= 0, "the bootstrap host no longer builds the dialog confirmer");

        var install = host.IndexOf("SeamClipboardGrant.Current.Install(clipboardConfirmer)", start, StringComparison.Ordinal);
        var service = host.IndexOf("new ClipboardService(clipboardBackend, SeamClipboardGrant.Current)", start, StringComparison.Ordinal);
        Assert.True(install > start, "the dialog confirmer is no longer installed as the grant's inner");
        Assert.True(service > install, "the clipboard service is no longer built on the grant after the install");
        Assert.DoesNotContain("new ClipboardService(clipboardBackend, clipboardConfirmer)", host);
    }

    /// <summary>
    /// What a shipping build may carry of the grant, read from the source. The Release
    /// reflection half of this lives in <c>ShippingBuildGateTests</c> and is compiled out of
    /// a Debug run, so without this a member moved back outside the gate would wait for a
    /// Release run to be caught. Two directions, because the gate can be wrong both ways:
    /// every member that arms, reads or takes a grant sits inside a TESTSEAM region, and
    /// the pass-through sits outside all of them, since it is what every clipboard prompt
    /// goes through in a build users install.
    /// </summary>
    [Fact]
    public void EveryMemberThatArmsReadsOrTakesAGrantIsBehindTheBuildGate_AndThePassThroughIsNot()
    {
        var grant = ShellSource.Load("Clipboard.SeamClipboardGrant.cs");
        var text = grant.Root.SyntaxTree.GetText();

        // The directives survive the parse as trivia; the tree sees the gated code because
        // TESTSEAM is defined for the parse, so the regions have to be read back.
        var directives = grant.Root.DescendantTrivia()
            .Where(t => t.IsKind(SyntaxKind.IfDirectiveTrivia) || t.IsKind(SyntaxKind.EndIfDirectiveTrivia))
            .OrderBy(t => t.SpanStart)
            .ToList();
        var regions = new List<(TextSpan Open, TextSpan Close)>();
        TextSpan? open = null;
        foreach (var t in directives)
        {
            if (t.IsKind(SyntaxKind.IfDirectiveTrivia))
            {
                if (open is not null) Assert.Fail("SeamClipboardGrant.cs nests a conditional region; flatten it so each gate can be read");
                open = t.Span;
            }
            else if (open is not null)
            {
                regions.Add((open.Value, t.Span));
                open = null;
            }
        }
        Assert.True(open is null, "SeamClipboardGrant.cs leaves a #if unclosed");

        bool InsideAGate(SyntaxNode node) => regions.Any(r => node.Span.Start > r.Open.End && node.Span.End < r.Close.Start);
        string GateName(TextSpan directive) => text.GetSubText(directive).ToString().Trim();

        var type = grant.Root.DescendantNodes().OfType<ClassDeclarationSyntax>().Single();
        foreach (var member in type.Members)
        {
            var declared = member switch
            {
                FieldDeclarationSyntax f => f.Declaration.Variables.Select(v => v.Identifier.Text),
                PropertyDeclarationSyntax p => new[] { p.Identifier.Text },
                MethodDeclarationSyntax m => new[] { m.Identifier.Text },
                ConstructorDeclarationSyntax c => new[] { c.Identifier.Text },
                _ => Array.Empty<string>(),
            };
            var name = declared.FirstOrDefault() ?? member.ToString();
            var seamOnly = name is "Arm" or "Disarm" or "IsArmed" or "Grants" or "TryTakePending" or "Answer"
                or "_pending" or "_grants" or "_pendingSurface" or "_expiresAt";
            var passThrough = name is "Current" or "Install" or "ConfirmAsync" or "SeamClipboardGrant" or "_inner";
            Assert.True(seamOnly || passThrough, $"SeamClipboardGrant.{name} is neither known seam-only nor known pass-through; sort it into one");

            if (seamOnly)
            {
                Assert.True(InsideAGate(member), $"SeamClipboardGrant.{name} is outside every '#if TESTSEAM' region, so a shipping build would carry it");
                var region = regions.Single(r => member.Span.Start > r.Open.End && member.Span.End < r.Close.Start);
                Assert.StartsWith("#if TESTSEAM", GateName(region.Open), StringComparison.Ordinal);
            }
            else
            {
                Assert.False(InsideAGate(member), $"SeamClipboardGrant.{name} is inside a '#if TESTSEAM' region, so a build users install would lose the pass-through");
            }
        }
    }

    private static string ReadEmbedded(string suffix)
    {
        var assembly = Assembly.GetExecutingAssembly();
        var name = assembly.GetManifestResourceNames()
            .Single(n => n.EndsWith(suffix, StringComparison.OrdinalIgnoreCase));
        using var stream = assembly.GetManifestResourceStream(name)!;
        using var reader = new System.IO.StreamReader(stream);
        return reader.ReadToEnd();
    }
}

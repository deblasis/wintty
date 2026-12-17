using System;
using System.Linq;
using System.Reflection;
using Ghostty.Tests.Shell;
using Ghostty.Tests.Wiring;
using Microsoft.CodeAnalysis.CSharp.Syntax;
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
        var seam = ShellSource.Load("Testing.TestSeam.cs");
        var op = seam.Case("ExecuteOnUiThreadAsync", "\"clipboard-answer\"");
        SeamBuildGate.AssertInsideTheBuildGate(seam.Root, op.Span, "the clipboard-answer op");

        var first = Assert.IsType<IfStatementSyntax>(op.Statements
            .OfType<BlockSyntax>().SelectMany(block => block.Statements).First());
        Assert.Equal("!_inputAllowed", first.Condition.ToString());
        Assert.Contains("InputEnvVar", first.Statement.ToString());

        var text = op.ToString();
        Assert.Contains("SeamClipboardGrant.Current.Arm()", text);
    }

    [Fact]
    public void TheLogOpReportsGrantsAndPendingWithoutArmingAnything()
    {
        var seam = ShellSource.Load("Testing.TestSeam.cs");
        var op = seam.Case("ExecuteOnUiThreadAsync", "\"clipboard-grants\"");
        SeamBuildGate.AssertInsideTheBuildGate(seam.Root, op.Span, "the clipboard-grants op");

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

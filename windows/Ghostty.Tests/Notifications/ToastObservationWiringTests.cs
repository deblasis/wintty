using System.Linq;
using System.Reflection;
using Ghostty.Tests.Shell;
using Ghostty.Tests.Wiring;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Xunit;

namespace Ghostty.Tests.Notifications;

/// <summary>
/// The notification observer seam records what Wintty's own toast sink accepts, and nothing is exposed
/// unless the TESTSEAM build gate and its session token are armed. These are wiring pins: the shell
/// assembly cannot load into this test host, so the source is the evidence, while the hosted seam run
/// proves the real WinAppSDK show path.
/// </summary>
public class ToastObservationWiringTests
{
    [Fact]
    public void ShowRecordsEveryAcceptedToastAndEveryFailureAroundTheWinAppSdkCall()
    {
        var show = CSharpSourceText.Member(ReadEmbedded("AppNotificationToastNotifier.cs"),
            "public void Show(ToastRequest request)");

        var push = CSharpSourceText.RequireIndex(
            show, "AppNotificationManager.Default.Show(notification);",
            "the notifier no longer hands the built toast to WinAppSDK");
        var shown = CSharpSourceText.RequireIndex(
            show, "ToastObservation.RecordShown(request.Title, request.Body, request.SurfaceKey);",
            "the notifier no longer records an accepted toast");
        var caught = CSharpSourceText.RequireIndex(
            show, "catch (Exception ex)",
            "the notifier no longer catches WinAppSDK refusals");
        var failed = CSharpSourceText.RequireIndex(
            show, "ToastObservation.RecordFailure(ex.Message);",
            "the notifier no longer records the refusal reason");

        Assert.True(push < shown, "the toast is recorded only after WinAppSDK accepts it");
        Assert.True(shown < caught, "the success record stays in the try block");
        Assert.True(caught < failed, "the failure record stays in the catch block");
    }

    [Fact]
    public void TheSeamNotificationOpsAreWiredInsideTheBuildGateAndOnlyTheControlUsesTheInputOptIn()
    {
        var seam = ShellSource.Load("Testing.TestSeam.cs");
        var start = seam.Method("Start");
        Assert.Single(start.CallsEndingWith("ToastObservation.Enable"));
        Assert.Contains("ToastObservation.Enable", start.Body!.ToString());

        var control = seam.Case("ExecuteOnUiThreadAsync", "\"notification-control\"");
        SeamBuildGate.AssertInsideTheBuildGate(seam.Root, control.Span, "the notification-control op");
        var first = Assert.IsType<IfStatementSyntax>(control.Statements
            .OfType<BlockSyntax>().SelectMany(block => block.Statements).First());
        Assert.Equal("!_inputAllowed", first.Condition.ToString());
        Assert.Contains("InputEnvVar", first.Statement.ToString());
        Assert.Contains("AppNotificationToastNotifier", control.ToString());

        var log = seam.Case("ExecuteOnUiThreadAsync", "\"notification-log\"");
        SeamBuildGate.AssertInsideTheBuildGate(seam.Root, log.Span, "the notification-log op");
        Assert.Contains("ToastObservation.Read", log.ToString());

        var info = seam.Case("ExecuteOnUiThreadAsync", "\"notification-info\"");
        SeamBuildGate.AssertInsideTheBuildGate(seam.Root, info.Span, "the notification-info op");
        Assert.Contains("ToastObservation", info.ToString());
    }

    [Fact]
    public void TheToastObservationLedgerKeepsTheMethodsTheSeamReadsAndTheNotifierWrites()
    {
        var ledger = ShellSource.Load("Notifications.ToastObservation.cs");
        Assert.NotNull(ledger.Method("Enable"));
        Assert.NotNull(ledger.Method("RecordShown"));
        Assert.NotNull(ledger.Method("RecordFailure"));
        Assert.NotNull(ledger.Method("Read"));
        var read = ledger.Method("Read").ToString();
        Assert.Contains("entry.Id > afterId", read);
        Assert.Contains("problem.Id > afterId", read);
    }

    private static string ReadEmbedded(string suffix)
    {
        var assembly = Assembly.GetExecutingAssembly();
        var name = assembly.GetManifestResourceNames()
            .Single(n => n.EndsWith(suffix, System.StringComparison.OrdinalIgnoreCase));
        using var stream = assembly.GetManifestResourceStream(name)!;
        using var reader = new System.IO.StreamReader(stream);
        return reader.ReadToEnd();
    }
}

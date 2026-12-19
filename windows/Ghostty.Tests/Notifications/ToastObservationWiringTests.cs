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

        // The three ops live in their own module, one whole-file TESTSEAM
        // region; the host hands it the input opt-in at registration.
        var ops = ShellSource.Load("Testing.TestSeamNotificationOps.cs");

        var control = ops.Method("Control");
        SeamBuildGate.AssertInsideTheBuildGate(ops.Root, control.Span, "the notification-control op");
        var first = Assert.IsType<IfStatementSyntax>(control.Body!.Statements[0]);
        Assert.Equal("!inputAllowed", first.Condition.ToString());
        Assert.Contains("InputEnvVar", first.Statement.ToString());
        Assert.Contains("AppNotificationToastNotifier", control.ToString());

        var log = ops.Method("Log");
        SeamBuildGate.AssertInsideTheBuildGate(ops.Root, log.Span, "the notification-log op");
        Assert.Contains("ToastObservation.Read", log.ToString());

        var info = ops.Method("Info");
        SeamBuildGate.AssertInsideTheBuildGate(ops.Root, info.Span, "the notification-info op");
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

#if TESTSEAM
    /// <summary>
    /// A pane looping OSC 9 can reach the toast sink without bound; the ledger of what the
    /// sink accepted must not grow with it. The cap keeps the newest entries and evicts the
    /// oldest, so a reader still sees the recent past and never the whole flood.
    /// </summary>
    [Fact]
    public void TheRecordedToastsAreCappedAndTheOldestIsEvicted()
    {
        const int cap = 256;
        var total = cap + 25;

        Ghostty.Notifications.ToastObservation.Enable();
        for (var i = 1; i <= total; i++)
        {
            Ghostty.Notifications.ToastObservation.RecordShown(
                $"title-{i}", $"body-{i}", $"surface-{i}");
        }

        var snapshot = Ghostty.Notifications.ToastObservation.Read(0);

        Assert.Equal(cap, snapshot.Entries.Count);
        Assert.Equal(total - cap + 1, snapshot.Entries[0].Id);
        Assert.Equal($"title-{total - cap + 1}", snapshot.Entries[0].Title);
        Assert.Equal(total, snapshot.Entries[^1].Id);
    }

    [Fact]
    public void TheRecordedFailuresAreCappedAndTheOldestIsEvicted()
    {
        const int cap = 256;
        var total = cap + 25;

        Ghostty.Notifications.ToastObservation.Enable();
        for (var i = 1; i <= total; i++)
        {
            Ghostty.Notifications.ToastObservation.RecordFailure($"reason-{i}");
        }

        var snapshot = Ghostty.Notifications.ToastObservation.Read(0);

        Assert.Equal(cap, snapshot.Problems.Count);
        Assert.Equal(total - cap + 1, snapshot.Problems[0].Id);
        Assert.Equal(total, snapshot.Problems[^1].Id);
    }
#endif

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

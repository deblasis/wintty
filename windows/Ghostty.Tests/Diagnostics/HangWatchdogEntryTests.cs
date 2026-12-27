using System;
using System.Globalization;
using System.Linq;
using Ghostty.Core.Diagnostics;
using Xunit;

namespace Ghostty.Tests.Diagnostics;

/// <summary>
/// The watchdog's crash.log entry has to name the pair on its own: the
/// UI thread and what every other thread was doing when the dump was
/// taken. The incident's post-mortem started from a minidump that needed
/// symbols to read; the log beside it said only that 20 s had passed.
/// These pin what the entry carries, composed with no process, no file
/// and no hung thread.
/// </summary>
public class HangWatchdogEntryTests
{
    private static readonly DateTimeOffset At =
        new(2026, 12, 20, 9, 30, 0, TimeSpan.Zero);

    private static readonly HangThreadState[] Threads =
    {
        new(4242, "Wait", "Unknown"),      // the UI thread, parked in an SRW lock (WaitOnAddress)
        new(5100, "Wait", "UserRequest"),
        new(5101, "Running", "-"),
    };

    [Fact]
    public void EntryNamesTheUIThreadAndItsSilence()
    {
        var entry = HangStallEntry.Build(
            At, TimeSpan.FromSeconds(47), uiThreadId: 4242, lastHeartbeatTick: 987654,
            dumpSummary: "capturing C:/hangs/x.dmp (triage dump)",
            threads: Threads);

        Assert.Contains("ui-thread 4242", entry, StringComparison.Ordinal);
        Assert.Contains("stalled-for 47s", entry, StringComparison.Ordinal);
        Assert.Contains("last-heartbeat-tick 987654", entry, StringComparison.Ordinal);
        Assert.Contains("threads 3", entry, StringComparison.Ordinal);
    }

    [Fact]
    public void EntryCarriesOneLinePerThreadWithTheUIThreadFirst()
    {
        var entry = HangStallEntry.Build(
            At, TimeSpan.FromSeconds(47), uiThreadId: 4242, lastHeartbeatTick: 1,
            dumpSummary: "no dump", threads: Threads);

        var lines = entry.Split('\n').Where(l => l.StartsWith("thread ", StringComparison.Ordinal)).ToList();
        Assert.Equal(3, lines.Count);
        // The UI thread leads the list so a reader finds it without hunting.
        Assert.StartsWith("thread os=4242 state=Wait wait=Unknown", lines[0], StringComparison.Ordinal);
        Assert.Contains("thread os=5101 state=Running wait=-", entry, StringComparison.Ordinal);
    }

    [Fact]
    public void EntryKeepsTheMarkerLineTheLaunchNoticeParses()
    {
        // The launch notice reads the marker line's timestamp and ignores
        // the rest; the new lines are added after it, never folded into
        // it, so the existing parser must keep resolving this entry.
        var entry = HangStallEntry.Build(
            At, TimeSpan.FromSeconds(47), uiThreadId: 4242, lastHeartbeatTick: 1,
            dumpSummary: "capturing x", threads: Threads);

        var outcome = HangEvidenceStartup.Resolve(
            entry, lastLaunch: At.AddMinutes(-1), currentLaunch: At.AddHours(1));
        Assert.True(outcome.Notify);
        Assert.Equal(At, outcome.NewestStall);

        // And a thread line is not a stall entry of its own: it carries no
        // timestamp, so the reader passes over it.
        Assert.DoesNotContain(HangEvidenceStartup.StallMarker, string.Join('\n',
            entry.Split('\n').Where(l => l.StartsWith("thread ", StringComparison.Ordinal))),
            StringComparison.Ordinal);
    }

    [Fact]
    public void VisibleLineResolvesAsAStallEntryAndItsThreadLinesDoNot()
    {
        // The visible-threshold line the shell writes when it tells the
        // user (HangWatchdog.Surface). It carries the marker so the next
        // launch's notice fires for a stall whose FIRST entry never
        // landed (a full disk at 20 s that freed up by 45 s); its
        // timestamp must lead the line for the reader to parse it, and
        // the thread rows under it must not be mistaken for entries.
        const string visible =
            "2026-12-20T09:30:45.0000000+00:00 [UI-THREAD STALL] visible: " +
            "UI thread os=4242 state=Wait wait=Unknown after 45s; telling the user\n" +
            "thread os=4242 state=Wait wait=Unknown\n" +
            "thread os=5100 state=Wait wait=UserRequest\n\n";

        var outcome = HangEvidenceStartup.Resolve(visible, lastLaunch: At.AddMinutes(-1), currentLaunch: At.AddHours(1));
        Assert.True(outcome.Notify);
        Assert.Equal(At.AddSeconds(45), outcome.NewestStall);

        // Alone, a thread row is nothing to report.
        Assert.False(HangEvidenceStartup.Resolve(
            "thread os=4242 state=Wait wait=Unknown\n", At.AddMinutes(-1), At.AddHours(1)).Notify);

        // And the visible line does not hide the older record entry
        // beside it: the reader reports the NEWEST, which is the visible
        // crossing, and still finds the record entry when that is the
        // only one in the window.
        var record = HangStallEntry.Build(
            At.AddSeconds(-5), TimeSpan.FromSeconds(21), uiThreadId: 4242, lastHeartbeatTick: 1,
            dumpSummary: "capturing x", threads: Threads);
        Assert.Equal(At.AddSeconds(45), HangEvidenceStartup.Resolve(
            record + visible, lastLaunch: At.AddMinutes(-1), currentLaunch: At.AddHours(1)).NewestStall);
        Assert.Equal(At.AddSeconds(-5), HangEvidenceStartup.Resolve(
            record, lastLaunch: At.AddMinutes(-1), currentLaunch: At.AddHours(1)).NewestStall);
    }
    [Fact]
    public void ThreadLineRendersRunningWithoutAWaitReason()
    {
        // A running thread has no wait reason (ProcessThread.WaitReason
        // throws for it); the line says so rather than inventing one.
        Assert.Equal("os=7 state=Running wait=-", new HangThreadState(7, "Running", "-").ToString());
    }
}

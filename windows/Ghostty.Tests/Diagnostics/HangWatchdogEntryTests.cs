using System;
using System.Globalization;
using System.Linq;
using System.Runtime.InteropServices;
using System.Threading;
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
    public void SnapshotPutsTheCallingThreadFirstAndNamesTheUiRow()
    {
        // The entry's first thread row is read as the UI thread's, so the
        // snapshot's order is part of the entry's meaning. This is the
        // real Process.Threads walk on this test process, not a fixture.
        var ui = (int)GetCurrentThreadId();
        var threads = HangThreadSnapshot.Capture(ui);

        Assert.NotEmpty(threads);
        Assert.Equal(ui, threads[0].OsId);
        Assert.Equal("Running", threads[0].State);
        Assert.Equal("-", threads[0].WaitReason);
        // Every other thread sorted by id, none before the caller.
        for (var i = 2; i < threads.Count; i++)
        {
            Assert.True(threads[i - 1].OsId < threads[i].OsId, "rows past the first are ascending by os id");
            Assert.NotEqual(ui, threads[i].OsId);
        }
    }

    [Fact]
    public void SnapshotOfTheIdleThreadSortsItFirst()
    {
        // The sentinel 0 means "no thread to put first": every row is a
        // real thread, ascending, and no row carries the id 0.
        var threads = HangThreadSnapshot.Capture(0);

        Assert.NotEmpty(threads);
        Assert.All(threads, t => Assert.NotEqual(0, t.OsId));
        for (var i = 1; i < threads.Count; i++)
        {
            Assert.True(threads[i - 1].OsId < threads[i].OsId, "ascending by os id");
        }
    }

    [Fact]
    public void AThreadThatHasExitedLeavesNoRow()
    {
        // The OS id is read FROM the thread while it is alive, because
        // the rows carry OS ids and the thread object will not answer
        // once it has exited.
        var ready = new ManualResetEventSlim();
        var release = new ManualResetEventSlim();
        int osId = 0;
        var shortLived = new Thread(() => { osId = unchecked((int)GetCurrentThreadId()); ready.Set(); release.Wait(); })
        { IsBackground = true, Name = "short-lived" };
        shortLived.Start();
        Assert.True(ready.Wait(TimeSpan.FromSeconds(5)));
        Assert.NotEqual(0, Volatile.Read(ref osId));
        release.Set();
        Assert.True(shortLived.Join(TimeSpan.FromSeconds(5)));

        var threads = HangThreadSnapshot.Capture(0);
        // The kernel has no such thread in this process any more, so the
        // walk must not carry a row for it.
        Assert.DoesNotContain(threads, t => t.OsId == osId);
    }

    [Fact]
    public void EntryAndVisibleLineEachEndTheRecordWithABlankLine()
    {
        // crash.log records are separated by a blank line; the tail
        // reader and the next launch's notice both rely on it.
        var entry = HangStallEntry.Build(At, TimeSpan.FromSeconds(46), 4242, 777, "capturing x", Threads);
        Assert.EndsWith("\n\n", entry);

        var visible = HangStallEntry.BuildVisible(At, TimeSpan.FromSeconds(46), Threads);
        Assert.StartsWith(At.ToString("O", CultureInfo.InvariantCulture) + " ", visible);
        Assert.Contains(HangEvidenceStartup.StallMarker, visible);
        Assert.Contains("visible:", visible);
        Assert.Contains("UI thread os=4242 state=Wait wait=Unknown", visible);
        Assert.Contains("after 46s", visible);
        Assert.EndsWith("\n", visible);
        Assert.EndsWith("\n\n", visible + "\n");
    }

    [Fact]
    public void VisibleLineWithNoThreadsStillNamesTheUiRow()
    {
        // A process the watchdog cannot walk still gets its line; the
        // row says so rather than inventing a thread.
        var visible = HangStallEntry.BuildVisible(At, TimeSpan.FromSeconds(46), Array.Empty<HangThreadState>());
        Assert.Contains("UI thread os=? state=? wait=? after 46s", visible);
    }

    [Fact]
    public void ThreadLineRendersRunningWithoutAWaitReason()
    {
        // A running thread has no wait reason (ProcessThread.WaitReason
        // throws for it); the line says so rather than inventing one.
        Assert.Equal("os=7 state=Running wait=-", new HangThreadState(7, "Running", "-").ToString());
    }

    // The rows carry OS thread ids, the same id the shell captures at arm
    // time with this call. Declared here rather than shared: the shell's
    // is private, and Core has no business knowing how a platform names a
    // thread.
    [DllImport("kernel32.dll")]
    private static extern uint GetCurrentThreadId();

}

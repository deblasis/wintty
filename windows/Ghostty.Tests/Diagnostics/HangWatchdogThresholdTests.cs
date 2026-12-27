using System;
using System.Threading;
using Ghostty.Core.Diagnostics;
using Xunit;

namespace Ghostty.Tests.Diagnostics;

/// <summary>
/// The second threshold: past it the watchdog tells the user without
/// the UI thread, exactly once, and kills nothing. The incident's
/// watchdog fired at 20 s exactly as designed and could do nothing
/// beyond a log line; a terminal's children die with the process, so
/// the guard's whole contract is "visible, never lethal".
/// </summary>
public class HangWatchdogThresholdTests
{
    [Fact]
    public void VisibleThresholdDefaultsToFortyFiveSecondsAfterTheStallThreshold()
    {
        Assert.Equal(TimeSpan.FromSeconds(20), HangWatchdogCore.StallThreshold);
        Assert.Equal(TimeSpan.FromSeconds(45), HangWatchdogCore.VisibleThreshold);
    }

    [Fact]
    public void CrossingTheVisibleThresholdSurfacesExactlyOnce()
    {
        var tracker = new HangStallTracker();
        // No sleeping to a threshold: the elapsed time is fed in.
        Assert.Equal(HangStallAction.None, tracker.Observe(TimeSpan.FromSeconds(19)));
        Assert.Equal(HangStallAction.Record, tracker.Observe(TimeSpan.FromSeconds(21)));
        Assert.Equal(HangStallAction.None, tracker.Observe(TimeSpan.FromSeconds(30)));

        // 45 s crossed: the surface action, once...
        Assert.Equal(HangStallAction.Surface, tracker.Observe(TimeSpan.FromSeconds(45)));
        // ...and never again, however long the window stays frozen.
        Assert.Equal(HangStallAction.None, tracker.Observe(TimeSpan.FromSeconds(95)));
        Assert.Equal(HangStallAction.None, tracker.Observe(TimeSpan.FromSeconds(1000)));
    }

    [Fact]
    public void AJumpPastBothThresholdsAtOnceRecordsAndSurfacesInOneStep()
    {
        // A watch thread that slept through the whole window (a loaded
        // machine) must not lose the record to the surface, or the
        // surface to the record.
        var tracker = new HangStallTracker();
        Assert.Equal(
            HangStallAction.Record | HangStallAction.Surface,
            tracker.Observe(TimeSpan.FromSeconds(50)));
        Assert.Equal(HangStallAction.None, tracker.Observe(TimeSpan.FromSeconds(60)));
    }

    [Fact]
    public void ARecoveredUIThreadRearmsTheRecordHalf()
    {
        // The heartbeat moved: the next stall is a new stall and must be
        // recorded again. The surfaced flag stays -- one window per
        // process is the contract, and a second toast is noise.
        var tracker = new HangStallTracker();
        tracker.Observe(TimeSpan.FromSeconds(21));
        Assert.Equal(HangStallAction.None, tracker.Observe(TimeSpan.FromSeconds(1)));
        Assert.Equal(HangStallAction.Record, tracker.Observe(TimeSpan.FromSeconds(25)));
    }

    [Fact]
    public void SurfacingNeverKillsInterruptsOrExitsTheProcess()
    {
        // A stand-in for the UI thread, parked in a wait the watchdog
        // must leave alone. Interrupt would raise on it; a kill would
        // take this test process down with it.
        var parked = new ManualResetEventSlim();
        var uiStandIn = new Thread(() => parked.Wait()) { IsBackground = true, Name = "ui-stand-in" };
        uiStandIn.Start();

        var tracker = new HangStallTracker();
        var raised = 0;
        tracker.Surfaced += _ => Interlocked.Increment(ref raised);
        tracker.Observe(TimeSpan.FromSeconds(60));
        tracker.Observe(TimeSpan.FromSeconds(120));

        Assert.Equal(1, Volatile.Read(ref raised));
        Assert.True(uiStandIn.IsAlive);
        // Still parked in its wait: an Interrupt would have raised on it
        // and ended it, a Suspend would read Suspended, a stop Aborted.
        Assert.Equal(ThreadState.WaitSleepJoin | ThreadState.Background, uiStandIn.ThreadState);
        // The process is this test's; reaching this line is the proof.
        Assert.False(Environment.HasShutdownStarted);
        parked.Set();
    }

    [Fact]
    public void SurfacedCarriesTheStallDuration()
    {
        var tracker = new HangStallTracker();
        TimeSpan? seen = null;
        tracker.Surfaced += d => seen = d;
        tracker.Observe(TimeSpan.FromSeconds(61));
        Assert.Equal(TimeSpan.FromSeconds(61), seen);
    }
}

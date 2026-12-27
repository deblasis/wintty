using System;
using System.Threading;
using Ghostty.Core.Diagnostics;
using Xunit;

namespace Ghostty.Tests.Diagnostics;

/// <summary>
/// The second threshold: past it the watchdog tells the user without
/// the UI thread, once per stall, and kills nothing. The incident's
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
        // recorded again.
        var tracker = new HangStallTracker();
        tracker.Observe(TimeSpan.FromSeconds(21));
        Assert.Equal(HangStallAction.None, tracker.Observe(TimeSpan.FromSeconds(1)));
        Assert.Equal(HangStallAction.Record, tracker.Observe(TimeSpan.FromSeconds(25)));
    }

    [Fact]
    public void ASecondStallAfterASurfacedOneSurfacesAgain()
    {
        // The incident's shape: the UI thread froze past the visible
        // threshold, recovered, then froze again. The second freeze is a
        // new stall and the user is told again -- a watchdog that went
        // quiet after its first announcement left that window frozen
        // with nothing on screen.
        var tracker = new HangStallTracker();
        var raised = new System.Collections.Generic.List<TimeSpan>();
        tracker.Surfaced += raised.Add;

        // First stall: record at the stall threshold, surface at the
        // visible one, nothing more while the heartbeat stays still.
        Assert.Equal(HangStallAction.Record, tracker.Observe(TimeSpan.FromSeconds(21)));
        Assert.Equal(HangStallAction.None, tracker.Observe(TimeSpan.FromSeconds(25)));
        Assert.Equal(HangStallAction.Surface, tracker.Observe(TimeSpan.FromSeconds(46)));
        Assert.Equal(HangStallAction.None, tracker.Observe(TimeSpan.FromSeconds(95)));

        // The heartbeat moved: both halves re-arm...
        Assert.Equal(HangStallAction.None, tracker.Observe(TimeSpan.FromSeconds(1)));

        // ...so the second stall records AND surfaces again, each once.
        Assert.Equal(HangStallAction.Record, tracker.Observe(TimeSpan.FromSeconds(21)));
        Assert.Equal(HangStallAction.None, tracker.Observe(TimeSpan.FromSeconds(25)));
        Assert.Equal(HangStallAction.Surface, tracker.Observe(TimeSpan.FromSeconds(46)));
        Assert.Equal(HangStallAction.None, tracker.Observe(TimeSpan.FromSeconds(95)));
        Assert.Equal(new[] { TimeSpan.FromSeconds(46), TimeSpan.FromSeconds(46) }, raised);
    }

    [Fact]
    public void SurfacedLeavesAParkedUIThreadAlone()
    {
        // A stand-in for the UI thread, parked in a wait the watchdog
        // must leave alone. Interrupt would raise on it; a kill would
        // take this test process down with it. This pins the TRACKER's
        // half of "never lethal" (what the type does to a live thread on
        // its own); the shell's half -- that every throwing call on that
        // path is wrapped -- is pinned where those calls live, in
        // DiagnosticsWiringTests.
        // A KERNEL event, not ManualResetEventSlim: the slim one spins
        // before it parks, and the spin phase reports WaitSleepJoin for a
        // moment and then plain Background again, so a wait on that state
        // can return before the thread has actually parked (measured: 589
        // flaky reads in 3000 with the slim event, 0 with this one).
        using var parked = new ManualResetEvent(false);
        var uiStandIn = new Thread(() => parked.WaitOne()) { IsBackground = true, Name = "ui-stand-in" };
        uiStandIn.Start();
        // The stand-in must be IN its wait before the watchdog looks, or
        // its state legitimately reads as still starting up. Thread.Start
        // returns before the thread has reached the park. WaitOne on a
        // kernel handle goes straight to the park, so the state is stable
        // once it reads WaitSleepJoin.
        Assert.True(
            SpinWait.SpinUntil(
                () => (uiStandIn.ThreadState & ThreadState.WaitSleepJoin) != 0,
                TimeSpan.FromSeconds(5)),
            $"the stand-in never parked; state was {uiStandIn.ThreadState}");

        // Released on EVERY exit, a failed assertion included: left
        // parked, the stand-in thread outlives the test for the host's
        // life (round 3, WD-SEC-3-3: `Join(500)` timed out after Dispose).
        try
        {
            var tracker = new HangStallTracker();
            var raised = 0;
            tracker.Surfaced += _ => Interlocked.Increment(ref raised);
            tracker.Observe(TimeSpan.FromSeconds(60));
            tracker.Observe(TimeSpan.FromSeconds(120));

            Assert.Equal(1, Volatile.Read(ref raised));
            Assert.True(uiStandIn.IsAlive);
            // Still parked in its wait: an Interrupt would have raised on
            // it and ended it, a Suspend would read Suspended, a stop
            // Aborted.
            Assert.Equal(ThreadState.WaitSleepJoin | ThreadState.Background, uiStandIn.ThreadState);
            // The process is this test's; reaching this line is the proof.
            Assert.False(Environment.HasShutdownStarted);
        }
        finally
        {
            parked.Set();
            Assert.True(uiStandIn.Join(TimeSpan.FromSeconds(5)), "the stand-in did not leave its wait");
        }
    }

    [Fact]
    public void TheSameStallRecordsAndSurfacesOnceHoweverLongItLasts()
    {
        // One stall, long past the visible threshold: the same stacks
        // dumped twice help nobody, so neither half repeats while the
        // heartbeat stays still. (A moved heartbeat is the other test.)
        var tracker = new HangStallTracker();
        var raised = 0;
        tracker.Surfaced += _ => Interlocked.Increment(ref raised);
        Assert.Equal(HangStallAction.Record | HangStallAction.Surface, tracker.Observe(TimeSpan.FromSeconds(50)));
        for (var s = 60; s <= 600; s += 10)
        {
            Assert.Equal(HangStallAction.None, tracker.Observe(TimeSpan.FromSeconds(s)));
        }
        Assert.Equal(1, Volatile.Read(ref raised));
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

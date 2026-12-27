using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.Linq;
using System.Text;

namespace Ghostty.Core.Diagnostics;

/// <summary>
/// The hang watchdog's decisions, with no dispatcher, no Win32 and no
/// clock of its own: which threshold a silent UI thread has crossed,
/// what the crash.log entry says about it, and how often the world is
/// told. The shell's <c>HangWatchdog</c> owns the heartbeat, the dump
/// and the toast; everything that can be tested without a hung window
/// lives here.
/// </summary>
public static class HangWatchdogCore
{
    /// <summary>How long the UI thread must be silent before this is a
    /// stall worth recording. Long enough that any legitimate long
    /// operation on a dispatcher frame (a synchronous dialog pump, a
    /// slow layout) is not mistaken for one.</summary>
    public static readonly TimeSpan StallThreshold = TimeSpan.FromSeconds(20);

    /// <summary>How long the UI thread must be silent before the user is
    /// told, by a path that does not run on the UI thread. Past the
    /// record threshold the log and the dump already exist; this second
    /// line is what the incident lacked, when the watchdog fired at 20 s
    /// exactly as designed and the window sat frozen with nothing on
    /// screen. Long enough that a slow-but-alive launch is not announced
    /// as a hang; short enough that 25 s of "not responding" is not an
    /// hour.</summary>
    public static readonly TimeSpan VisibleThreshold = TimeSpan.FromSeconds(45);

    /// <summary>How often the background thread samples the heartbeat.
    /// Two samples per threshold so a stall is caught within ~1.5x the
    /// threshold.</summary>
    public static readonly TimeSpan SampleInterval = TimeSpan.FromSeconds(10);
}

/// <summary>What the watchdog owes the world after one observation.</summary>
[Flags]
public enum HangStallAction
{
    /// <summary>Nothing new.</summary>
    None = 0,

    /// <summary>Append the stall entry and capture the minidump.</summary>
    Record = 1,

    /// <summary>Tell the user without the UI thread: once per stall, so
    /// a window that froze, recovered and froze again is announced
    /// again.</summary>
    Surface = 2,
}

/// <summary>
/// The watchdog's two thresholds as one state machine, so "exactly
/// once" is a property of the type rather than of a loop body, and so
/// the thresholds cannot drift apart. Fed one observation per sample;
/// never kills, interrupts or exits anything: a terminal's children die
/// with the process, so this type's whole contract is "visible, never
/// lethal".
/// </summary>
public sealed class HangStallTracker
{
    private bool _recorded;
    private bool _surfaced;

    /// <summary>
    /// Raised on the thread that observes the threshold -- the watchdog
    /// thread, never the UI thread, which is frozen by definition. Once
    /// per stall: the handler must not need the UI thread. Carries how
    /// long the UI thread has been silent.
    /// </summary>
    public event Action<TimeSpan>? Surfaced;

    /// <summary>Nothing recorded yet: the stall window has not elapsed,
    /// or the heartbeat moved since the last look.</summary>
    public bool Clean => !_recorded;

    /// <summary>
    /// Feed the watchdog one observation: <paramref name="elapsed"/> is
    /// how long the heartbeat has been silent. The result says which
    /// thresholds THIS call crossed for the first time, so the caller
    /// acts on it and nothing else: a second sample past the record
    /// threshold returns <see cref="HangStallAction.None"/> and a dump
    /// is never taken twice. A heartbeat that moved again is the
    /// caller's to detect and to report as a small <paramref name="elapsed"/>,
    /// which re-arms BOTH halves: the next stall is a new stall, and
    /// gets its own dump and its own toast. A user who waited out one
    /// freeze, saw the window recover and hit another is owed the
    /// announcement again.
    /// </summary>
    public HangStallAction Observe(TimeSpan elapsed)
    {
        if (elapsed < HangWatchdogCore.StallThreshold)
        {
            _recorded = false;
            _surfaced = false;
            return HangStallAction.None;
        }

        var action = HangStallAction.None;
        if (!_recorded)
        {
            _recorded = true;
            action |= HangStallAction.Record;
        }
        if (elapsed >= HangWatchdogCore.VisibleThreshold && !_surfaced)
        {
            _surfaced = true;
            action |= HangStallAction.Surface;
            // Raised here, on the observing thread, before the caller
            // runs the record half's dump: the dump can take seconds,
            // and the user should hear about the freeze first.
            Surfaced?.Invoke(elapsed);
        }
        return action;
    }
}

/// <summary>
/// One other thread as the watchdog can see it without suspending it:
/// its OS id, its kernel state and, when waiting, why. Managed
/// <see cref="System.Threading.Thread.ThreadState"/> is deliberately not
/// the source: it cannot see a native wait. Measured on this machine
/// (net10, Windows 11): a thread parked in <c>Monitor.Enter</c>,
/// <c>SemaphoreSlim.Wait</c>, <c>Join</c> or <c>Sleep</c> reads
/// <c>WaitSleepJoin</c>, but one parked in <c>AcquireSRWLockExclusive</c>
/// -- the incident's primitive, a <c>WaitOnAddress</c> underneath --
/// still reads plain <c>Background</c>, as if it were running. The
/// kernel's own row does not have that blind spot.
/// </summary>
public readonly record struct HangThreadState(int OsId, string State, string WaitReason)
{
    public override string ToString() =>
        $"os={OsId.ToString(CultureInfo.InvariantCulture)} state={State} wait={WaitReason}";
}

/// <summary>
/// The crash.log entry a stall writes, composed from facts the caller
/// supplies so the composition is testable with no process, no file and
/// no hung thread. The first line is the marker line the launch notice
/// parses (<see cref="HangEvidenceStartup"/>); everything after it is
/// free text that reader ignores by design, so these lines are added
/// after the marker and never folded into it.
/// </summary>
public static class HangStallEntry
{
    /// <summary>The label on the per-thread lines, so a reader and a
    /// test can find them without parsing sentences.</summary>
    public const string ThreadLinePrefix = "thread";

    /// <summary>
    /// The whole entry: marker line, the one-sentence summary the
    /// existing reader expects, the UI-thread line (carrying how many
    /// threads the process has), and one line per thread in
    /// <paramref name="threads"/>. What this can and cannot
    /// name: the UI thread's id and the kernel state of every thread are
    /// facts; which thread owns a lock is not, because an SRW lock and
    /// a WaitOnAddress park have no in-process owner query, and the
    /// incident's was a self-wait with no other owner at all.
    /// </summary>
    public static string Build(
        DateTimeOffset at,
        TimeSpan stalledFor,
        int uiThreadId,
        long lastHeartbeatTick,
        string dumpSummary,
        IReadOnlyList<HangThreadState> threads)
    {
        var b = new StringBuilder(256 + threads.Count * 64);
        var seconds = ((int)stalledFor.TotalSeconds).ToString(CultureInfo.InvariantCulture);
        b.Append(at.ToString("O", CultureInfo.InvariantCulture)).Append(' ')
         .Append(HangEvidenceStartup.StallMarker).Append('\n');
        b.Append("The UI thread has not pumped for ").Append(seconds)
         .Append("s; ").Append(dumpSummary).Append('\n');
        b.Append("ui-thread ").Append(uiThreadId.ToString(CultureInfo.InvariantCulture))
         .Append(" stalled-for ").Append(seconds)
         .Append("s last-heartbeat-tick ")
         .Append(lastHeartbeatTick.ToString(CultureInfo.InvariantCulture))
         .Append(" threads ").Append(threads.Count.ToString(CultureInfo.InvariantCulture)).Append('\n');
        foreach (var t in threads)
        {
            b.Append(ThreadLinePrefix).Append(' ').Append(t.ToString()).Append('\n');
        }
        b.Append('\n');
        return b.ToString();
    }

    /// <summary>The label on the line that says the user was told, so a
    /// reader and a test can find it without parsing sentences.</summary>
    public const string VisibleMarker = "visible:";

    /// <summary>
    /// The crash.log line that says the user was told about a stall:
    /// the marker the next launch reads, then the UI thread's row and
    /// how long it had been silent. One row, one line: the full
    /// per-thread list already went to the log with the record. The UI
    /// row is <paramref name="threads"/>[0] by the snapshot's contract
    /// (the caller's thread sorts first); an empty snapshot, which a
    /// process with no thread access can produce, still gets its line.
    /// Composed here, in Core, so the shell that writes it and the test
    /// that reads it cannot drift apart in spelling.
    /// </summary>
    public static string BuildVisible(
        DateTimeOffset at,
        TimeSpan stalledFor,
        IReadOnlyList<HangThreadState> threads)
    {
        var uiRow = threads.Count > 0 ? threads[0].ToString() : "os=? state=? wait=?";
        return at.ToString("O", CultureInfo.InvariantCulture) + ' '
             + HangEvidenceStartup.StallMarker + ' ' + VisibleMarker + ' '
             + "UI thread " + uiRow
             + " after " + ((int)stalledFor.TotalSeconds).ToString(CultureInfo.InvariantCulture)
             + "s; telling the user\n";
    }
}

/// <summary>
/// Reads every thread of this process as the kernel reports it.  One
/// <see cref="Process.Threads"/> snapshot is a system-wide thread walk
/// (measured at ~29 ms for 48 threads on this machine), so it is taken
/// once per stall and never on the heartbeat path.
/// </summary>
public static class HangThreadSnapshot
{
    /// <summary>
    /// Every thread, the UI thread first, then the rest by OS id. A
    /// thread that is running has no wait reason and reads
    /// <c>wait=-</c>; one that has already exited is simply absent. The
    /// UI thread is matched on its OS id, captured at arm time.
    /// </summary>
    public static List<HangThreadState> Capture(int uiOsThreadId)
    {
        var rows = new List<HangThreadState>();
        Process process;
        try { process = Process.GetCurrentProcess(); }
        catch { return rows; }
        using (process)
        {
            ProcessThread[] threads;
            try { threads = process.Threads.Cast<ProcessThread>().ToArray(); }
            catch { return rows; }

            foreach (var t in threads)
            {
                int osId;
                string state, reason;
                try { osId = t.Id; } catch { continue; }
                try { state = t.ThreadState.ToString(); }
                catch { state = "?"; }
                try { reason = t.WaitReason.ToString(); }
                // The documented shape for a thread that is not waiting.
                catch (InvalidOperationException) { reason = "-"; }
                catch { reason = "?"; }
                rows.Add(new HangThreadState(osId, state, reason));
            }
        }

        rows.Sort((x, y) => x.OsId == uiOsThreadId ? -1
            : y.OsId == uiOsThreadId ? 1
            : x.OsId.CompareTo(y.OsId));
        return rows;
    }
}

using System;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Threading;
using Ghostty.Core.Diagnostics;
using Microsoft.UI.Dispatching;

namespace Ghostty.Diagnostics;

/// <summary>
/// Detects a stalled UI thread, leaves evidence behind, and -- past a
/// second threshold -- tells the user without the UI thread (#1033).
///
/// When the UI thread blocks on a native lock or a full mailbox queue
/// (the #1036 class), the window goes "not responding" forever and the
/// app writes nothing: the unhandled-exception handlers never run for a
/// hang, and a support report of "it froze" starts from zero. This
/// watchdog closes that gap: a UI-thread heartbeat counter is advanced
/// by a dispatcher timer, and a background thread checks it. If the
/// counter has not moved for the stall window, the watchdog appends a
/// crash.log entry -- naming the UI thread and the kernel state of every
/// thread, so the log alone says what the dump would -- and captures a
/// minidump of the still-hung process (triage scope by default; full via
/// hang-dump). Past the visible window it raises a toast from the
/// watchdog thread, because the UI thread cannot render its own state.
///
/// One capture per stall, and one toast per stall: a second dump of
/// the same stacks helps nobody, but a window that recovered and froze
/// again is a new stall, and gets its own dump and its own toast. The
/// watch thread samples for the life of the process, and re-arms both
/// halves whenever the heartbeat moves again. The crash.log entries it
/// wrote are what the next launch's hang notice reads (#1046). It never
/// kills, interrupts or exits the process: a terminal's children die
/// with it.
/// </summary>
internal static class HangWatchdog
{
    // The thresholds and the entry text live in HangWatchdogCore, so
    // they are tested without a hung window.
    private static readonly TimeSpan SampleInterval = HangWatchdogCore.SampleInterval;

    private static long _heartbeat;
    private static int _armed;
    private static uint _uiOsThreadId;
    private static DispatcherQueueTimer? _heartbeatTimer;
    private static Thread? _watchThread;

    // The watchdog arms before the config service can exist, so the
    // capture scope starts at the triage default and is seeded from
    // hang-dump once App has a config to read, then re-seeded on every
    // config reload (well inside the first stall window either way).
    // volatile: written on the UI thread, read on the watch thread.
    private static volatile HangDumpMode _dumpMode = HangDumpMode.Triage;

    /// <summary>
    /// When the watchdog armed, i.e. the earliest instant a stall could
    /// belong to this session. The launch notice uses it as this
    /// session's boundary: capturing the instant at the notice instead
    /// would mislabel a stall from a slow early launch as a previous
    /// session's and consume it.
    /// </summary>
    public static DateTimeOffset ArmedAtUtc { get; private set; }

    /// <summary>
    /// Seed the capture scope from the <c>hang-dump</c> config key.
    /// </summary>
    internal static void ConfigureDumpMode(HangDumpMode mode) => _dumpMode = mode;

    /// <summary>
    /// Arm the watchdog. Call once, on the UI thread, once the
    /// dispatcher exists -- the heartbeat timer needs it. Idempotent.
    /// </summary>
    public static void Start(DispatcherQueue dispatcher)
    {
        if (Interlocked.Exchange(ref _armed, 1) == 1) return;
        ArmedAtUtc = DateTimeOffset.UtcNow;
        // The UI thread's OS id, read on the UI thread itself: the
        // per-thread snapshot matches rows by OS id, and a managed id
        // cannot be matched to one from outside.
        _uiOsThreadId = GetCurrentThreadId();

        // The heartbeat: a lightweight repeating timer on the UI thread.
        // DispatcherQueueTimer runs on the thread that owns the queue,
        // so the tick IS the proof the thread is pumping.
        _heartbeatTimer = dispatcher.CreateTimer();
        _heartbeatTimer.Interval = TimeSpan.FromMilliseconds(250);
        _heartbeatTimer.Tick += (_, _) => Interlocked.Increment(ref _heartbeat);
        _heartbeatTimer.Start();

        // MTA on purpose: the visible-state toast below is a WinRT call
        // made from this thread, and an MTA thread is the one apartment
        // every WinRT activation accepts. The UI thread is STA and
        // frozen; nothing here may wait on it.
        _watchThread = new Thread(WatchLoop)
        {
            Name = "hang-watchdog",
            IsBackground = true,
        };
        _watchThread.SetApartmentState(ApartmentState.MTA);
        _watchThread.Start();
    }

    private static void WatchLoop()
    {
        var tracker = new HangStallTracker();
        // The one visible action, raised on THIS thread by the tracker
        // the moment the visible threshold is crossed. Subscribed before
        // the first sample so no crossing can slip past it.
        tracker.Surfaced += Surface;

        long lastSeen = Volatile.Read(ref _heartbeat);
        var lastChange = Stopwatch.StartNew();
        while (true)
        {
            Thread.Sleep(SampleInterval);
            var beat = Volatile.Read(ref _heartbeat);
            if (beat != lastSeen)
            {
                lastSeen = beat;
                lastChange.Restart();
            }

            var action = tracker.Observe(lastChange.Elapsed);
            if ((action & HangStallAction.Record) != 0)
            {
                // The UI thread has not pumped for the threshold. Record.
                RecordStall(lastChange.Elapsed, beat);
            }
            // A surfaced stall does not end the watch: the tracker
            // raises Surfaced inside Observe (already returned by here),
            // and re-arms both halves when the heartbeat moves. A later
            // stall in the same process records and surfaces again.
        }
    }

    private static void RecordStall(TimeSpan stalledFor, long lastHeartbeatTick)
    {
        var pid = Environment.ProcessId;
        // Read at capture time: the seed can land while the watch thread
        // is already running.
        var mode = _dumpMode;
        // The paths get a guard of their own: `Paths` calls Path.Combine
        // on state-directory strings, and this method's whole contract is
        // that it never throws (round 3: it was the one unguarded thrower
        // on the watch thread's reach). A guard of its own, so the three
        // guards below stay what they were -- a catch with NOTHING in it,
        // which is the shape the wiring pin holds them to. Without the
        // paths there is nothing this method can write.
        (string Log, string Dump) paths;
        try
        {
            paths = Paths(pid);
        }
        catch
        {
            return;
        }
        var (logPath, dumpPath) = paths;
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(logPath)!);
            File.AppendAllText(
                logPath,
                HangStallEntry.Build(
                    DateTimeOffset.UtcNow, stalledFor,
                    uiThreadId: (int)_uiOsThreadId, lastHeartbeatTick,
                    $"capturing {dumpPath} ({DumpLabel(mode)})",
                    HangThreadSnapshot.Capture((int)_uiOsThreadId)));
        }
        catch { /* diagnostics must not throw */ }

        var written = CaptureMinidump(pid, dumpPath, mode);

        try
        {
            var modeWord = HangDump.ConfigValue(mode);
            File.AppendAllText(
                logPath,
                $"{DateTimeOffset.UtcNow:O} {HangEvidenceStartup.StallMarker} minidump " +
                (written && File.Exists(dumpPath)
                    ? $"written ({new FileInfo(dumpPath).Length:N0} bytes, {modeWord})"
                    : $"FAILED ({modeWord})") +
                "\n\n");
        }
        catch { }
    }

    // ---- the visible state ------------------------------------------------

    /// <summary>
    /// Tell the user the UI thread is frozen, from the watchdog thread.
    /// A toast is the cheapest thing that is real: the notification
    /// platform is out of process, the manager is registered at launch,
    /// and <c>Show</c> needs no dispatcher. It is NOT a guarantee the
    /// user sees it (focus assist, toasts disabled, a notification
    /// permission the user revoked), so the next launch's notice --
    /// already driven by the crash.log marker -- stays the durable
    /// record, and this is the first line of it.
    /// </summary>
    private static void Surface(TimeSpan stalledFor)
    {
        // Durable first: a line in crash.log survives everything a toast
        // does not (focus assist, a revoked permission, a notification
        // platform that is itself hung). The marker is on it so the next
        // launch's notice resolves this stall even if the first entry
        // never landed. The line is composed in Core, so the test that
        // reads it and this writer share one spelling.
        try
        {
            var (logPath, _) = Paths(Environment.ProcessId);
            var threads = HangThreadSnapshot.Capture((int)_uiOsThreadId);
            Directory.CreateDirectory(Path.GetDirectoryName(logPath)!);
            File.AppendAllText(
                logPath,
                HangStallEntry.BuildVisible(DateTimeOffset.UtcNow, stalledFor, threads) +
                string.Join('\n', threads.Select(t => HangStallEntry.ThreadLinePrefix + " " + t)) + "\n\n");
        }
        catch { /* the toast still gets its chance */ }

        try
        {
            var builder = new Microsoft.Windows.AppNotifications.Builder.AppNotificationBuilder();
            builder.AddText("Wintty is not responding");
            // Only what the watchdog knows: that the UI thread has been
            // silent this long. Not that evidence is being saved (the
            // dump may have failed) and not that the sessions are alive
            // (the watchdog's one fact is a motionless heartbeat).
            builder.AddText(
                $"The UI thread has been frozen for {(int)stalledFor.TotalSeconds}s. " +
                "You can wait, or close Wintty from the taskbar.");
            var notification = builder.BuildNotification();
            notification.Tag = StalledToastTag;
            notification.Group = StalledToastGroup;
            Microsoft.Windows.AppNotifications.AppNotificationManager.Default.Show(notification);
        }
        catch
        {
            // Best effort by contract: a toast that cannot be shown is
            // not a reason to take a frozen process down. The stall
            // entry is already on disk.
        }
    }

    /// <summary>Identifies the stall toast, so a later one replaces it
    /// rather than stacking.</summary>
    private const string StalledToastTag = "wintty-hang-stall";
    private const string StalledToastGroup = "hang-watchdog";

    [DllImport("kernel32.dll")]
    private static extern uint GetCurrentThreadId();

    private static (string Log, string Dump) Paths(int pid)
    {
        var root = Path.Combine(
            Ghostty.Core.AppStateBase.LocalRoot,
            Ghostty.Core.AppIdentity.StateDirName);
        return (
            Path.Combine(root, "crash.log"),
            Path.Combine(root, "hangs", $"hang-{pid}-{DateTimeOffset.UtcNow:yyyyMMdd-HHmmss}.dmp"));
    }

    // ---- minidump capture ------------------------------------------------

    // MINIDUMP_TYPE flag values (minidumpapiset.h), each with the reason
    // it earns a place in a mask below.
    private const uint MiniDumpWithFullMemory = 0x2;                     // every byte of the process: the secrets-bearing opt-in
    private const uint MiniDumpWithHandleData = 0x4;                     // the handle table: which thread holds the lock the UI thread is stuck on
    private const uint MiniDumpScanMemory = 0x10;                        // marks dump ranges so stacks that walk referenced memory still symbolize
    private const uint MiniDumpWithUnloadedModules = 0x20;               // resolves stale frames pointing into modules that already exited
    private const uint MiniDumpWithFullMemoryInfo = 0x800;               // the full virtual-memory map: only meaningful alongside full memory
    private const uint MiniDumpWithThreadInfo = 0x1000;                  // per-thread timings: how long each thread sat where it is
    private const uint MiniDumpWithIndirectlyReferencedMemory = 0x40;    // memory the stacks point at: locals and lock words without the whole heap

    // Triage mask (the default): walks stacks and lock ownership with no
    // heap sweep, so the dump stays small and free of terminal content.
    private const uint TriageDumpFlags =
        MiniDumpWithHandleData |
        MiniDumpScanMemory |
        MiniDumpWithUnloadedModules |
        MiniDumpWithThreadInfo |
        MiniDumpWithIndirectlyReferencedMemory;

    // Full mask (hang-dump = full): exactly the pre-#1045 0x1806 capture.
    private const uint FullDumpFlags =
        MiniDumpWithFullMemory |
        MiniDumpWithHandleData |
        MiniDumpWithFullMemoryInfo |
        MiniDumpWithThreadInfo;

    private static string DumpLabel(HangDumpMode mode) =>
        mode == HangDumpMode.Full ? "full memory dump" : "triage dump";

    /// <summary>
    /// dbghelp's MiniDumpWriteDump called in-process. In-process on
    /// purpose: comsvcs' rundll32 dumper writes an Administrators-only
    /// DACL nobody can read without elevating (verified while chasing
    /// #1036), and the dump then can't even be copied out for support.
    /// Returns whether dbghelp reported success: the file is created
    /// before the call, so its existence proves nothing (a failed
    /// capture leaves an empty .dmp).
    /// </summary>
    private static bool CaptureMinidump(int pid, string path, HangDumpMode mode)
    {
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(path)!);
            using var proc = Process.GetProcessById(pid);
            using var fs = new FileStream(
                path, FileMode.Create, FileAccess.ReadWrite, FileShare.None);
            return MiniDumpWriteDump(
                proc.Handle, (uint)pid, fs.SafeFileHandle.DangerousGetHandle(),
                mode == HangDumpMode.Full ? FullDumpFlags : TriageDumpFlags,
                IntPtr.Zero, IntPtr.Zero, IntPtr.Zero);
        }
        catch
        {
            return false;
        }
    }

    [DllImport("dbghelp.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool MiniDumpWriteDump(
        IntPtr hProcess, uint processId, IntPtr hFile, uint dumpType,
        IntPtr exceptionParam, IntPtr userStreamParam, IntPtr callbackParam);
}

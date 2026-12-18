#if TESTSEAM
using System.Collections.Generic;

namespace Ghostty.Notifications;

internal sealed record ToastObservationEntry(int Id, string Title, string Body, string SurfaceKey);
internal sealed record ToastObservationProblem(int Id, string Reason);

internal readonly record struct ToastObservationSnapshot(
    int LastId,
    IReadOnlyList<ToastObservationEntry> Entries,
    IReadOnlyList<ToastObservationProblem> Problems);

/// <summary>
/// The in-process record of what Wintty's real toast sink accepted or failed. It exists only in a
/// TESTSEAM build, is enabled only after <see cref="Ghostty.Testing.TestSeam"/> has accepted a valid
/// session token, and is read by the collector's notification observer through the seam. Every
/// attempt takes a monotonically increasing id, so a failed <c>AppNotificationManager.Show</c> is a
/// recorded problem rather than silence, and a cursor can ask only for later attempts.
/// </summary>
internal static class ToastObservation
{
    /// <summary>
    /// How many records each ledger keeps. A pane looping OSC 9 can reach the toast sink
    /// without bound, so the ledger keeps the recent past rather than the whole flood:
    /// the oldest record is evicted when a new one would take the count past the cap.
    /// </summary>
    private const int MaxEntries = 256;
    private const int MaxProblems = 256;

    private static readonly object Gate = new();
    private static readonly List<ToastObservationEntry> Entries = new();
    private static readonly List<ToastObservationProblem> Problems = new();
    private static bool _enabled;
    private static int _nextId = 1;

    public static void Enable()
    {
        lock (Gate)
        {
            _enabled = true;
            _nextId = 1;
            Entries.Clear();
            Problems.Clear();
        }
    }

    public static bool Enabled
    {
        get
        {
            lock (Gate) return _enabled;
        }
    }

    public static int RecordShown(string title, string body, string surfaceKey)
    {
        lock (Gate)
        {
            var id = _nextId++;
            if (_enabled)
            {
                Entries.Add(new ToastObservationEntry(id, title ?? "", body ?? "", surfaceKey ?? ""));
                if (Entries.Count > MaxEntries) Entries.RemoveAt(0);
            }
            return id;
        }
    }

    public static int RecordFailure(string? reason)
    {
        lock (Gate)
        {
            var id = _nextId++;
            if (_enabled)
            {
                Problems.Add(new ToastObservationProblem(id, reason ?? "notification failed"));
                if (Problems.Count > MaxProblems) Problems.RemoveAt(0);
            }
            return id;
        }
    }

    public static ToastObservationSnapshot Read(int afterId)
    {
        lock (Gate)
        {
            var entries = new List<ToastObservationEntry>();
            foreach (var entry in Entries)
            {
                if (entry.Id > afterId) entries.Add(entry);
            }
            var problems = new List<ToastObservationProblem>();
            foreach (var problem in Problems)
            {
                if (problem.Id > afterId) problems.Add(problem);
            }
            return new ToastObservationSnapshot(_nextId - 1, entries, problems);
        }
    }
}
#endif

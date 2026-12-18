using System;
using System.Threading.Tasks;

namespace Ghostty.Core.Clipboard;

/// <summary>
/// Lets a harness answer ONE clipboard-read prompt on a person's behalf. It exists for the
/// measurement seam: Wintty's shipped default asks before an OSC 52 read, so an unattended
/// run can never observe a reply unless something answers the prompt. This is that something,
/// kept deliberately narrow so a grant can never widen into a policy:
/// <list type="bullet">
/// <item>one pending grant at a time, consumed by the first request it answers;</item>
/// <item>only <see cref="ClipboardConfirmRequest.Osc52Read"/>; paste, writes, listings and the
/// Kitty clipboard keep their prompt and never consume the grant;</item>
/// <item>always Allow, never Remember, so the configured default is untouched afterwards;</item>
/// <item>every grant taken is counted, so a measurement can cite the grant it ran under.</item>
/// </list>
/// It decorates the real confirmer and is transparent while unarmed. Nothing arms it outside
/// the test seam, and a build without the seam compiles nothing that could: it keeps only the
/// pass-through that every clipboard prompt goes through.
/// </summary>
public sealed class SeamClipboardGrant : IClipboardConfirmer
{
    /// <summary>
    /// The process-wide grant, so the seam (which drives chrome) and the confirmer (which
    /// answers prompts) share one object without either reaching into the other.
    /// </summary>
    public static SeamClipboardGrant Current { get; } = new();

    /// <summary>
    /// The confirmer granted reads never reach: it answers everything else. Null until the real
    /// dialog confirmer is installed, and then read-only.
    /// </summary>
    private IClipboardConfirmer? _inner;

    private SeamClipboardGrant() { }

    /// <summary>Wraps <paramref name="inner"/>: granted reads are answered here, everything else passes through.</summary>
    public SeamClipboardGrant(IClipboardConfirmer inner)
    {
        ArgumentNullException.ThrowIfNull(inner);
        _inner = inner;
    }

    /// <summary>
    /// Give the shared grant the confirmer it hands everything else to. Called once, when the
    /// real dialog confirmer is built; until then the shared grant denies, which is the same
    /// safe default as every other failure path.
    /// </summary>
    public void Install(IClipboardConfirmer inner)
    {
        ArgumentNullException.ThrowIfNull(inner);
        Interlocked.CompareExchange(ref _inner, inner, null);
    }

#if TESTSEAM
    private int _pending;
    private int _grants;

    /// <summary>True when an armed grant is waiting to answer the next OSC 52 read prompt.</summary>
    public bool IsArmed => Volatile.Read(ref _pending) > 0;

    /// <summary>How many prompts this grant has answered.</summary>
    public int Grants => Volatile.Read(ref _grants);

    /// <summary>Arm one grant. Arming twice before it is taken still leaves exactly one.</summary>
    public void Arm() => Volatile.Write(ref _pending, 1);

    /// <summary>Release an unconsumed grant. A grant already taken stays counted.</summary>
    public void Disarm() => Volatile.Write(ref _pending, 0);

    /// <summary>
    /// Take the grant for <paramref name="request"/> when one is pending and the request is the
    /// one kind a grant may answer. True only for the caller that actually consumed it.
    /// </summary>
    public bool TryTakePending(ClipboardConfirmRequest request)
    {
        if (request != ClipboardConfirmRequest.Osc52Read) return false;
        // Exchange rather than a read-then-clear: two prompts racing for one grant must not both take it.
        if (Interlocked.Exchange(ref _pending, 0) == 0) return false;
        Interlocked.Increment(ref _grants);
        return true;
    }

    /// <summary>The answer a taken grant gives: Allow, and never Remember.</summary>
    public static ClipboardConfirmResult Answer() => ClipboardConfirmResult.Allow(remember: false);
#endif

    /// <summary>
    /// Answer a granted OSC 52 read here; hand everything else to the real confirmer. The grant
    /// is consulted first and on the caller's thread, so an armed grant is never left waiting
    /// behind a dialog gate. In a build without the seam this is the pass-through alone.
    /// </summary>
    public ValueTask<ClipboardConfirmResult> ConfirmAsync(
        ClipboardConfirmSnapshot snapshot,
        ClipboardConfirmRequest request,
        IntPtr originSurface)
    {
#if TESTSEAM
        if (TryTakePending(request)) return new ValueTask<ClipboardConfirmResult>(Answer());
#endif
        if (_inner is null) return new ValueTask<ClipboardConfirmResult>(ClipboardConfirmResult.Denied);
        return _inner.ConfirmAsync(snapshot, request, originSurface);
    }
}

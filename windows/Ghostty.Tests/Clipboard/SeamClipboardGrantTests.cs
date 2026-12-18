using System;
using System.Threading.Tasks;
using Ghostty.Core.Clipboard;
using Ghostty.Tests.Clipboard.Fakes;
using Xunit;

namespace Ghostty.Tests.Clipboard;

/// <summary>
/// The seam's clipboard grant. A run may hand the terminal's clipboard-read prompt to a
/// harness instead of a person; what must stay true is that the grant is narrow (one pending
/// request, never remembered), refuses every other request kind, answers only the surface it
/// was armed for and before its lifetime lapses, and is recorded so a measurement can cite the
/// grant it ran under rather than presenting itself as the default.
/// </summary>
/// <remarks>
/// Two halves, because the grant has two. A build without the test seam compiles nothing that
/// arms, reads or takes a grant, so those tests exist only under TESTSEAM, and the one that
/// stays is what a shipping build carries: a pass-through to the real confirmer. A shipping
/// build that failed it would fail every clipboard prompt in the app.
/// </remarks>
public sealed class SeamClipboardGrantTests
{
    private static readonly ClipboardConfirmSnapshot Snapshot = new(
        Array.Empty<ClipboardPayload>(), Array.Empty<string>(), null, true);
    private static readonly IntPtr SurfaceA = new(0x1000);
    private static readonly IntPtr SurfaceB = new(0x2000);
    private static readonly TimeSpan Lifetime = TimeSpan.FromMinutes(1);

    private static SeamClipboardGrant Confirmer(FakeClipboardConfirmer inner) => new(inner);

    [Fact]
    public async Task Unarmed_passes_every_request_through_unchanged()
    {
        var inner = new FakeClipboardConfirmer();
        inner.EnqueueResponse(ClipboardConfirmResult.Allow(remember: true));
        var grant = Confirmer(inner);

        var result = await grant.ConfirmAsync(Snapshot, ClipboardConfirmRequest.Osc52Read, new IntPtr(9));

        Assert.Equal(ClipboardConfirmResult.Allow(remember: true), result);
        var call = Assert.Single(inner.Calls);
        Assert.Equal(new IntPtr(9), call.OriginSurface);
#if TESTSEAM
        Assert.Equal(0, grant.Grants);
#endif
    }

#if TESTSEAM
    [Fact]
    public async Task A_pending_read_is_answered_Allow_without_remember()
    {
        var inner = new FakeClipboardConfirmer();
        var grant = Confirmer(inner);
        grant.Arm(SurfaceA, Lifetime);

        var result = await grant.ConfirmAsync(Snapshot, ClipboardConfirmRequest.Osc52Read, SurfaceA);

        Assert.True(result.Accepted);
        Assert.False(result.Remember);
        Assert.Empty(inner.Calls);
        Assert.Equal(1, grant.Grants);
    }

    [Fact]
    public async Task The_grant_is_consumed_by_one_request()
    {
        var inner = new FakeClipboardConfirmer();
        inner.EnqueueResponse(ClipboardConfirmResult.Denied);
        var grant = Confirmer(inner);
        grant.Arm(SurfaceA, Lifetime);

        var first = await grant.ConfirmAsync(Snapshot, ClipboardConfirmRequest.Osc52Read, SurfaceA);
        var second = await grant.ConfirmAsync(Snapshot, ClipboardConfirmRequest.Osc52Read, SurfaceA);

        Assert.True(first.Accepted);
        Assert.False(second.Accepted);
        Assert.Single(inner.Calls);
        Assert.Equal(1, grant.Grants);
    }

    [Fact]
    public async Task Other_request_kinds_never_take_the_grant()
    {
        foreach (var request in new[]
        {
            ClipboardConfirmRequest.Paste,
            ClipboardConfirmRequest.Osc52Write,
            ClipboardConfirmRequest.KittyRead,
            ClipboardConfirmRequest.KittyWrite,
            ClipboardConfirmRequest.List,
        })
        {
            var inner = new FakeClipboardConfirmer();
            inner.EnqueueResponse(ClipboardConfirmResult.Denied);
            var grant = Confirmer(inner);
            grant.Arm(SurfaceA, Lifetime);

            var result = await grant.ConfirmAsync(Snapshot, request, SurfaceA);

            Assert.False(result.Accepted, request.ToString());
            Assert.Single(inner.Calls);
            Assert.Equal(0, grant.Grants);
        }
    }

    [Fact]
    public async Task A_rememberable_snapshot_is_still_granted_without_remember()
    {
        var inner = new FakeClipboardConfirmer();
        var grant = Confirmer(inner);
        grant.Arm(SurfaceA, Lifetime);

        var result = await grant.ConfirmAsync(
            Snapshot with { CanRemember = true }, ClipboardConfirmRequest.Osc52Read, SurfaceA);

        Assert.Equal(ClipboardConfirmResult.Allow(remember: false), result);
    }

    [Fact]
    public async Task A_grant_armed_for_one_surface_does_not_answer_another_surfaces_read()
    {
        var inner = new FakeClipboardConfirmer();
        inner.EnqueueResponse(ClipboardConfirmResult.Denied);
        var grant = Confirmer(inner);
        grant.Arm(SurfaceA, Lifetime);

        var other = await grant.ConfirmAsync(Snapshot, ClipboardConfirmRequest.Osc52Read, SurfaceB);

        Assert.False(other.Accepted);
        var call = Assert.Single(inner.Calls);
        Assert.Equal(SurfaceB, call.OriginSurface);
        Assert.Equal(0, grant.Grants);
        Assert.True(grant.IsArmed);

        var mine = await grant.ConfirmAsync(Snapshot, ClipboardConfirmRequest.Osc52Read, SurfaceA);

        Assert.True(mine.Accepted);
        Assert.False(mine.Remember);
        Assert.Equal(1, grant.Grants);
        Assert.False(grant.IsArmed);
        Assert.Single(inner.Calls);
    }

    [Fact]
    public async Task A_grant_whose_lifetime_has_lapsed_is_not_taken_and_is_gone()
    {
        var inner = new FakeClipboardConfirmer();
        inner.EnqueueResponse(ClipboardConfirmResult.Denied);
        var grant = Confirmer(inner);
        grant.Arm(SurfaceA, TimeSpan.Zero);

        Assert.False(grant.IsArmed);
        var result = await grant.ConfirmAsync(Snapshot, ClipboardConfirmRequest.Osc52Read, SurfaceA);

        Assert.False(result.Accepted);
        Assert.Single(inner.Calls);
        Assert.Equal(0, grant.Grants);
        Assert.False(grant.IsArmed);
    }

    [Fact]
    public async Task Disarm_releases_the_grant_without_answering_anything()
    {
        var inner = new FakeClipboardConfirmer();
        var grant = Confirmer(inner);
        grant.Arm(SurfaceA, Lifetime);
        grant.Disarm();

        Assert.False(grant.IsArmed);

        var result = await grant.ConfirmAsync(Snapshot, ClipboardConfirmRequest.Osc52Read, SurfaceA);

        Assert.False(result.Accepted);
        Assert.Single(inner.Calls);
        Assert.Equal(0, grant.Grants);
    }
#endif
}

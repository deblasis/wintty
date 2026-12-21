using System;
using System.Collections.Generic;

namespace Ghostty.Core.Tabs;

/// <summary>
/// The one commit behind a drag crossing, shared by both strips: the
/// machine's slot translated through the projection, the pin boundary
/// classified first, the manager mutated in the order Move clamps demand,
/// and the truth read back so a clamp rewinds the machine and refuses the
/// tick. The hosts keep only what is theirs: the churn fence, the trace,
/// the follow/lift rebind, the boundary repaint and the cancel.
///
/// Pure Core code over a real <see cref="TabManager"/> and a real
/// <see cref="TabDragReorder"/>: the behaviour tests run the real type,
/// never a copied sequence.
/// </summary>
internal static class TabCrossingCommit
{
    /// <summary>
    /// What a strip's mid-drag tab crossing may do at the pin boundary.
    /// The vertical strip refuses a mid-drag unpin (release classifies the
    /// out by position); the horizontal strip commits both directions.
    /// Making the choice a policy keeps the refusal explicit in the one
    /// commit instead of an implicit host-side special case.
    /// </summary>
    internal enum PinPolicy
    {
        /// <summary>Pin and unpin both commit in the tick.</summary>
        AllowUnpin,

        /// <summary>
        /// Pin commits in the tick; a crossing classified Unpin is refused
        /// before any manager mutation and the machine is rewound to the
        /// crossing's source slot. The release arm owns the out.
        /// </summary>
        RefuseUnpin,
    }

    /// <summary>What one crossing commit left the gesture holding.</summary>
    internal enum Outcome
    {
        /// <summary>The crossing landed; the machine now points at the new slot.</summary>
        Committed,

        /// <summary>The crossing refused (policy or clamp); the machine is rewound.</summary>
        Refused,

        /// <summary>The crossing named a slot the pairing does not hold; the machine is rewound.</summary>
        Unmapped,

        /// <summary>The subject left the pairing; the host must cancel the gesture.</summary>
        Closed,
    }

    /// <summary>
    /// One tab crossing's result. <see cref="Slot"/> is the machine slot
    /// the commit leaves the dragged row in (the rewind slot on refusal,
    /// -1 when the subject closed); the manager fields let a host keep its
    /// trace lines without re-deriving what the commit did.
    /// </summary>
    internal readonly record struct Result(
        Outcome Outcome,
        TabPinZoneOp ZoneOp,
        int Slot,
        int FromManager,
        int ToManager,
        bool PinChanged);

    /// <summary>
    /// The pre-commit plan for a group crossing: the unit space and the
    /// direction/target computed from it. The vertical strip measures its
    /// landing anchor inside <c>beforeCommit</c>, while the pre-commit
    /// layout is still arranged.
    /// </summary>
    internal readonly record struct GroupCommitPlan(
        IReadOnlyList<GroupDragUnit> Units,
        int Dragged,
        int Pivot,
        bool Down,
        int Target);

    /// <summary>One group crossing's result.</summary>
    internal readonly record struct GroupResult(
        Outcome Outcome,
        int Slot,
        int Target);

    /// <summary>
    /// Commit one tab crossing. The pin boundary is classified BEFORE the
    /// move: a crossing over the prefix is a zone change plain Move would
    /// clamp away, so SetPinned relocates the row to the boundary and the
    /// Move places it at the crossing's manager target. The slots are
    /// re-paired after the move and the row's actual manager index and
    /// slot are read back: a command Move clamped, or a row that left the
    /// pairing, drives a refusal or a cancel rather than a silent re-anchor.
    /// </summary>
    internal static Result CommitTabCrossing(
        TabManager manager,
        TabModel tab,
        TabDragReorder machine,
        TabDragCrossing crossing,
        PinPolicy pinPolicy)
    {
        ArgumentNullException.ThrowIfNull(manager);
        ArgumentNullException.ThrowIfNull(tab);
        ArgumentNullException.ThrowIfNull(machine);

        var (_, managerIndex) = TabStripProjection.DragSlots(manager);
        if (crossing.To < 0 || crossing.To >= managerIndex.Count)
        {
            machine.UpdateIndex(crossing.From);
            return new Result(
                Outcome.Unmapped, TabPinZoneOp.None, crossing.From,
                -1, -1, PinChanged: false);
        }

        var managerTo = managerIndex[crossing.To];
        var from = manager.IndexOf(tab);
        var zone = TabPinBoundary.Classify(
            tab.IsPinned, manager.PinCount, manager.Tabs.Count, managerTo);
        var pinChanged = false;

        if (zone.Op == TabPinZoneOp.Unpin && pinPolicy == PinPolicy.RefuseUnpin)
        {
            // Mid-drag unpin is noise, never intent: nothing was committed,
            // so the row still sits at crossing.From. Rewind the machine to
            // it and refuse the crossing (no SetPinned, no Move).
            machine.UpdateIndex(crossing.From);
            return new Result(
                Outcome.Refused, zone.Op, crossing.From,
                from, managerTo, PinChanged: false);
        }

        if (zone.Op != TabPinZoneOp.None)
        {
            var pin = zone.Op == TabPinZoneOp.Pin;
            manager.SetPinned(tab, pin);
            pinChanged = true;
            // SetPinned relocates the row, so the placement Move has to
            // start from where the row actually ended up.
            from = manager.IndexOf(tab);
            if (from < 0)
                return new Result(
                    Outcome.Closed, zone.Op, -1, -1, managerTo, pinChanged);
        }

        manager.Move(from, managerTo);

        // Read the truth back: the pairing is re-walked post-commit, the
        // move having displaced other rows.
        var (_, nowIndex) = TabStripProjection.DragSlots(manager);
        var actual = manager.IndexOf(tab);
        var actualSlot = nowIndex.IndexOf(actual);
        if (actualSlot < 0)
        {
            // The row left the pairing mid-drag. The drag's subject is
            // gone; committing further crossings for a row the strip does
            // not show would zombie the gesture on.
            return new Result(
                Outcome.Closed, zone.Op, -1, from, managerTo, pinChanged);
        }

        if (actual != managerTo)
        {
            // Clamped, not vanished: rewind to the slot the strip actually
            // shows and refuse the tick.
            machine.UpdateIndex(actualSlot);
            return new Result(
                Outcome.Refused, zone.Op, actualSlot, from, managerTo, pinChanged);
        }

        machine.UpdateIndex(actualSlot);
        return new Result(
            Outcome.Committed, zone.Op, actualSlot, from, managerTo, pinChanged);
    }

    /// <summary>
    /// Commit one group crossing in unit space. The crossing's pivot run
    /// maps through the unit formulas (the only crossing-to-index mapping:
    /// landing a run by slot arithmetic would split the pivot run across
    /// its own head), MoveGroup relocates the run, and the truth is read
    /// back against a fresh unit build: a clamp rewinds to the run's
    /// actual unit and refuses the tick, a dissolved run closes the gesture.
    /// <paramref name="beforeCommit"/> sees the pre-commit plan while the
    /// layout is still the pre-commit arrangement, which is where the
    /// vertical strip measures its landing anchor.
    /// </summary>
    internal static GroupResult CommitGroupCrossing(
        TabManager manager,
        TabGroup group,
        TabDragReorder machine,
        TabDragCrossing crossing,
        Action<GroupCommitPlan>? beforeCommit = null)
    {
        ArgumentNullException.ThrowIfNull(manager);
        ArgumentNullException.ThrowIfNull(group);
        ArgumentNullException.ThrowIfNull(machine);

        var units = TabGroupDragUnits.Build(manager);
        var dragged = UnitIndexOf(units, group);
        if (dragged < 0)
            return new GroupResult(Outcome.Closed, -1, -1);

        var pivot = crossing.To;
        if (pivot < 0 || pivot >= units.Count)
        {
            machine.UpdateIndex(crossing.From);
            return new GroupResult(Outcome.Unmapped, crossing.From, -1);
        }
        if (pivot == dragged)
        {
            machine.UpdateIndex(crossing.From);
            return new GroupResult(Outcome.Refused, crossing.From, -1);
        }

        var down = pivot > dragged;
        var target = down
            ? TabGroupDragUnits.TargetAfter(units, units[dragged], pivot)
            : TabGroupDragUnits.TargetBefore(units, pivot);
        beforeCommit?.Invoke(new GroupCommitPlan(units, dragged, pivot, down, target));

        manager.MoveGroup(group, target);

        var nowUnits = TabGroupDragUnits.Build(manager);
        var now = UnitIndexOf(nowUnits, group);
        if (now < 0)
        {
            // The run left the unit space mid-drag (dissolved or regrouped
            // by another actor). The subject is gone; the gesture ends.
            return new GroupResult(Outcome.Closed, -1, target);
        }
        if (nowUnits[now].First != target)
        {
            machine.UpdateIndex(now);
            return new GroupResult(Outcome.Refused, now, target);
        }

        machine.UpdateIndex(now);
        return new GroupResult(Outcome.Committed, now, target);
    }

    private static int UnitIndexOf(
        IReadOnlyList<GroupDragUnit> units, TabGroup group)
    {
        for (var i = 0; i < units.Count; i++)
            if (ReferenceEquals(units[i].Group, group)) return i;
        return -1;
    }
}

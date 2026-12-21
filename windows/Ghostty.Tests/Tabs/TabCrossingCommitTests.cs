using System;
using System.Collections.Generic;
using System.Linq;
using Ghostty.Core.Tabs;
using Ghostty.Tests.Wiring;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Xunit;

namespace Ghostty.Tests.Tabs;

/// <summary>
/// Behavioural tests for <see cref="TabCrossingCommit"/>: the one commit
/// both strips drive for a tab or group crossing. Each test calls the real
/// Core type against a real <see cref="TabManager"/> and machine, then
/// observes manager state, the machine index and the returned outcome --
/// no test re-implements the commit sequence.
/// </summary>
public class TabCrossingCommitTests
{
    /// <summary>A manager holding exactly <paramref name="tabs"/> tabs:
    /// the constructor starts with one, so this adds the rest.</summary>
    private static TabManager NewManager(int tabs)
    {
        var mgr = new TabManager((_) => new FakePaneHost());
        for (var i = 1; i < tabs; i++) mgr.NewTab();
        return mgr;
    }

    /// <summary>A machine holding <paramref name="rows"/> slots with the
    /// dragged row at <paramref name="grab"/> and evenly spaced centers
    /// along the axis.</summary>
    private static TabDragReorder Machine(int rows, int grab)
    {
        var machine = new TabDragReorder(rows, grab);
        var centers = new double[rows];
        for (var i = 0; i < rows; i++) centers[i] = i * 100;
        machine.UpdateCenters(centers);
        machine.Press(0);
        machine.Begin(1000);
        return machine;
    }

    private static TabCrossingCommit.Result CommitTab(
        TabManager mgr, TabModel tab, int rows, int grab,
        int from, int to, TabCrossingCommit.PinPolicy policy,
        out TabDragReorder machine)
    {
        machine = Machine(rows, grab);
        return TabCrossingCommit.CommitTabCrossing(
            mgr, tab, machine, new TabDragCrossing(from, to), policy);
    }

    // --- Tab crossings -------------------------------------------------

    [Fact]
    public void An_unpinned_row_crossing_into_the_prefix_pins_and_lands()
    {
        var mgr = NewManager(3);
        var head = mgr.Tabs[0];
        var middle = mgr.Tabs[1];
        var dragged = mgr.Tabs[2];
        mgr.SetPinned(head, true);

        // [pinned, middle, dragged]; dragged crossing to slot 0 is a pin.
        var result = CommitTab(
            mgr, dragged, rows: 3, grab: 2, from: 2, to: 0,
            TabCrossingCommit.PinPolicy.RefuseUnpin, out var machine);

        Assert.Equal(TabCrossingCommit.Outcome.Committed, result.Outcome);
        Assert.Equal(TabPinZoneOp.Pin, result.ZoneOp);
        Assert.True(result.PinChanged);
        Assert.Equal(0, result.Slot);
        Assert.True(dragged.IsPinned);
        Assert.Equal(2, mgr.PinCount);
        Assert.Equal(new[] { dragged, head, middle }, mgr.Tabs.ToArray());
        Assert.Equal(0, machine.Index);
    }

    [Fact]
    public void A_pinned_row_crossing_out_unpins_and_lands_when_the_policy_allows_it()
    {
        var mgr = NewManager(3);
        var dragged = mgr.Tabs[0];
        var second = mgr.Tabs[1];
        var third = mgr.Tabs[2];
        mgr.SetPinned(dragged, true);
        mgr.SetPinned(second, true);
        // [dragged, second, third]; crossing to slot 2 is an unpin.
        var result = CommitTab(
            mgr, dragged, rows: 3, grab: 0, from: 0, to: 2,
            TabCrossingCommit.PinPolicy.AllowUnpin, out var machine);

        Assert.Equal(TabCrossingCommit.Outcome.Committed, result.Outcome);
        Assert.Equal(TabPinZoneOp.Unpin, result.ZoneOp);
        Assert.True(result.PinChanged);
        Assert.Equal(2, result.Slot);
        Assert.False(dragged.IsPinned);
        Assert.Equal(1, mgr.PinCount);
        Assert.Equal(new[] { second, third, dragged }, mgr.Tabs.ToArray());
        Assert.Equal(2, machine.Index);
    }

    [Fact]
    public void RefuseUnpin_refuses_the_mid_drag_unpin_without_mutating_the_manager()
    {
        var mgr = NewManager(3);
        var dragged = mgr.Tabs[0];
        var second = mgr.Tabs[1];
        var third = mgr.Tabs[2];
        mgr.SetPinned(dragged, true);
        mgr.SetPinned(second, true);
        var before = mgr.Tabs.ToArray();

        var result = CommitTab(
            mgr, dragged, rows: 3, grab: 0, from: 0, to: 2,
            TabCrossingCommit.PinPolicy.RefuseUnpin, out var machine);

        Assert.Equal(TabCrossingCommit.Outcome.Refused, result.Outcome);
        Assert.Equal(TabPinZoneOp.Unpin, result.ZoneOp);
        Assert.False(result.PinChanged);
        Assert.Equal(0, result.Slot);
        Assert.True(dragged.IsPinned);
        Assert.Equal(2, mgr.PinCount);
        Assert.Equal(before, mgr.Tabs.ToArray());
        Assert.Equal(0, machine.Index);
    }

    [Fact]
    public void A_grouped_row_crossing_in_leaves_its_run_and_pins()
    {
        var mgr = NewManager(4);
        var head = mgr.Tabs[0];
        var lone = mgr.Tabs[1];
        var dragged = mgr.Tabs[2];
        var mate = mgr.Tabs[3];
        mgr.SetPinned(head, true);
        var group = new TabGroup();
        mgr.GroupTabs(new[] { dragged, mate }, group);
        // [pinned, lone, dragged, mate] with {dragged, mate} grouped;
        // dragged crossing to slot 0 pins and leaves its run.
        var result = CommitTab(
            mgr, dragged, rows: 4, grab: 2, from: 2, to: 0,
            TabCrossingCommit.PinPolicy.RefuseUnpin, out var machine);

        Assert.Equal(TabCrossingCommit.Outcome.Committed, result.Outcome);
        Assert.Equal(TabPinZoneOp.Pin, result.ZoneOp);
        Assert.True(dragged.IsPinned);
        Assert.Null(dragged.Group);
        Assert.Equal(2, mgr.PinCount);
        Assert.Equal(new[] { dragged, head, lone, mate }, mgr.Tabs.ToArray());
        Assert.Equal(0, machine.Index);
    }

    [Fact]
    public void A_same_zone_crossing_commits_as_a_plain_move()
    {
        var mgr = NewManager(3);
        var head = mgr.Tabs[0];
        var dragged = mgr.Tabs[1];
        var other = mgr.Tabs[2];
        mgr.SetPinned(head, true);
        // [pinned, dragged, other]; dragging right to slot 2 stays in the
        // body zone: a plain Move, no pin bit touched.
        var result = CommitTab(
            mgr, dragged, rows: 3, grab: 1, from: 1, to: 2,
            TabCrossingCommit.PinPolicy.RefuseUnpin, out var machine);

        Assert.Equal(TabCrossingCommit.Outcome.Committed, result.Outcome);
        Assert.Equal(TabPinZoneOp.None, result.ZoneOp);
        Assert.False(result.PinChanged);
        Assert.Equal(2, result.Slot);
        Assert.False(dragged.IsPinned);
        Assert.Equal(1, mgr.PinCount);
        Assert.Equal(new[] { head, other, dragged }, mgr.Tabs.ToArray());
        Assert.Equal(2, machine.Index);
    }

    [Fact]
    public void The_visible_slot_is_translated_before_the_move_when_a_collapsed_run_hides_members()
    {
        var mgr = NewManager(5);
        var hiddenA = mgr.Tabs[0];
        var hiddenB = mgr.Tabs[1];
        var dragged = mgr.Tabs[2];
        var other = mgr.Tabs[3];
        var last = mgr.Tabs[4];
        var group = new TabGroup();
        mgr.GroupTabs(new[] { hiddenA, hiddenB }, group);
        mgr.CollapseGroup(group, true);

        // The collapsed run's two hidden members leave visible DragSlots
        // [dragged, other, last], paired with manager indices [2, 3, 4].
        // Dragging to visible slot 2 is manager index 4, not slot 2.
        var result = CommitTab(
            mgr, dragged, rows: 3, grab: 0, from: 0, to: 2,
            TabCrossingCommit.PinPolicy.RefuseUnpin, out var machine);

        Assert.Equal(TabCrossingCommit.Outcome.Committed, result.Outcome);
        Assert.Equal(2, result.Slot);
        Assert.Equal(4, mgr.IndexOf(dragged));
        Assert.Equal(
            new[] { hiddenA, hiddenB, other, last, dragged },
            mgr.Tabs.ToArray());
        Assert.Equal(2, machine.Index);
    }

    [Fact]
    public void An_unmapped_slot_is_refused_and_the_machine_is_rewound()
    {
        var mgr = NewManager(3);
        var before = mgr.Tabs.ToArray();
        var dragged = mgr.Tabs[2];

        // Start the machine off the crossing's source so the rewind to
        // crossing.From is observable rather than a no-op.
        var result = CommitTab(
            mgr, dragged, rows: 3, grab: 1, from: 2, to: 3,
            TabCrossingCommit.PinPolicy.AllowUnpin, out var machine);

        Assert.Equal(TabCrossingCommit.Outcome.Unmapped, result.Outcome);
        Assert.Equal(2, result.Slot);
        Assert.Equal(before, mgr.Tabs.ToArray());
        Assert.Equal(2, machine.Index);
    }

    [Fact]
    public void A_move_that_does_not_land_is_refused_and_the_machine_rewinds_to_the_actual_slot()
    {
        var mgr = NewManager(4);
        var a = mgr.Tabs[0];
        var dragged = mgr.Tabs[1];
        var c = mgr.Tabs[2];
        var d = mgr.Tabs[3];
        var group = new TabGroup();
        mgr.GroupTabs(new[] { dragged, c }, group);
        // [A, dragged, C, D]; moving the grouped dragged row to slot 3
        // pulls it out of its run and Normalize re-gathers the run at its
        // first member, so dragged lands at index 2, not managerTo 3.
        var result = CommitTab(
            mgr, dragged, rows: 4, grab: 1, from: 1, to: 3,
            TabCrossingCommit.PinPolicy.RefuseUnpin, out var machine);

        Assert.Equal(TabCrossingCommit.Outcome.Refused, result.Outcome);
        Assert.Equal(2, result.Slot);
        Assert.Equal(new[] { a, c, dragged, d }, mgr.Tabs.ToArray());
        Assert.Equal(2, machine.Index);
    }

    [Fact]
    public void A_subject_that_is_not_in_the_manager_closes_the_gesture()
    {
        var mgr = NewManager(2);
        var before = mgr.Tabs.ToArray();
        var stranger = NewManager(1).Tabs[0];

        var result = CommitTab(
            mgr, stranger, rows: 2, grab: 0, from: 0, to: 1,
            TabCrossingCommit.PinPolicy.AllowUnpin, out _);

        Assert.Equal(TabCrossingCommit.Outcome.Closed, result.Outcome);
        Assert.Equal(before, mgr.Tabs.ToArray());
    }

    [Fact]
    public void A_row_hidden_under_its_run_after_the_move_closes_the_gesture_without_rewinding()
    {
        var mgr = NewManager(4);
        var a = mgr.Tabs[0];
        var b = mgr.Tabs[1];
        var dragged = mgr.Tabs[2];
        var mate = mgr.Tabs[3];
        var group = new TabGroup();
        mgr.GroupTabs(new[] { dragged, mate }, group);
        // [A, B, dragged, mate] with {dragged, mate} an EXPANDED run: the
        // pairing holds all four rows, and the Move lands dragged at
        // manager index 3 (the run stays contiguous, so Normalize leaves
        // it). A chord collapse lands on that TabMoved -- after the Move,
        // before the read-back -- and a collapsed run hides every member
        // but the active one, so dragged and mate both lose their slots.
        // The machine starts at 1, off the crossing's source 2, so a
        // rewind would be observable.
        mgr.Activate(a);
        mgr.TabMoved += (_, move) =>
        {
            if (ReferenceEquals(move.tab, dragged)) mgr.CollapseGroup(group, true);
        };
        var machine = Machine(4, grab: 1);

        var result = TabCrossingCommit.CommitTabCrossing(
            mgr, dragged, machine, new TabDragCrossing(2, 3),
            TabCrossingCommit.PinPolicy.RefuseUnpin);

        // The pairing now holds only [A, B]: dragged has no slot at all.
        Assert.Equal(2, TabStripProjection.DragSlots(mgr).ManagerIndex.Count);
        Assert.Equal(TabCrossingCommit.Outcome.Closed, result.Outcome);
        Assert.Equal(-1, result.Slot);
        Assert.Equal(1, machine.Index);
        Assert.Contains(dragged, mgr.Tabs);
    }

    // --- Group crossings -----------------------------------------------

    [Fact]
    public void A_run_crossing_down_maps_through_the_unit_formulas_and_lands()
    {
        var mgr = NewManager(3);
        var runHead = mgr.Tabs[0];
        var runMate = mgr.Tabs[1];
        var lone = mgr.Tabs[2];
        var group = new TabGroup();
        mgr.GroupTabs(new[] { runHead, runMate }, group);
        var units = TabGroupDragUnits.Build(mgr);
        Assert.Equal(2, units.Count);

        var machine = Machine(units.Count, grab: 0);
        var result = TabCrossingCommit.CommitGroupCrossing(
            mgr, group, machine, new TabDragCrossing(0, 1));

        Assert.Equal(TabCrossingCommit.Outcome.Committed, result.Outcome);
        Assert.Equal(1, result.Slot);
        Assert.Equal(1, result.Target);
        Assert.Equal(new[] { lone, runHead, runMate }, mgr.Tabs.ToArray());
        Assert.Equal(1, machine.Index);
    }

    [Fact]
    public void A_run_crossing_up_maps_through_the_unit_formulas_and_lands()
    {
        var mgr = NewManager(3);
        var lone = mgr.Tabs[0];
        var runHead = mgr.Tabs[1];
        var runMate = mgr.Tabs[2];
        var group = new TabGroup();
        mgr.GroupTabs(new[] { runHead, runMate }, group);
        var units = TabGroupDragUnits.Build(mgr);
        Assert.Equal(2, units.Count);
        Assert.Same(group, units[1].Group);

        var machine = Machine(units.Count, grab: 1);
        var result = TabCrossingCommit.CommitGroupCrossing(
            mgr, group, machine, new TabDragCrossing(1, 0));

        Assert.Equal(TabCrossingCommit.Outcome.Committed, result.Outcome);
        Assert.Equal(0, result.Slot);
        Assert.Equal(0, result.Target);
        Assert.Equal(new[] { runHead, runMate, lone }, mgr.Tabs.ToArray());
        Assert.Equal(0, machine.Index);
    }

    [Fact]
    public void An_out_of_range_pivot_is_unmapped_and_rewinds_the_machine()
    {
        var mgr = NewManager(3);
        var moved = mgr.Tabs[0];
        var mate = mgr.Tabs[1];
        var group = new TabGroup();
        mgr.GroupTabs(new[] { moved, mate }, group);
        var before = mgr.Tabs.ToArray();

        // Start the machine off the crossing's source so the rewind to
        // crossing.From is observable: the run sits at unit 0 and the
        // machine believes unit 1, an out-of-range pivot 2 must send it home.
        var machine = Machine(2, grab: 1);
        var result = TabCrossingCommit.CommitGroupCrossing(
            mgr, group, machine, new TabDragCrossing(0, 2));

        Assert.Equal(TabCrossingCommit.Outcome.Unmapped, result.Outcome);
        Assert.Equal(0, result.Slot);
        Assert.Equal(before, mgr.Tabs.ToArray());
        Assert.Equal(0, machine.Index);
    }

    /// <summary>
    /// The vertical strip's pin ROUND TRIP, release-classified, executed
    /// end to end: the mid-drag crossing pins through Core (the vertical's
    /// RefuseUnpin policy lets a pin commit and refuses only the out),
    /// then the release arm's own two manager calls decide by position.
    /// Released out of the zone, the row comes home unpinned at the body
    /// slot under the release point -- never stranded in the prefix;
    /// released in the zone, the gate is closed and the pin stays.
    /// </summary>
    [Fact]
    public void The_pin_round_trip_unpins_when_the_release_leaves_the_zone()
    {
        // The release arm's out-of-zone calls, read from the host rather
        // than restated: the polarity it writes and the placement it aims
        // at are what this replays on the manager the crossing left pinned.
        var arm = ShellSource.Load("Tabs.VerticalTabStrip.xaml.cs").Method("DragRelease")
            .DescendantNodes().OfType<IfStatementSyntax>()
            .Single(i => i.Condition.ToString() == "!inZone").Statement;
        var unpin = arm.Calls("_manager.SetPinned").Single();
        var placement = arm.Calls("_manager.Move").Single();
        Assert.Equal("bodySlot", placement.Arg(1));

        var (mgr, head, second, dragged, last) = PinnedMidDrag();

        // RELEASE OUT OF THE ZONE: unpin relocates the row to the first
        // body slot, then the placement carries it to the body slot under
        // the release point.
        mgr.SetPinned(dragged, unpin.Arg(1) == "true");
        const int bodySlot = 2;
        var from = mgr.IndexOf(dragged);
        if (bodySlot >= 0 && from >= 0 && from != bodySlot)
            mgr.Move(from, bodySlot);

        Assert.False(dragged.IsPinned);
        Assert.Equal(2, mgr.IndexOf(dragged));
        Assert.Equal(1, mgr.PinCount);
        Assert.Equal(new[] { head, second, dragged, last }, mgr.Tabs.ToArray());

        // RELEASE IN THE ZONE: the arm's gate is closed, so nothing is
        // written; the row keeps the pin and the slot the crossing left it in.
        var (kept, keptHead, keptSecond, keptDragged, keptLast) = PinnedMidDrag();
        Assert.True(keptDragged.IsPinned);
        Assert.Equal(0, kept.IndexOf(keptDragged));
        Assert.Equal(2, kept.PinCount);
        Assert.Equal(new[] { keptDragged, keptHead, keptSecond, keptLast }, kept.Tabs.ToArray());
    }

    /// <summary>
    /// [pinned head, second, dragged, last] after a real mid-drag crossing
    /// into the prefix: dragged is pinned at the zone head -- the state a
    /// release inherits.
    /// </summary>
    private static (TabManager Manager, TabModel Head, TabModel Second, TabModel Dragged, TabModel Last) PinnedMidDrag()
    {
        var mgr = NewManager(4);
        var head = mgr.Tabs[0];
        var second = mgr.Tabs[1];
        var dragged = mgr.Tabs[2];
        var last = mgr.Tabs[3];
        mgr.SetPinned(head, true);
        var pinned = CommitTab(
            mgr, dragged, rows: 3, grab: 1, from: 1, to: 0,
            TabCrossingCommit.PinPolicy.RefuseUnpin, out _);
        Assert.Equal(TabCrossingCommit.Outcome.Committed, pinned.Outcome);
        Assert.Equal(TabPinZoneOp.Pin, pinned.ZoneOp);
        Assert.True(dragged.IsPinned);
        Assert.Equal(0, mgr.IndexOf(dragged));
        Assert.Equal(new[] { dragged, head, second, last }, mgr.Tabs.ToArray());
        return (mgr, head, second, dragged, last);
    }

    [Fact]
    public void A_group_missing_from_the_unit_space_closes_the_gesture()
    {
        var mgr = NewManager(3);
        var before = mgr.Tabs.ToArray();
        var group = new TabGroup();
        var machine = Machine(3, grab: 0);

        var result = TabCrossingCommit.CommitGroupCrossing(
            mgr, group, machine, new TabDragCrossing(0, 1));

        Assert.Equal(TabCrossingCommit.Outcome.Closed, result.Outcome);
        Assert.Equal(before, mgr.Tabs.ToArray());
    }

    [Fact]
    public void The_pre_commit_plan_sees_the_pre_commit_units_and_runs_before_the_move()
    {
        var mgr = NewManager(3);
        var runHead = mgr.Tabs[0];
        var runMate = mgr.Tabs[1];
        var lone = mgr.Tabs[2];
        var group = new TabGroup();
        mgr.GroupTabs(new[] { runHead, runMate }, group);
        var before = mgr.Tabs.ToArray();

        var observed = default(TabCrossingCommit.GroupCommitPlan);
        var callbackRan = false;
        var machine = Machine(2, grab: 0);
        var result = TabCrossingCommit.CommitGroupCrossing(
            mgr, group, machine, new TabDragCrossing(0, 1),
            plan =>
            {
                callbackRan = true;
                observed = plan;
                Assert.Equal(before, mgr.Tabs.ToArray());
            });

        Assert.True(callbackRan);
        Assert.Equal(TabCrossingCommit.Outcome.Committed, result.Outcome);
        Assert.Equal(2, observed.Units.Count);
        Assert.Equal(0, observed.Dragged);
        Assert.Equal(1, observed.Pivot);
        Assert.True(observed.Down);
        Assert.Equal(1, observed.Target);
        Assert.Equal(2, observed.Units[1].First);
        Assert.Equal(new[] { lone, runHead, runMate }, mgr.Tabs.ToArray());
    }

    [Fact]
    public void A_group_dissolved_before_the_move_closes_the_gesture()
    {
        var mgr = NewManager(3);
        var moved = mgr.Tabs[0];
        var mate = mgr.Tabs[1];
        var group = new TabGroup();
        mgr.GroupTabs(new[] { moved, mate }, group);

        var machine = Machine(2, grab: 0);
        var result = TabCrossingCommit.CommitGroupCrossing(
            mgr, group, machine, new TabDragCrossing(0, 1),
            _ =>
            {
                mgr.Ungroup(moved);
                mgr.Ungroup(mate);
            });

        Assert.Equal(TabCrossingCommit.Outcome.Closed, result.Outcome);
        Assert.Null(moved.Group);
        Assert.Null(mate.Group);
    }

    [Fact]
    public void A_run_clamped_by_a_mid_commit_mutation_is_refused_and_rewinds_to_its_actual_unit()
    {
        var mgr = NewManager(5);
        var runHead = mgr.Tabs[0];
        var runMate = mgr.Tabs[1];
        var lone = mgr.Tabs[2];
        var pivot = mgr.Tabs[3];
        var extra = mgr.Tabs[4];
        var group = new TabGroup();
        mgr.GroupTabs(new[] { runHead, runMate }, group);

        // Pre-commit units are [{runHead, runMate}, lone, pivot, extra]:
        // crossing down past pivot targets manager head 2. The callback
        // detaches pivot and extra so MoveGroup's clamp window shrinks to
        // 1 and the run lands at index 1 (not 2); the read-back catches
        // the clamp and rewinds the machine to the run's actual unit 1,
        // distinct from crossing.From 0 and the planned target 2.
        var machine = Machine(4, grab: 0);
        var result = TabCrossingCommit.CommitGroupCrossing(
            mgr, group, machine, new TabDragCrossing(0, 2),
            _ =>
            {
                mgr.DetachTab(pivot);
                mgr.DetachTab(extra);
            });

        Assert.Equal(TabCrossingCommit.Outcome.Refused, result.Outcome);
        Assert.Equal(1, result.Slot);
        Assert.Equal(1, machine.Index);
        Assert.Equal(1, mgr.IndexOf(runHead));
        Assert.Equal(new[] { lone, runHead, runMate }, mgr.Tabs.ToArray());
    }
}

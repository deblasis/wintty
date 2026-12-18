using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Linq;
using System.Runtime.InteropServices;
using Ghostty.Core.Tabs;
using Xunit;

namespace Ghostty.Tests.Tabs;

/// <summary>
/// Behavioural tests for the headless tab-strip coordinator: order repair,
/// chip presence, selection fencing, group-hook lifetime, and manager-event
/// orchestration. The WinUI host is a fake adapter over a list; every rule is
/// exercised by mutating real manager state and observing the adapter.
/// </summary>
public sealed class TabStripEngineTests
{
    private static TabManager NewManager(int extraTabs)
    {
        var mgr = new TabManager((_) => new FakePaneHost());
        for (int i = 0; i < extraTabs; i++) mgr.NewTab();
        return mgr;
    }

    private static string Name(TabModel tab) => tab.EffectiveTitle;

    // Names are not unique (tabs default to "Terminal"), so row logs carry
    // the tab's title plus its manager index where one exists.
    private static string RowName(StripRowRef row) => row.Kind switch
    {
        StripRowKind.Item => "T:" + Name(row.Tab!),
        StripRowKind.Chip => "C:" + row.Group!.Title,
        StripRowKind.Header => "H:" + row.Group!.Title,
        _ => "?",
    };

    // A stable label per tab, assigned by the fixture: the manager's live
    // index is exactly what differs between the strip and the manager, so
    // it cannot name a row while the two disagree.
    private static readonly Dictionary<TabModel, string> Labels = new();

    private static string Label(TabModel tab) => Labels.TryGetValue(tab, out var label) ? label : "?";

    private static void LabelTabs(TabManager mgr)
    {
        for (var i = 0; i < mgr.Tabs.Count; i++) Labels[mgr.Tabs[i]] = ((char)('A' + i)).ToString();
    }

    private static List<string> DesiredNames(IEnumerable<StripRowRef> rows)
        => rows.Select(RowName).ToList();

    private sealed class OrderHost : IStripOrderHost
    {
        public readonly List<StripRowRef> Rows = new();
        public readonly HashSet<StripRowRef> Known = new();
        public readonly List<string> Ops = new();
        public bool AdditionalSkewFlag;
        public bool FailRemove;
        public int DescribeCalls;

        public int RowCount => Rows.Count;
        public bool HasRow(StripRowRef row) => Known.Contains(row);

        public bool SlotHolds(int index, StripRowRef row)
            => index < Rows.Count && Rows[index].Equals(row);

        public bool HasAdditionalSkew(IReadOnlyList<StripRowRef> desired) => AdditionalSkewFlag;

        public bool RemoveRow(StripRowRef row)
        {
            DescribeCalls++;
            Ops.Add("remove:" + RowName(row));
            if (FailRemove) return false;
            return Rows.Remove(row);
        }

        public void InsertRow(StripRowRef row, int index)
        {
            DescribeCalls++;
            Ops.Add($"insert:{RowName(row)}@{index}");
            Rows.Insert(index, row);
        }

        public string DescribeRow(StripRowRef row)
        {
            DescribeCalls++;
            return RowName(row);
        }

        public string DescribeSlot(int index)
        {
            DescribeCalls++;
            return RowName(Rows[index]);
        }
    }

    private sealed class FakeHost : ITabStripSyncHost
    {
        public TabManager? Manager;
        public TabStripEngine? Engine;
        public readonly List<StripRowRef> Rows = new();
        public readonly HashSet<TabModel> Items = new();
        public readonly HashSet<TabGroup> Chips = new();
        public readonly List<string> Calls = new();
        public readonly List<string> Traces = new();
        public readonly List<Exception> LoggedErrors = new();
        public readonly List<StripChange> Changes = new();
        public readonly List<Action> QueuedRetries = new();
        public readonly List<bool> MutationFences = new();
        public readonly List<bool> SelectActiveFences = new();
        public readonly List<bool> ExpandFences = new();
        public readonly List<(TabModel Tab, bool Fade)> ItemRowAdds = new();
        public readonly List<bool> RestoreFades = new();
        public readonly Dictionary<TabModel, int> CurrentSlotOverrides = new();
        public bool TraceEnabledFlag = true;
        public bool RemoveRowFails;
        public bool AdditionalSkewFlag;
        public bool FailRemoveRowKeyNotFound;
        public int SelectActiveCount;
        public int ActivateSelectedCount;
        public int RequestExpandCount;
        public bool TryGetSelectedValue;
        public bool SelectedIsChip;
        public TabGroup? SelectedGroup;
        public Action? OnRequestExpand;
        public int ClearCount;
        public bool ThrowOnClearOnce;
        public bool ThrewClear;

        public bool TraceEnabled => TraceEnabledFlag;
        public void Trace(string message) => Traces.Add(message);
        public int RowCount => Rows.Count;
        public bool HasRow(StripRowRef row) => row.Kind switch
        {
            StripRowKind.Item => row.Tab is { } tab && Items.Contains(tab),
            StripRowKind.Chip => row.Group is { } group && Chips.Contains(group),
            _ => false,
        };
        public bool SlotHolds(int index, StripRowRef row)
            => index < Rows.Count && Rows[index].Equals(row);
        public bool HasAdditionalSkew(IReadOnlyList<StripRowRef> desired) => AdditionalSkewFlag;
        public bool RemoveRow(StripRowRef row)
        {
            Calls.Add("RemoveRow:" + Describe(row));
            MutationFences.Add(Engine?.IsSelectionSuppressed ?? false);
            if (FailRemoveRowKeyNotFound) throw new KeyNotFoundException();
            if (RemoveRowFails) return false;
            return Rows.Remove(row);
        }
        public void InsertRow(StripRowRef row, int index)
        {
            Calls.Add($"InsertRow:{Describe(row)}@{index}");
            MutationFences.Add(Engine?.IsSelectionSuppressed ?? false);
            Rows.Insert(index, row);
        }
        private string Describe(StripRowRef row)
            => row.Tab is { } tab ? RowName(row) + Label(tab) : RowName(row);
        public string DescribeRow(StripRowRef row) => RowName(row);
        public string DescribeSlot(int index) => RowName(Rows[index]);
        public bool HasItem(TabModel tab) => Items.Contains(tab);
        public int CurrentSlotOfItem(TabModel tab)
        {
            if (CurrentSlotOverrides.TryGetValue(tab, out var slot)) return slot;
            return Rows.IndexOf(StripRowRef.ForItem(tab));
        }
        public HashSet<StripRowRef> SnapshotHeldRows() => new(Rows);
        public void AddTabElement(TabModel tab)
        {
            Calls.Add("AddItem:" + Name(tab));
            Items.Add(tab);
            Rows.Add(StripRowRef.ForItem(tab));
        }
        public void RemoveTabElement(TabModel tab)
        {
            Calls.Add("RemoveItemElement:" + Name(tab));
            MutationFences.Add(Engine?.IsSelectionSuppressed ?? false);
            Rows.Remove(StripRowRef.ForItem(tab));
        }
        public void ForgetTabElement(TabModel tab)
        {
            Calls.Add("ForgetItem:" + Name(tab));
            Items.Remove(tab);
        }
        public void ClearRowElements()
        {
            Calls.Add("ClearRows");
            MutationFences.Add(Engine?.IsSelectionSuppressed ?? false);
            ClearCount++;
            if (ThrowOnClearOnce && !ThrewClear)
            {
                ThrewClear = true;
                throw new COMException("nested modification", unchecked((int)0x8000FFFF));
            }
            Rows.Clear();
        }
        public void ReAddTabElement(TabModel tab, bool fade)
        {
            Calls.Add($"AddItemRow:{Name(tab)}:fade={fade}");
            ItemRowAdds.Add((tab, fade));
            if (!Items.Contains(tab)) return;
            Rows.Add(StripRowRef.ForItem(tab));
        }
        public void ReAddChipElement(TabGroup group)
        {
            Calls.Add("AddChipRow:" + group.Title);
            if (Chips.Contains(group)) Rows.Add(StripRowRef.ForChip(group));
        }
        public void MintChip(TabGroup group)
        {
            Calls.Add("AddChip:" + group.Title);
            Chips.Add(group);
            Rows.Add(StripRowRef.ForChip(group));
        }
        public void RetireChip(TabGroup group)
        {
            Calls.Add("RemoveChip:" + group.Title);
            Chips.Remove(group);
            Rows.Remove(StripRowRef.ForChip(group));
        }
        public void HideChipRunMembers(TabGroup group)
        {
            Calls.Add("HideRunMembers:" + group.Title);
            foreach (var member in Manager!.MembersOf(group))
                Rows.Remove(StripRowRef.ForItem(member));
        }
        public void RestoreChipRunMembers(TabGroup group, bool fade)
        {
            Calls.Add($"RestoreRunMembers:{group.Title}:fade={fade}");
            RestoreFades.Add(fade);
            foreach (var member in Manager!.MembersOf(group))
            {
                if (Items.Contains(member) && !Rows.Contains(StripRowRef.ForItem(member)))
                    Rows.Add(StripRowRef.ForItem(member));
            }
        }
        public void RefreshChipVisual(TabGroup group) => Calls.Add("RefreshChip:" + group.Title);
        public void LandSelectionOnActive()
        {
            Calls.Add("SelectActive");
            SelectActiveCount++;
            SelectActiveFences.Add(Engine?.IsSelectionSuppressed ?? false);
        }
        public void LogReconcileFailed(Exception ex)
        {
            Calls.Add("LogReconcileFailed");
            LoggedErrors.Add(ex);
        }
        public bool TryGetSelected(out bool isChip, out TabGroup? group)
        {
            isChip = SelectedIsChip;
            group = SelectedGroup;
            return TryGetSelectedValue;
        }
        public string DescribeSelectedItem() => "selected";
        public void RequestExpandGroup(TabGroup group)
        {
            Calls.Add("RequestExpandGroup:" + group.Title);
            RequestExpandCount++;
            ExpandFences.Add(Engine?.IsSelectionSuppressed ?? false);
            OnRequestExpand?.Invoke();
        }
        public void ActivateSelectedTab()
        {
            Calls.Add("ActivateSelectedTab");
            ActivateSelectedCount++;
        }
        public void AfterChange(StripChange change)
        {
            Calls.Add("AfterChange:" + change);
            Changes.Add(change);
        }
        public void EnqueueRetry(Action next)
        {
            Calls.Add("EnqueueRetry");
            QueuedRetries.Add(next);
        }
    }

    private static FakeHost SeedHost(TabManager mgr)
    {
        LabelTabs(mgr);
        var host = new FakeHost { Manager = mgr };
        foreach (var tab in mgr.Tabs)
        {
            host.Items.Add(tab);
            host.Rows.Add(StripRowRef.ForItem(tab));
        }
        return host;
    }

    // The manager is quiescent before the engine attaches, so every
    // recorded event from here on was caused by the test.
    private static (TabManager Mgr, TabStripEngine Engine, FakeHost Host) NewAttached(int extraTabs)
    {
        var mgr = NewManager(extraTabs);
        var host = SeedHost(mgr);
        var engine = new TabStripEngine(mgr, host);
        host.Engine = engine;
        host.Calls.Clear();
        host.Changes.Clear();
        return (mgr, engine, host);
    }

    private static (TabManager Mgr, TabStripEngine Engine, FakeHost Host, TabGroup Group) NewCollapsedGroup()
    {
        var mgr = NewManager(3); // A B C D
        var group = new TabGroup();
        mgr.GroupTabs(new[] { mgr.Tabs[1], mgr.Tabs[2] }, group);
        mgr.Activate(mgr.Tabs[0]);
        var host = SeedHost(mgr);
        var engine = new TabStripEngine(mgr, host);
        host.Engine = engine;
        mgr.CollapseGroup(group, true);
        return (mgr, engine, host, group);
    }

    // ---- Shared order repair ----

    [Fact]
    public void Repair_leaves_an_already_ordered_strip_untouched()
    {
        var host = new OrderHost();
        var a = NewManager(0).Tabs[0];
        var rows = new[] { StripRowRef.ForItem(a) };
        host.Rows.AddRange(rows);
        host.Known.UnionWith(rows);

        var repaired = TabStripOrder.Repair(host, rows, trace: null, traceEnabled: false);

        Assert.Equal(0, repaired);
        Assert.Empty(host.Ops);
        Assert.Equal(rows, host.Rows);
    }

    [Fact]
    public void Repair_moves_only_misplaced_rows_and_restores_projection_order()
    {
        var mgr = NewManager(3); // A B C D
        var a = mgr.Tabs[0];
        var b = mgr.Tabs[1];
        var c = mgr.Tabs[2];
        var d = mgr.Tabs[3];
        var desired = new[] { a, b, c, d }.Select(StripRowRef.ForItem).ToList();
        var host = new OrderHost();
        a.UserOverrideTitle = "A"; b.UserOverrideTitle = "B"; c.UserOverrideTitle = "C"; d.UserOverrideTitle = "D";
        host.Rows.AddRange(new[] { a, c, b, d }.Select(StripRowRef.ForItem));
        host.Known.UnionWith(desired);

        var repaired = TabStripOrder.Repair(host, desired, trace: null, traceEnabled: false);

        // Left-to-right by POSITION: the first mismatch is slot 1, and the
        // row that belongs there is B, so B is the one row pulled forward.
        // C is never touched; it falls into place behind B.
        Assert.Equal(1, repaired);
        Assert.Equal(desired, host.Rows);
        Assert.Equal(new[] { "remove:T:B", "insert:T:B@1" }, host.Ops);
    }

    [Fact]
    public void Repair_refuses_a_missing_projection_row_without_mutating()
    {
        var mgr = NewManager(1); // A B
        var desired = mgr.Tabs.Select(StripRowRef.ForItem).ToList();
        var host = new OrderHost();
        host.Rows.AddRange(desired);
        host.Known.Add(desired[0]); // second row missing from host maps

        Assert.Throws<InvalidOperationException>(
            () => TabStripOrder.Repair(host, desired, trace: null, traceEnabled: false));
        Assert.Empty(host.Ops);
        Assert.Equal(desired, host.Rows);
    }

    [Fact]
    public void Repair_refuses_count_skew_without_mutating()
    {
        var mgr = NewManager(1);
        var desired = mgr.Tabs.Select(StripRowRef.ForItem).ToList();
        var host = new OrderHost();
        host.Rows.Add(desired[0]); // one row short
        host.Known.UnionWith(desired);

        Assert.Throws<InvalidOperationException>(
            () => TabStripOrder.Repair(host, desired, trace: null, traceEnabled: false));
        Assert.Empty(host.Ops);
    }

    [Fact]
    public void Repair_refuses_host_declared_extra_skew_without_mutating()
    {
        var mgr = NewManager(0);
        var desired = mgr.Tabs.Select(StripRowRef.ForItem).ToList();
        var host = new OrderHost { AdditionalSkewFlag = true };
        host.Rows.AddRange(desired);
        host.Known.UnionWith(desired);

        Assert.Throws<InvalidOperationException>(
            () => TabStripOrder.Repair(host, desired, trace: null, traceEnabled: false));
        Assert.Empty(host.Ops);
    }

    [Fact]
    public void Repair_refuses_equal_count_content_skew_when_a_row_cannot_be_removed()
    {
        var mgr = NewManager(1);
        var a = mgr.Tabs[0];
        var b = mgr.Tabs[1];
        var desired = new[] { StripRowRef.ForItem(a), StripRowRef.ForItem(b) };
        var host = new OrderHost { FailRemove = true };
        host.Rows.AddRange(new[] { StripRowRef.ForItem(b), StripRowRef.ForItem(a) });
        host.Known.UnionWith(desired);

        var ex = Assert.Throws<InvalidOperationException>(
            () => TabStripOrder.Repair(host, desired, trace: null, traceEnabled: false));
        Assert.Contains("holds a row the projection does not name", ex.Message);
        Assert.Equal(new[] { "remove:T:" + Name(b) }, host.Ops);
        Assert.Equal(new[] { StripRowRef.ForItem(b), StripRowRef.ForItem(a) }, host.Rows);
    }

    [Fact]
    public void Repair_traces_the_pre_repair_actual_order_and_concatenates_desired()
    {
        var mgr = NewManager(1); // A B
        var a = mgr.Tabs[0];
        var b = mgr.Tabs[1];
        var desired = new[] { StripRowRef.ForItem(a), StripRowRef.ForItem(b) };
        var host = new OrderHost();
        host.Rows.AddRange(new[] { StripRowRef.ForItem(b), StripRowRef.ForItem(a) });
        host.Known.UnionWith(desired);
        var traces = new List<string>();

        TabStripOrder.Repair(host, desired, traces.Add, traceEnabled: true);

        var line = Assert.Single(traces);
        Assert.Contains("repaired=1", line);
        Assert.Contains($"desired=[T:{Name(a)},T:{Name(b)}]", line);
        Assert.Contains($"actual=[T:{Name(b)},T:{Name(a)}]", line);
    }

    [Fact]
    public void Repair_does_not_describe_rows_when_tracing_is_disabled()
    {
        var mgr = NewManager(1);
        var a = mgr.Tabs[0];
        var b = mgr.Tabs[1];
        var desired = new[] { StripRowRef.ForItem(a), StripRowRef.ForItem(b) };
        var host = new OrderHost();
        host.Rows.AddRange(new[] { StripRowRef.ForItem(b), StripRowRef.ForItem(a) });
        host.Known.UnionWith(desired);
        var traces = new List<string>();

        TabStripOrder.Repair(host, desired, traces.Add, traceEnabled: false);

        // The repair still traces its own repair line; what tracing off
        // saves is the per-row description walk, which is why Ops carry no
        // describe work beyond the two mutations themselves.
        Assert.Single(traces);
        Assert.Contains("actual=[]", traces[0]);
    }

    [Fact]
    public void VerticalDesired_excludes_pinned_rows_for_order_but_keeps_them_for_rebuild()
    {
        var mgr = NewManager(3); // A B C D
        mgr.SetPinned(mgr.Tabs[0], true);
        var group = new TabGroup();
        mgr.GroupTabs(new[] { mgr.Tabs[1], mgr.Tabs[2] }, group);

        var order = TabStripOrder.VerticalDesired(mgr, includePinned: false);
        var rebuild = TabStripOrder.VerticalDesired(mgr, includePinned: true);

        var header = "H:" + group.Title;
        Assert.Equal(new[] { header, "T:" + Name(mgr.Tabs[1]), "T:" + Name(mgr.Tabs[2]), "T:" + Name(mgr.Tabs[3]) },
            DesiredNames(order));
        Assert.Equal(new[] { "T:" + Name(mgr.Tabs[0]), header, "T:" + Name(mgr.Tabs[1]), "T:" + Name(mgr.Tabs[2]), "T:" + Name(mgr.Tabs[3]) },
            DesiredNames(rebuild));
    }

    [Fact]
    public void VerticalDesired_keeps_only_the_active_member_of_a_collapsed_group()
    {
        var mgr = NewManager(3); // A B C D
        var group = new TabGroup();
        mgr.GroupTabs(new[] { mgr.Tabs[1], mgr.Tabs[2] }, group);
        mgr.Activate(mgr.Tabs[2]);
        mgr.CollapseGroup(group, true);

        var rows = TabStripOrder.VerticalDesired(mgr, includePinned: false);

        Assert.Equal(new[] { "T:" + Name(mgr.Tabs[0]), "H:" + group.Title, "T:" + Name(mgr.Tabs[2]), "T:" + Name(mgr.Tabs[3]) },
            DesiredNames(rows));
    }

    // ---- The vertical strip's skew gate: Repair plus HasAdditionalSkew ----

    /// <summary>
    /// A vertical-strip order host with each of the gate's five skew terms
    /// driven on its own, mirroring the host's own adapter: three live in
    /// HasAdditionalSkew (the pinned row set, the body row set, the pinned
    /// panel) and two in Repair itself (a projected row with no element,
    /// and the list's own row count).
    /// </summary>
    private sealed class VerticalSkewHost : IStripOrderHost
    {
        public readonly List<StripRowRef> Rows = new();
        public readonly HashSet<StripRowRef> Known = new();
        public readonly List<string> Ops = new();
        public bool PinnedRowsSkew;
        public bool BodyRowsSkew;
        public bool PinnedPanelSkew;
        public int ExtraRowCount;

        public int RowCount => Rows.Count + ExtraRowCount;
        public bool HasRow(StripRowRef row) => Known.Contains(row);

        public bool SlotHolds(int index, StripRowRef row)
            => index < Rows.Count && Rows[index].Equals(row);

        // Each term is evaluated separately so a test can skew exactly one.
        public bool HasAdditionalSkew(IReadOnlyList<StripRowRef> desired)
            => PinnedRowsSkew || BodyRowsSkew || PinnedPanelSkew;

        public bool RemoveRow(StripRowRef row)
        {
            Ops.Add("remove");
            return Rows.Remove(row);
        }

        public void InsertRow(StripRowRef row, int index)
        {
            Ops.Add("insert");
            Rows.Insert(index, row);
        }

        public string DescribeRow(StripRowRef row) => RowName(row);
        public string DescribeSlot(int index) => RowName(Rows[index]);
    }

    private static VerticalSkewHost AlignedVerticalHost(TabManager mgr)
    {
        var desired = TabStripOrder.VerticalDesired(mgr, includePinned: false);
        var host = new VerticalSkewHost();
        host.Rows.AddRange(desired);
        host.Known.UnionWith(desired);
        return host;
    }

    [Fact]
    public void The_vertical_gate_repairs_nothing_when_no_term_is_skew()
    {
        var mgr = NewManager(2);
        mgr.SetPinned(mgr.Tabs[0], true);
        var group = new TabGroup();
        mgr.GroupTabs(new[] { mgr.Tabs[1], mgr.Tabs[2] }, group);
        var host = AlignedVerticalHost(mgr);
        var desired = TabStripOrder.VerticalDesired(mgr, includePinned: false);

        var repaired = TabStripOrder.Repair(host, desired, trace: null, traceEnabled: false);

        Assert.Equal(0, repaired);
        Assert.Empty(host.Ops);
    }

    [Fact]
    public void The_vertical_gate_refuses_when_a_projected_row_has_no_element()
    {
        var mgr = NewManager(1);
        var host = AlignedVerticalHost(mgr);
        var desired = TabStripOrder.VerticalDesired(mgr, includePinned: false);
        host.Known.Remove(desired[^1]); // the `missing` term

        Assert.Throws<InvalidOperationException>(
            () => TabStripOrder.Repair(host, desired, trace: null, traceEnabled: false));
        Assert.Empty(host.Ops);
    }

    [Fact]
    public void The_vertical_gate_refuses_when_the_pinned_row_set_disagrees()
    {
        var mgr = NewManager(1);
        var host = AlignedVerticalHost(mgr);
        host.PinnedRowsSkew = true; // `_pinnedRows.Count != pinCount`

        Assert.Throws<InvalidOperationException>(
            () => TabStripOrder.Repair(
                host, TabStripOrder.VerticalDesired(mgr, includePinned: false), trace: null, traceEnabled: false));
        Assert.Empty(host.Ops);
    }

    [Fact]
    public void The_vertical_gate_refuses_when_the_body_row_set_disagrees()
    {
        var mgr = NewManager(1);
        var host = AlignedVerticalHost(mgr);
        host.BodyRowsSkew = true; // `_items.Count != shown.Count`

        Assert.Throws<InvalidOperationException>(
            () => TabStripOrder.Repair(
                host, TabStripOrder.VerticalDesired(mgr, includePinned: false), trace: null, traceEnabled: false));
        Assert.Empty(host.Ops);
    }

    [Fact]
    public void The_vertical_gate_refuses_when_the_pinned_panel_disagrees()
    {
        var mgr = NewManager(1);
        var host = AlignedVerticalHost(mgr);
        host.PinnedPanelSkew = true; // `_pinnedPanel.Children.Count != pinCount`

        Assert.Throws<InvalidOperationException>(
            () => TabStripOrder.Repair(
                host, TabStripOrder.VerticalDesired(mgr, includePinned: false), trace: null, traceEnabled: false));
        Assert.Empty(host.Ops);
    }

    [Fact]
    public void The_vertical_gate_refuses_when_the_lists_row_count_disagrees()
    {
        var mgr = NewManager(1);
        var host = AlignedVerticalHost(mgr);
        host.ExtraRowCount = 1; // `NavView.MenuItems.Count != desired.Count`

        Assert.Throws<InvalidOperationException>(
            () => TabStripOrder.Repair(
                host, TabStripOrder.VerticalDesired(mgr, includePinned: false), trace: null, traceEnabled: false));
        Assert.Empty(host.Ops);
    }

    [Fact]
    public void The_vertical_gate_ignores_no_skew_term_when_another_one_is_clean()
    {
        // Every term is evaluated: a clean one must not mask a skew one.
        // (Guards against collapsing the OR into its first operand.)
        var mgr = NewManager(1);
        var desired = TabStripOrder.VerticalDesired(mgr, includePinned: false);
        var flags = new[]
        {
            (Action<VerticalSkewHost>)(h => h.PinnedRowsSkew = true),
            h => h.BodyRowsSkew = true,
            h => h.PinnedPanelSkew = true,
        };
        foreach (var skew in flags)
        {
            var host = AlignedVerticalHost(mgr);
            skew(host);
            Assert.Throws<InvalidOperationException>(
                () => TabStripOrder.Repair(host, desired, trace: null, traceEnabled: false));
        }
    }

    [Fact]
    public void The_vertical_gate_repairs_in_place_once_every_term_is_clean()
    {
        // A skew the rebuild repaired leaves a clean gate that then repairs
        // order: the gate must not refuse forever once it has rebuilt.
        var mgr = NewManager(2);
        var a = mgr.Tabs[0];
        var b = mgr.Tabs[1];
        var c = mgr.Tabs[2];
        var host = AlignedVerticalHost(mgr);
        host.Rows.Clear();
        host.Rows.AddRange(new[] { StripRowRef.ForItem(a), StripRowRef.ForItem(c), StripRowRef.ForItem(b) });
        var desired = TabStripOrder.VerticalDesired(mgr, includePinned: false);

        var repaired = TabStripOrder.Repair(host, desired, trace: null, traceEnabled: false);

        Assert.Equal(1, repaired);
        Assert.Equal(desired, host.Rows);
    }

    // ---- Move / remove / selection fences ----

    [Fact]
    public void MoveItem_in_place_touches_nothing_when_already_aligned()
    {
        var (mgr, engine, host) = NewAttached(2); // A B C
        var a = mgr.Tabs[0];

        engine.MoveItem(a, 0);

        Assert.Empty(host.Calls);
        Assert.Equal(new[] { a, mgr.Tabs[1], mgr.Tabs[2] },
            host.Rows.Select(r => r.Tab).ToArray());
    }

    [Fact]
    public void MoveItem_in_place_still_reconciles_rows_normalize_displaced()
    {
        var (mgr, engine, host) = NewAttached(2); // A B C
        var a = mgr.Tabs[0];
        var b = mgr.Tabs[1];
        var c = mgr.Tabs[2];
        host.Rows.Clear();
        host.Rows.AddRange(new[] { StripRowRef.ForItem(a), StripRowRef.ForItem(c), StripRowRef.ForItem(b) });

        engine.MoveItem(a, 0);

        Assert.Equal(new[] { StripRowRef.ForItem(a), StripRowRef.ForItem(b), StripRowRef.ForItem(c) }, host.Rows);
        // The in-place guard declined the swap: A itself was never taken out.
        // The reconcile repairs the first mismatched slot by pulling B
        // forward; C is left where it is and lands behind B. Because the
        // reconcile moved a row it lands the selection itself, which is the
        // whole point of still reconciling on the in-place path.
        Assert.DoesNotContain(host.Calls, call => call == "RemoveRow:T:" + Name(a) + "A");
        Assert.Equal(
            new[] { "RemoveRow:T:" + Name(b) + "B", "InsertRow:T:" + Name(b) + "B@1", "SelectActive" },
            host.Calls);
    }

    [Fact]
    public void MoveItem_translates_the_events_tab_index_through_chip_slots()
    {
        var (mgr, engine, host, _) = NewCollapsedGroup(); // A, B/C collapsed chip, D
        var d = mgr.Tabs[3];
        // simulate a live strip where D sits at slot 1 before the event
        host.Rows.Clear();
        host.Rows.AddRange(new[]
        {
            StripRowRef.ForItem(mgr.Tabs[0]),
            StripRowRef.ForItem(d),
            StripRowRef.ForItem(mgr.Tabs[1]),
            StripRowRef.ForItem(mgr.Tabs[2]),
        });
        host.CurrentSlotOverrides[d] = 1;
        engine.ReconcileChips();

        engine.MoveItem(d, to: 3);

        // The chip occupies a slot, so manager index 3 is visible slot 2.
        // A raw index would have inserted past the strip's end.
        Assert.Contains(host.Calls, call => call == "InsertRow:T:" + Name(d) + "D@2");
    }

    [Fact]
    public void MoveItem_swap_and_reconcile_are_fenced_and_land_selection_last()
    {
        var (mgr, engine, host) = NewAttached(2); // A B C
        var a = mgr.Tabs[0];
        var b = mgr.Tabs[1];
        var c = mgr.Tabs[2];
        host.Rows.Clear();
        host.Rows.AddRange(new[] { StripRowRef.ForItem(a), StripRowRef.ForItem(c), StripRowRef.ForItem(b) });
        host.CurrentSlotOverrides[c] = 2; // live strip reports C at slot 2; target raw index 1 -> slot 1

        engine.MoveItem(c, to: 1);

        Assert.Equal(new[] { StripRowRef.ForItem(a), StripRowRef.ForItem(b), StripRowRef.ForItem(c) }, host.Rows);
        Assert.All(host.MutationFences, fenced => Assert.True(fenced));
        // Once for the reconcile's own repair, once for the move's landing.
        Assert.Equal(2, host.SelectActiveCount);
        var lastMutation = host.Calls.FindLastIndex(call =>
            call.StartsWith("RemoveRow", StringComparison.Ordinal)
            || call.StartsWith("InsertRow", StringComparison.Ordinal));
        Assert.Equal(host.Calls.Count - 1, host.Calls.LastIndexOf("SelectActive"));
        Assert.True(host.Calls.LastIndexOf("SelectActive") > lastMutation);
        Assert.All(host.SelectActiveFences, fence => Assert.False(fence));
    }

    [Fact]
    public void MoveItem_ignores_a_missing_tab()
    {
        var (mgr, engine, host) = NewAttached(1);
        var stranger = NewManager(0).Tabs[0];

        engine.MoveItem(stranger, 0);

        Assert.Empty(host.Calls);
    }

    [Fact]
    public void MoveItem_does_not_swap_when_the_projection_hides_the_tab()
    {
        var (mgr, engine, host) = NewAttached(2);
        var a = mgr.Tabs[0];
        var b = mgr.Tabs[1];
        var c = mgr.Tabs[2];
        host.CurrentSlotOverrides[b] = 99; // a stray live slot, while target maps to -1

        engine.MoveItem(b, to: -1);

        Assert.DoesNotContain(host.Calls, call => call.StartsWith("InsertRow", StringComparison.Ordinal));
        Assert.Equal(new[] { StripRowRef.ForItem(a), StripRowRef.ForItem(b), StripRowRef.ForItem(c) }, host.Rows);
        Assert.Equal(1, host.SelectActiveCount);
    }

    [Fact]
    public void Saved_selection_fence_restores_the_outer_state_even_on_throw()
    {
        var (_, engine, _) = NewAttached(0);
        engine.SetSelectionSuppressed(true);
        bool observed = false;
        engine.RunWithSavedSelectionFence(() => observed = engine.IsSelectionSuppressed);
        Assert.True(observed);
        Assert.True(engine.IsSelectionSuppressed);

        engine.SetSelectionSuppressed(false);
        Assert.Throws<InvalidOperationException>(() =>
            engine.RunWithSavedSelectionFence(() => throw new InvalidOperationException("boom")));
        Assert.False(engine.IsSelectionSuppressed);
    }

    [Fact]
    public void RemoveItem_fences_the_element_removal_and_restores_the_outer_fence()
    {
        var (mgr, engine, host) = NewAttached(1);
        var tab = mgr.Tabs[0];
        engine.SetSelectionSuppressed(true);

        engine.RemoveItem(tab);

        Assert.True(engine.IsSelectionSuppressed);
        Assert.Single(host.MutationFences, true);
        Assert.Contains("RemoveItemElement:" + Name(tab), host.Calls);
        Assert.Contains("ForgetItem:" + Name(tab), host.Calls);
        Assert.True(host.Calls.IndexOf("RemoveItemElement:" + Name(tab))
            < host.Calls.IndexOf("ForgetItem:" + Name(tab)));
        Assert.DoesNotContain(tab, host.Items);
        engine.SetSelectionSuppressed(false);
    }

    [Fact]
    public void RemoveItem_of_a_missing_tab_is_a_noop()
    {
        var (_, engine, host) = NewAttached(0);
        var stranger = NewManager(0).Tabs[0];

        engine.RemoveItem(stranger);

        Assert.Empty(host.Calls);
    }

    // ---- Chips, hooks, swap fade, rebuild ----

    [Fact]
    public void ReconcileChips_mints_a_collapsed_run_before_hiding_members_under_saved_fence()
    {
        var (mgr, engine, host, group) = NewCollapsedGroup();
        host.Items.Add(mgr.Tabs[1]);
        engine.SetSelectionSuppressed(true);

        engine.ReconcileChips();

        Assert.True(engine.IsSelectionSuppressed);
        Assert.True(engine.HasChip(group));
        Assert.Equal(
            new[] { "AddChip:" + group.Title, "HideRunMembers:" + group.Title, "RefreshChip:" + group.Title },
            host.Calls);
        Assert.All(host.MutationFences, Assert.True);
        engine.SetSelectionSuppressed(false);
    }

    [Fact]
    public void ReconcileChips_retires_an_expanded_runs_chip_and_restores_members_with_swap_fade()
    {
        var (mgr, engine, host, group) = NewCollapsedGroup();
        engine.ReconcileChips();
        host.Calls.Clear();
        engine.SetSelectionSuppressed(true);

        mgr.CollapseGroup(group, false);
        engine.ReconcileChips();

        Assert.True(engine.IsSelectionSuppressed);
        Assert.False(engine.HasChip(group));
        Assert.Equal(
            new[] { "RemoveChip:" + group.Title, "RestoreRunMembers:" + group.Title + ":fade=True" },
            host.Calls.Take(2).ToArray());
        Assert.All(host.MutationFences, Assert.True);
        engine.SetSelectionSuppressed(false);
    }

    [Fact]
    public void ReconcileOrder_clears_the_swap_fade_flag_even_with_no_rows_to_repair()
    {
        var (mgr, engine, host, group) = NewCollapsedGroup();
        engine.ReconcileChips();
        mgr.CollapseGroup(group, false);
        engine.ReconcileChips();
        Assert.True(engine.SwapFadePending);

        engine.ReconcileOrder();

        Assert.False(engine.SwapFadePending);
        Assert.Equal(TabStripOrder.HorizontalDesired(mgr), host.Rows);
    }

    [Fact]
    public void RebuildFromManager_derives_chip_presence_first_and_walks_projection_order()
    {
        var (mgr, engine, host, group) = NewCollapsedGroup();
        host.Rows.Clear();
        host.Rows.AddRange(new[] { StripRowRef.ForItem(mgr.Tabs[3]) });

        engine.RebuildFromManager();

        Assert.True(host.Calls.IndexOf("AddChip:" + group.Title) >= 0);
        Assert.True(host.Calls.IndexOf("ClearRows") > host.Calls.IndexOf("AddChip:" + group.Title));
        Assert.Equal(TabStripOrder.HorizontalDesired(mgr), host.Rows);
        Assert.Contains("AddChipRow:" + group.Title, host.Calls);
        Assert.Equal(
            new[] { StripRowKind.Item, StripRowKind.Chip, StripRowKind.Item },
            host.Rows.Select(r => r.Kind).ToArray());
    }

    [Fact]
    public void RebuildFromManager_fades_only_rows_the_swap_revealed_and_not_held_rows()
    {
        var (mgr, engine, host, group) = NewCollapsedGroup();
        engine.ReconcileChips(); // chip minted, members hidden
        // retire the chip so the swap flag is armed and members restore on reconcile
        mgr.CollapseGroup(group, false);
        engine.ReconcileChips(); // SwapFadePending true, rows restored/misordered
        Assert.True(engine.SwapFadePending);
        host.ItemRowAdds.Clear();
        host.Rows.Clear();
        var heldTab = mgr.Tabs[3];
        host.Rows.Add(StripRowRef.ForItem(heldTab)); // this row the rebuild already holds

        engine.RebuildFromManager();

        // The swap flag stays armed from the earlier retirement, so a row the
        // rebuild did NOT hold fades in, while the one it did hold does not.
        var fades = host.ItemRowAdds.ToDictionary(x => x.Tab, x => x.Fade);
        Assert.True(fades[mgr.Tabs[0]]);
        Assert.False(fades[heldTab]);
    }

    [Fact]
    public void RebuildFromManager_does_not_fade_when_no_swap_is_pending()
    {
        var (mgr, engine, host) = NewAttached(2);

        engine.RebuildFromManager();

        Assert.All(host.ItemRowAdds, add => Assert.False(add.Fade));
        Assert.Equal(TabStripOrder.HorizontalDesired(mgr), host.Rows);
    }

    [Fact]
    public void Group_hooks_follow_manager_groups_not_chip_lifetime()
    {
        var mgr = NewManager(2); // A B C
        var group = new TabGroup();
        mgr.GroupTabs(new[] { mgr.Tabs[1], mgr.Tabs[2] }, group);
        mgr.Activate(mgr.Tabs[0]);
        var host = SeedHost(mgr);
        var engine = new TabStripEngine(mgr, host);
        host.Engine = engine;
        int events = 0;
        engine.GroupPropertyChanged += (_, _) => events++;

        engine.ReconcileChips(); // expanded: no chip, still hooked
        mgr.CollapseGroup(group, true);
        Assert.Equal(1, events);
        engine.ReconcileChips(); // chip minted; hook must not duplicate
        mgr.CollapseGroup(group, false);
        Assert.Equal(2, events);
        engine.ReconcileChips(); // chip retired
        mgr.CollapseGroup(group, true);
        Assert.Equal(3, events);

        engine.UnhookAllGroups();
        mgr.CollapseGroup(group, false);
        Assert.Equal(3, events);
    }

    [Fact]
    public void Group_hooks_drop_dissolved_groups_and_pick_up_new_ones()
    {
        var mgr = NewManager(3); // A B C D
        var first = new TabGroup();
        mgr.GroupTabs(new[] { mgr.Tabs[1], mgr.Tabs[2] }, first);
        var host = SeedHost(mgr);
        var engine = new TabStripEngine(mgr, host);
        host.Engine = engine;
        int events = 0;
        engine.GroupPropertyChanged += (_, _) => events++;

        engine.ReconcileChips();
        mgr.Ungroup(mgr.Tabs[1]);
        mgr.Ungroup(mgr.Tabs[2]);
        engine.ReconcileChips();
        first.IsCollapsed = !first.IsCollapsed;
        Assert.Equal(0, events);

        var second = new TabGroup();
        mgr.GroupTabs(new[] { mgr.Tabs[1], mgr.Tabs[2] }, second);
        engine.ReconcileChips();
        second.IsCollapsed = true;
        Assert.Equal(1, events);
    }

    // ---- Reconcile repair, failure fallback, manager events ----

    [Fact]
    public void ReconcileOrder_repairs_rows_under_fence_then_lands_selection_outside_it()
    {
        var (mgr, engine, host) = NewAttached(2);
        var a = mgr.Tabs[0];
        var b = mgr.Tabs[1];
        var c = mgr.Tabs[2];
        host.Rows.Clear();
        host.Rows.AddRange(new[] { StripRowRef.ForItem(a), StripRowRef.ForItem(c), StripRowRef.ForItem(b) });

        engine.ReconcileOrder();

        Assert.Equal(TabStripOrder.HorizontalDesired(mgr), host.Rows);
        Assert.NotEmpty(host.MutationFences);
        Assert.All(host.MutationFences, Assert.True);
        Assert.Equal(1, host.SelectActiveCount);
        Assert.False(host.SelectActiveFences.Single());
        Assert.False(engine.IsSelectionSuppressed);
    }

    [Fact]
    public void ReconcileOrder_does_not_land_selection_when_no_row_moved()
    {
        var (_, engine, host) = NewAttached(2);

        engine.ReconcileOrder();

        Assert.Equal(0, host.SelectActiveCount);
        Assert.False(engine.IsSelectionSuppressed);
    }

    [Fact]
    public void ReconcileOrder_on_skew_logs_traces_and_rebuilds_through_the_retry_then_lands_selection()
    {
        var (mgr, engine, host) = NewAttached(1);
        host.Rows.Add(StripRowRef.ForItem(mgr.Tabs[0])); // count skew

        engine.ReconcileOrder();

        Assert.Single(host.LoggedErrors);
        Assert.Contains(host.Traces, t => t.Contains("DIAG reconcile failed", StringComparison.Ordinal));
        Assert.Contains("COMMIT reconcile rebuilt from manager", host.Traces);
        Assert.Equal(TabStripOrder.HorizontalDesired(mgr), host.Rows);
        Assert.Equal(1, host.SelectActiveCount);
        Assert.False(engine.IsSelectionSuppressed);
        Assert.Empty(host.QueuedRetries);
    }

    [Fact]
    public void ReconcileOrder_retries_a_foreign_frame_rebuild_and_lands_on_the_retry()
    {
        var (mgr, engine, host, group) = NewCollapsedGroup();
        host.Rows.Add(StripRowRef.ForItem(mgr.Tabs[0])); // skew forces rebuild
        host.ThrowOnClearOnce = true;

        engine.ReconcileOrder();

        Assert.Single(host.LoggedErrors);
        Assert.Single(host.QueuedRetries);
        Assert.Equal(0, host.SelectActiveCount);
        Assert.False(engine.IsSelectionSuppressed);
        Assert.True(host.ThrewClear);

        host.QueuedRetries[0]();

        Assert.Equal(TabStripOrder.HorizontalDesired(mgr), host.Rows);
        Assert.Equal(1, host.SelectActiveCount);
        Assert.Contains("COMMIT reconcile rebuilt from manager", host.Traces);
        Assert.True(host.Chips.Contains(group));
    }

    [Fact]
    public void ReconcileOrder_refuses_equal_count_content_skew_a_stray_row_would_hide()
    {
        // Counts agree and every desired row is held, so only the failed
        // Remove can see the stray: the pass must refuse rather than report
        // health with the stray still in the strip.
        var (mgr, engine, host) = NewAttached(1);
        var a = mgr.Tabs[0];
        var b = mgr.Tabs[1];
        host.Rows.Clear();
        host.Rows.AddRange(new[] { StripRowRef.ForItem(b), StripRowRef.ForItem(a) });
        host.RemoveRowFails = true;

        engine.ReconcileOrder();

        Assert.Single(host.LoggedErrors);
        Assert.Contains("holds a row the projection does not name", host.LoggedErrors[0].Message);
        Assert.DoesNotContain(host.Calls, call => call.StartsWith("InsertRow", StringComparison.Ordinal));
    }

    [Fact]
    public void ReconcileOrder_treats_a_lookup_miss_as_skew_and_rebuilds()
    {
        var (mgr, engine, host) = NewAttached(1);
        var a = mgr.Tabs[0];
        var b = mgr.Tabs[1];
        host.Rows.Clear();
        host.Rows.AddRange(new[] { StripRowRef.ForItem(b), StripRowRef.ForItem(a) });
        host.FailRemoveRowKeyNotFound = true;

        engine.ReconcileOrder();

        Assert.Single(host.LoggedErrors);
        Assert.IsType<KeyNotFoundException>(host.LoggedErrors[0]);
        Assert.Equal(TabStripOrder.HorizontalDesired(mgr), host.Rows);
        Assert.False(engine.IsSelectionSuppressed);
    }

    [Fact]
    public void ReconcileOrder_restores_the_outer_fence_on_a_skew_throw_even_without_rebuild_success()
    {
        var (_, engine, host) = NewAttached(1);
        host.AdditionalSkewFlag = true;

        engine.ReconcileOrder();

        Assert.False(engine.IsSelectionSuppressed);
        Assert.Single(host.LoggedErrors);
    }

    [Fact]
    public void Manager_event_tab_added_adds_item_reconciles_and_notifies_host()
    {
        var (mgr, engine, host) = NewAttached(1);
        host.Calls.Clear();

        mgr.NewTab();

        var added = mgr.Tabs[^1];
        Assert.Contains("AddItem:" + Name(added), host.Calls);
        Assert.Contains("SelectActive", host.Calls);
        // NewTab raises TabAdded, then Activate raises ActiveTabChanged.
        Assert.Equal(new[] { StripChange.TabAdded, StripChange.ActiveTabChanged }, host.Changes);
        Assert.Equal(TabStripOrder.HorizontalDesired(mgr), host.Rows);
        Assert.True(host.Calls.IndexOf("AddItem:" + Name(added))
            < host.Calls.IndexOf("AfterChange:TabAdded"));
    }

    [Fact]
    public void Manager_event_tab_removed_fences_and_forgets_the_item_then_notifies()
    {
        var (mgr, engine, host) = NewAttached(1);
        var closing = mgr.Tabs[^1];
        host.Calls.Clear();

        mgr.CloseTab(closing);

        // Closing the active tab raises TabRemoved, then the successor's
        // ActiveTabChanged; the manager's own next-choice rule lands the
        // selection, which is why the removal path does not.
        Assert.Equal(new[] { StripChange.TabRemoved, StripChange.ActiveTabChanged }, host.Changes);
        Assert.Contains("RemoveItemElement:" + Name(closing), host.Calls);
        Assert.Contains("ForgetItem:" + Name(closing), host.Calls);
        Assert.DoesNotContain(closing, host.Items);
        Assert.Equal(TabStripOrder.HorizontalDesired(mgr), host.Rows);
    }

    [Fact]
    public void Manager_event_tab_moved_reconciles_to_the_raw_events_final_state()
    {
        var (mgr, engine, host) = NewAttached(3);
        var group = new TabGroup();
        mgr.GroupTabs(new[] { mgr.Tabs[0], mgr.Tabs[1], mgr.Tabs[2] }, group);
        engine.ReconcileChips();
        host.Calls.Clear();

        mgr.Move(1, 3); // Normalize re-gathers the run after the raw op

        Assert.Equal(new[] { StripChange.TabMoved }, host.Changes);
        Assert.Equal(TabStripOrder.HorizontalDesired(mgr), host.Rows);
    }

    [Fact]
    public void Manager_event_active_tab_changed_reconciles_presence_order_and_selects()
    {
        var (mgr, engine, host) = NewAttached(2);
        var target = mgr.Tabs[0];
        host.Calls.Clear();

        mgr.Activate(target);

        Assert.Equal(new[] { StripChange.ActiveTabChanged }, host.Changes);
        Assert.Equal(1, host.SelectActiveCount);
        Assert.Equal(TabStripOrder.HorizontalDesired(mgr), host.Rows);
    }

    [Fact]
    public void Every_manager_event_re_derives_chip_presence()
    {
        // Each event on a strip whose host has no chip yet must mint the
        // collapsed run's chip; presence is a projection function all four
        // events can move.
        var factories = new (string Name, Action<TabManager, TabStripEngine> Trigger)[]
        {
            ("TabAdded", (mgr, _) => mgr.NewTab()),
            ("TabRemoved", (mgr, _) => mgr.CloseTab(mgr.Tabs[3])),
            ("TabMoved", (mgr, _) => mgr.Move(3, 0)),
            // Tabs[0] is already active from the setup, so activating IT is a
            // no-op that raises nothing; the tail tab is a real change.
            ("ActiveTabChanged", (mgr, _) => mgr.Activate(mgr.Tabs[3])),
        };

        foreach (var (name, trigger) in factories)
        {
            var mgr = NewManager(3); // A B C D
            var group = new TabGroup();
            mgr.GroupTabs(new[] { mgr.Tabs[1], mgr.Tabs[2] }, group);
            mgr.Activate(mgr.Tabs[0]);
            mgr.CollapseGroup(group, true);
            var host = SeedHost(mgr);
            var engine = new TabStripEngine(mgr, host);
            host.Engine = engine;

            trigger(mgr, engine);

            Assert.True(host.Chips.Contains(group), $"{name} did not mint the collapsed run's chip");
            Assert.True(host.Rows.SequenceEqual(TabStripOrder.HorizontalDesired(mgr)),
                $"{name} did not bring the strip to the projection's order");
        }
    }

    // ---- Drag exits: the decisions the host acts on ----

    // Drives an exit the way the host's single shared landing does: end the
    // drag, then run the steps the engine answered. The recording callbacks
    // note the engine's drag state at the moment each one runs.
    private static List<string> RunSharedExit(TabStripEngine engine)
    {
        var ran = new List<string>();
        void Step(string name) => ran.Add(name + (engine.IsDragActive ? ":DRAG-LIVE" : ""));

        var steps = engine.EndDrag();
        engine.RunDragExit(
            steps,
            restartLabel: () => Step("restartLabel"),
            sweepPinZone: () => Step("sweepPinZone"),
            reconcileOrder: () => Step("reconcileOrder"),
            landSelection: () => Step("landSelection"),
            settleLift: () => Step("settleLift"));
        return ran;
    }

    [Fact]
    public void Ending_a_live_drag_owes_the_pinned_shape_sweep()
    {
        // A gesture can pin or unpin mid-flight, and a crossing the manager
        // refused raises nothing at all: only the sweep re-derives every
        // tab's shape, so a live drag's end owes it.
        var (_, engine, _) = NewAttached(0);
        engine.BeginDrag();

        var steps = engine.EndDrag();

        Assert.False(engine.IsDragActive);
        Assert.Contains(DragExitStep.SweepPinZone, steps);
    }

    [Fact]
    public void Ending_when_no_drag_is_live_owes_no_sweep()
    {
        // A press that never crossed the threshold is a click, not a drag.
        // Ending nothing must not re-sweep: that would churn the strip's
        // anatomy for every click.
        var (_, engine, _) = NewAttached(0);

        var steps = engine.EndDrag();

        Assert.False(engine.IsDragActive);
        Assert.DoesNotContain(DragExitStep.SweepPinZone, steps);
    }

    [Fact]
    public void Ending_twice_does_not_owe_a_second_sweep()
    {
        // The first end settles the drag; a second end (a cancel that
        // follows a release the window did see) is ending nothing.
        var (_, engine, _) = NewAttached(0);
        engine.BeginDrag();
        engine.EndDrag();

        Assert.DoesNotContain(DragExitStep.SweepPinZone, engine.EndDrag());
    }

    [Fact]
    public void A_new_drag_owes_a_sweep_again()
    {
        var (_, engine, _) = NewAttached(0);
        engine.BeginDrag();
        engine.EndDrag();
        engine.BeginDrag();

        Assert.Contains(DragExitStep.SweepPinZone, engine.EndDrag());
    }

    [Fact]
    public void The_shared_landing_runs_every_step_after_the_drag_has_ended_in_order()
    {
        // The order is the engine's and this is the only way to run it, so
        // a host cannot sweep a pinned shape while the drag is still live.
        var (_, engine, _) = NewAttached(0);
        engine.BeginDrag();

        var ran = RunSharedExit(engine);

        Assert.Equal(
            new[]
            {
                "restartLabel", "sweepPinZone", "reconcileOrder", "landSelection", "settleLift",
            },
            ran);
    }

    [Fact]
    public void A_cancelled_live_drag_lands_the_full_landing_including_the_sweep()
    {
        // A cancelled gesture may have pinned or unpinned mid-flight too,
        // and a refused crossing raises nothing, so a cancel is not a lesser
        // exit: it owes the whole landing, sweep included, in the shared
        // order, and the drag is over before any of it runs.
        var (_, engine, _) = NewAttached(0);
        engine.BeginDrag();

        var cancel = RunSharedExit(engine);

        Assert.Equal(
            new[]
            {
                "restartLabel", "sweepPinZone", "reconcileOrder", "landSelection", "settleLift",
            },
            cancel);
        Assert.False(engine.IsDragActive);
    }

    [Fact]
    public void The_cancel_exit_and_the_drop_exit_run_the_same_landing()
    {
        // Both exits go through the one runner, so one cannot order its
        // landing differently from the other.
        var (_, engine, _) = NewAttached(0);
        engine.BeginDrag();
        var drop = RunSharedExit(engine);

        engine.BeginDrag();
        var cancel = RunSharedExit(engine);

        Assert.Equal(drop, cancel);
    }

    [Fact]
    public void Every_step_of_the_answered_landing_runs_exactly_once()
    {
        // The runner visits each step the engine named, once: a step that
        // ran twice would sweep or settle twice for one gesture.
        var (_, engine, _) = NewAttached(0);
        engine.BeginDrag();
        var steps = engine.EndDrag();

        var counts = new Dictionary<DragExitStep, int>();
        void Count(DragExitStep step) => counts[step] = counts.GetValueOrDefault(step) + 1;
        engine.RunDragExit(
            steps,
            () => Count(DragExitStep.RestartLabel),
            () => Count(DragExitStep.SweepPinZone),
            () => Count(DragExitStep.ReconcileOrder),
            () => Count(DragExitStep.LandSelection),
            () => Count(DragExitStep.SettleLift));

        Assert.Equal(steps.Count, counts.Values.Sum());
        Assert.All(counts.Values, count => Assert.Equal(1, count));
    }

    [Fact]
    public void The_group_field_is_measured_only_while_no_drag_is_live()
    {
        // Mid-drag the slots are the drag's preview, not the manager's
        // order, so a placed end bar would sit over a stranger. The field
        // is left where it was rather than hidden.
        var (_, engine, _) = NewAttached(0);
        Assert.True(engine.ShouldMeasureGroupField());

        engine.BeginDrag();
        Assert.False(engine.ShouldMeasureGroupField());

        engine.EndDrag();
        Assert.True(engine.ShouldMeasureGroupField());
    }

    // ---- Selection handler and drag state ----

    [Fact]
    public void Selection_change_stands_down_while_a_drag_is_active_and_tracks_count_and_trace()
    {
        var (_, engine, host) = NewAttached(0);
        host.TryGetSelectedValue = true;
        host.SelectedIsChip = false;
        engine.BeginDrag();

        engine.OnSelectionChanged();
        engine.OnSelectionChanged();

        Assert.Equal(0, host.ActivateSelectedCount);
        Assert.Equal(0, host.RequestExpandCount);
        Assert.Equal(2, engine.StoodDownSelectionRaises);
        Assert.Contains(host.Traces, t => t.Contains("count=2", StringComparison.Ordinal));
        engine.EndDrag();
        Assert.False(engine.IsDragActive);
        engine.BeginDrag();
        Assert.Equal(0, engine.StoodDownSelectionRaises);
        engine.EndDrag();
    }

    [Fact]
    public void Selection_change_suppression_wins_over_drag_stand_down_and_does_nothing()
    {
        var (_, engine, host) = NewAttached(0);
        host.TryGetSelectedValue = true;
        engine.BeginDrag();
        engine.SetSelectionSuppressed(true);

        engine.OnSelectionChanged();

        Assert.Equal(0, engine.StoodDownSelectionRaises);
        Assert.Empty(host.Traces);
        Assert.Equal(0, host.ActivateSelectedCount);
    }

    [Fact]
    public void Selection_of_a_chip_expands_under_fence_and_lands_selection_after()
    {
        var (_, engine, host) = NewAttached(0);
        var group = new TabGroup();
        host.TryGetSelectedValue = true;
        host.SelectedIsChip = true;
        host.SelectedGroup = group;
        host.OnRequestExpand = () =>
        {
            Assert.True(engine.IsSelectionSuppressed);
            engine.OnSelectionChanged(); // nested raise must no-op
        };

        engine.OnSelectionChanged();

        Assert.Equal(new[] { true }, host.ExpandFences);
        Assert.Equal(1, host.RequestExpandCount);
        Assert.Equal(1, host.SelectActiveCount);
        Assert.False(engine.IsSelectionSuppressed);
        Assert.Equal(
            new[] { "RequestExpandGroup:" + group.Title, "SelectActive" },
            host.Calls);
        Assert.Equal(0, host.ActivateSelectedCount);
    }

    [Fact]
    public void Selection_of_a_chip_disarms_the_fence_when_expand_throws_and_does_not_land_selection()
    {
        var (_, engine, host) = NewAttached(0);
        var group = new TabGroup();
        host.TryGetSelectedValue = true;
        host.SelectedIsChip = true;
        host.SelectedGroup = group;
        host.OnRequestExpand = () => throw new InvalidOperationException("boom");

        Assert.Throws<InvalidOperationException>(() => engine.OnSelectionChanged());

        Assert.False(engine.IsSelectionSuppressed);
        Assert.Equal(0, host.SelectActiveCount);
    }

    [Fact]
    public void Selection_of_a_tab_activates_it_without_landing_selection()
    {
        var (_, engine, host) = NewAttached(0);
        host.TryGetSelectedValue = true;
        host.SelectedIsChip = false;

        engine.OnSelectionChanged();

        Assert.Equal(1, host.ActivateSelectedCount);
        Assert.Equal(0, host.SelectActiveCount);
        Assert.Equal(0, host.RequestExpandCount);
    }

    [Fact]
    public void Selection_change_with_no_selected_item_does_nothing()
    {
        var (_, engine, host) = NewAttached(0);
        host.TryGetSelectedValue = false;

        engine.OnSelectionChanged();

        Assert.Empty(host.Calls);
    }

    // ---- RefreshSeam ----

    [Fact]
    public void RefreshSeam_re_derives_chip_presence_order_and_selection()
    {
        var (mgr, engine, host, group) = NewCollapsedGroup();
        host.Rows.Clear();
        host.Rows.Add(StripRowRef.ForItem(mgr.Tabs[3]));
        host.Calls.Clear();

        engine.RefreshSeam();

        Assert.True(host.Chips.Contains(group));
        Assert.Equal(TabStripOrder.HorizontalDesired(mgr), host.Rows);
        // Once when the order pass repairs the restored rows, once for the
        // seam's own landing.
        Assert.Equal(2, host.SelectActiveCount);
        var selectAt = host.Calls.LastIndexOf("SelectActive");
        var lastStructureMutation = host.Calls.FindLastIndex(call =>
            call.StartsWith("AddChip", StringComparison.Ordinal)
            || call.StartsWith("HideRunMembers", StringComparison.Ordinal)
            || call.StartsWith("InsertRow", StringComparison.Ordinal));
        Assert.True(selectAt > lastStructureMutation);
        Assert.False(engine.IsSelectionSuppressed);
    }

    // END OF PART THREE
}

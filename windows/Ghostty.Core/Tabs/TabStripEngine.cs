using System;
using System.Collections.Generic;
using System.ComponentModel;

namespace Ghostty.Core.Tabs;

/// <summary>
/// The kind of row a strip projects at one slot.
/// </summary>
internal enum StripRowKind
{
    Item,
    Chip,
    Header,
}

/// <summary>
/// Identity of one projected strip row: an item (tab), a group chip, or a
/// vertical group header. Both strips translate these identities to their
/// own elements through a host adapter; the ordering rules stay in Core
/// and never see a WinUI type.
/// </summary>
internal readonly record struct StripRowRef(StripRowKind Kind, TabModel? Tab, TabGroup? Group)
{
    public static StripRowRef ForItem(TabModel tab) => new(StripRowKind.Item, tab, null);
    public static StripRowRef ForChip(TabGroup group) => new(StripRowKind.Chip, null, group);
    public static StripRowRef ForHeader(TabGroup group) => new(StripRowKind.Header, null, group);
}

/// <summary>
/// The host half of one strip's row collection: enough for the order pass
/// to discover presence skew, read the live sequence, and apply in-place
/// removals/insertions without exposing the collection type to Core.
/// </summary>
internal interface IStripOrderHost
{
    int RowCount { get; }

    bool HasRow(StripRowRef row);

    bool SlotHolds(int index, StripRowRef row);

    /// <summary>
    /// Host-specific membership checks that agree with the row views, e.g.
    /// the vertical strip's pinned shelf keeping its own container.
    /// </summary>
    bool HasAdditionalSkew(IReadOnlyList<StripRowRef> desired);

    bool RemoveRow(StripRowRef row);

    void InsertRow(StripRowRef row, int index);

    string DescribeRow(StripRowRef row);

    string DescribeSlot(int index);
}

/// <summary>
/// Pure strip order derivation and the repair pass shared by both hosts.
/// The desired sequence comes from <see cref="TabStripProjection"/>; the
/// repair is left-to-right, in place, and refuses membership skew rather
/// than papering over it.
/// </summary>
internal static class TabStripOrder
{
    public static IReadOnlyList<StripRowRef> HorizontalDesired(TabManager manager)
    {
        var rows = TabStripProjection.HorizontalRows(manager);
        var desired = new List<StripRowRef>(rows.Count);
        foreach (var row in rows)
        {
            desired.Add(row switch
            {
                TabStripProjection.HorizontalRow.Chip { Group: { } group } => StripRowRef.ForChip(group),
                TabStripProjection.HorizontalRow.Item { Tab: { } tab } => StripRowRef.ForItem(tab),
                _ => throw new InvalidOperationException("Unknown horizontal strip row."),
            });
        }
        return desired;
    }

    /// <summary>
    /// The vertical strip's projection as row identities. Pinned tabs are
    /// omitted for the scrolling list's order pass because the shelf owns
    /// them, and kept for a full rebuild because the shelf still has to
    /// create its rows.
    /// </summary>
    public static IReadOnlyList<StripRowRef> VerticalDesired(TabManager manager, bool includePinned)
    {
        var rows = TabStripProjection.GroupedRows(manager);
        var desired = new List<StripRowRef>(rows.Count);
        foreach (var row in rows)
        {
            switch (row)
            {
                case TabStripProjection.ProjectedRow.Header { Group: { } group }:
                    desired.Add(StripRowRef.ForHeader(group));
                    break;
                case TabStripProjection.ProjectedRow.Item { Tab: { } tab }:
                    if (!includePinned && tab.IsPinned) continue;
                    desired.Add(StripRowRef.ForItem(tab));
                    break;
            }
        }
        return desired;
    }

    /// <summary>
    /// Bring <paramref name="host"/> into <paramref name="desired"/> order.
    /// Returns the number of rows actually moved. Throws
    /// <see cref="InvalidOperationException"/> on missing rows, count skew,
    /// host-declared extra skew, or a row the host refuses to remove.
    /// </summary>
    public static int Repair(
        IStripOrderHost host,
        IReadOnlyList<StripRowRef> desired,
        Action<string>? trace,
        bool traceEnabled)
    {
        ArgumentNullException.ThrowIfNull(host);
        ArgumentNullException.ThrowIfNull(desired);

        var missing = false;
        foreach (var row in desired)
        {
            if (host.HasRow(row)) continue;
            missing = true;
            break;
        }

        if (missing
            || host.HasAdditionalSkew(desired)
            || host.RowCount != desired.Count)
            throw new InvalidOperationException(
                "TabStripOrder.Repair: the strip and the projection hold " +
                "different rows. Order is repairable; membership skew " +
                "is a wiring bug, not a projection.");

        string? actualOrder = null;
        if (trace is not null && traceEnabled)
        {
            var actual = new List<string>(host.RowCount);
            for (var i = 0; i < host.RowCount; i++)
                actual.Add(host.DescribeSlot(i));
            actualOrder = string.Join(",", actual);
        }

        var repaired = 0;
        for (var i = 0; i < desired.Count; i++)
        {
            if (host.SlotHolds(i, desired[i])) continue;
            if (!host.RemoveRow(desired[i]))
                throw new InvalidOperationException(
                    "TabStripOrder.Repair: the strip holds a row the " +
                    "projection does not name. Order is repairable; " +
                    "presence skew is a wiring bug, not a projection.");
            host.InsertRow(desired[i], i);
            repaired++;
        }

        if (repaired > 0 && trace is not null)
        {
            var desiredNames = new List<string>(desired.Count);
            foreach (var row in desired)
                desiredNames.Add(host.DescribeRow(row));
            trace($"COMMIT reconcile repaired={repaired} " +
                $"desired=[{string.Join(",", desiredNames)}] " +
                $"actual=[{actualOrder}]");
        }
        return repaired;
    }
}

internal enum StripChange
{
    TabAdded,
    TabRemoved,
    TabMoved,
    ActiveTabChanged,
}

/// <summary>
/// The follow-up a drag's end owes, in the order the host must run it.
/// Both exits, drop and cancel alike, act on this same list, so there is
/// one place that orders the landing.
/// </summary>
internal enum DragExitStep
{
    RestartLabel,
    SweepPinZone,
    ReconcileOrder,
    LandSelection,
    SettleLift,
}

/// <summary>
/// The host half of the horizontal strip sync coordinator.
/// </summary>
internal interface ITabStripSyncHost : IStripOrderHost
{
    bool TraceEnabled { get; }

    void Trace(string message);

    bool HasItem(TabModel tab);

    int CurrentSlotOfItem(TabModel tab);

    HashSet<StripRowRef> SnapshotHeldRows();

    // Names are deliberately not the host's own method names: an explicit
    // interface member that repeats a private method's name makes the
    // source ambiguous to a by-name reader.

    void AddTabElement(TabModel tab);

    void RemoveTabElement(TabModel tab);

    void ForgetTabElement(TabModel tab);

    void ClearRowElements();

    void ReAddTabElement(TabModel tab, bool fade);

    void ReAddChipElement(TabGroup group);

    void MintChip(TabGroup group);

    void RetireChip(TabGroup group);

    void HideChipRunMembers(TabGroup group);

    void RestoreChipRunMembers(TabGroup group, bool fade);

    void RefreshChipVisual(TabGroup group);

    void LandSelectionOnActive();

    void LogReconcileFailed(Exception ex);

    bool TryGetSelected(out bool isChip, out TabGroup? group);

    string DescribeSelectedItem();

    void RequestExpandGroup(TabGroup group);

    void ActivateSelectedTab();

    void AfterChange(StripChange change);

    void EnqueueRetry(Action next);
}

/// <summary>
/// The horizontal strip's headless ordering, presence and selection
/// coordinator. Owns the state the strip passes share (selection fence,
/// drag stand-down, chip presence, group-hook lifetime, swap fade) and
/// drives the host through callbacks. WinUI stays out of Core; the host
/// only holds elements and applies element operations.
/// </summary>
internal sealed class TabStripEngine
{
    private readonly TabManager _manager;
    private readonly ITabStripSyncHost _host;
    private readonly HashSet<TabGroup> _hookedGroups = new();
    private readonly HashSet<TabGroup> _chipGroups = new();

    private bool _suppressSelectionEvent;
    private bool _stripDragActive;
    private int _stoodDownSelectionRaises;
    private bool _swapFadePending;

    public TabStripEngine(TabManager manager, ITabStripSyncHost host)
    {
        ArgumentNullException.ThrowIfNull(manager);
        ArgumentNullException.ThrowIfNull(host);
        _manager = manager;
        _host = host;

        _manager.TabAdded += OnManagerTabAdded;
        _manager.TabRemoved += OnManagerTabRemoved;
        _manager.TabMoved += OnManagerTabMoved;
        _manager.ActiveTabChanged += OnManagerActiveTabChanged;
    }

    internal event Action<TabGroup, PropertyChangedEventArgs>? GroupPropertyChanged;

    internal bool IsSelectionSuppressed => _suppressSelectionEvent;

    internal bool IsDragActive => _stripDragActive;

    /// <summary>
    /// End the live drag and answer the landing it owes, in order. The
    /// drag has already ended by the time this returns, so every step the
    /// list names runs after it: a host cannot sweep a pinned shape against
    /// a drag that is still live, and cannot skip the sweep a live drag
    /// owes, without going against the answer. A drag that was never live
    /// owes no sweep.
    /// </summary>
    internal IReadOnlyList<DragExitStep> EndDrag()
    {
        var wasActive = _stripDragActive;
        _stripDragActive = false;
        var steps = new List<DragExitStep>(5)
        {
            DragExitStep.RestartLabel,
        };
        if (wasActive) steps.Add(DragExitStep.SweepPinZone);
        steps.Add(DragExitStep.ReconcileOrder);
        steps.Add(DragExitStep.LandSelection);
        steps.Add(DragExitStep.SettleLift);
        return steps;
    }

    /// <summary>
    /// Run one exit's landing. The host calls this from its single shared
    /// exit, passing the callbacks that do the work, so the order is the
    /// engine's and is the same for a drop and for a cancel.
    /// </summary>
    internal void RunDragExit(
        IReadOnlyList<DragExitStep> steps,
        Action restartLabel,
        Action sweepPinZone,
        Action reconcileOrder,
        Action landSelection,
        Action settleLift)
    {
        foreach (var step in steps)
        {
            switch (step)
            {
                case DragExitStep.RestartLabel: restartLabel(); break;
                case DragExitStep.SweepPinZone: sweepPinZone(); break;
                case DragExitStep.ReconcileOrder: reconcileOrder(); break;
                case DragExitStep.LandSelection: landSelection(); break;
                case DragExitStep.SettleLift: settleLift(); break;
            }
        }
    }

    internal bool HasChip(TabGroup group) => _chipGroups.Contains(group);

    internal int StoodDownSelectionRaises => _stoodDownSelectionRaises;

    internal bool SwapFadePending => _swapFadePending;

    internal void SetSelectionSuppressed(bool value) => _suppressSelectionEvent = value;

    internal void RunWithSavedSelectionFence(Action action)
    {
        var outer = _suppressSelectionEvent;
        _suppressSelectionEvent = true;
        try
        {
            action();
        }
        finally
        {
            _suppressSelectionEvent = outer;
        }
    }

    internal void BeginDrag()
    {
        _stripDragActive = true;
        _stoodDownSelectionRaises = 0;
    }

    /// <summary>
    /// Whether the group-field pass may measure now. While a drag is live
    /// the strip's slots are the drag's preview rather than the manager's
    /// order, so a run's ends are not where the projection says and a
    /// placed end bar sits over a stranger for the gesture's length. The
    /// field is left where it was, not hidden: hiding it blanked every bar
    /// while the wash on the members stayed.
    /// </summary>
    internal bool ShouldMeasureGroupField() => !_stripDragActive;

    private void OnManagerTabAdded(object? sender, TabModel tab)
    {
        _host.AddTabElement(tab);
        ReconcileChips();
        ReconcileOrder();
        _host.LandSelectionOnActive();
        _host.AfterChange(StripChange.TabAdded);
    }

    private void OnManagerTabRemoved(object? sender, TabModel tab)
    {
        RemoveItem(tab);
        ReconcileChips();
        ReconcileOrder();
        _host.AfterChange(StripChange.TabRemoved);
    }

    private void OnManagerTabMoved(object? sender, (TabModel tab, int from, int to) e)
    {
        MoveItem(e.tab, e.to);
        ReconcileChips();
        ReconcileOrder();
        _host.AfterChange(StripChange.TabMoved);
    }

    private void OnManagerActiveTabChanged(object? sender, TabModel tab)
    {
        ReconcileChips();
        ReconcileOrder();
        _host.LandSelectionOnActive();
        _host.AfterChange(StripChange.ActiveTabChanged);
    }

    internal void RemoveItem(TabModel tab)
    {
        if (!_host.HasItem(tab)) return;
        RunWithSavedSelectionFence(() => _host.RemoveTabElement(tab));
        _host.ForgetTabElement(tab);
    }

    internal void MoveItem(TabModel tab, int to)
    {
        if (!_host.HasItem(tab)) return;
        var current = _host.CurrentSlotOfItem(tab);
        var slot = TabStripProjection.ModelIndexToVisibleIndex(_manager, to);
        if (current == slot)
        {
            ReconcileOrder();
            return;
        }
        if (slot >= 0)
        {
            var row = StripRowRef.ForItem(tab);
            RunWithSavedSelectionFence(() =>
            {
                _host.RemoveRow(row);
                _host.InsertRow(row, slot);
            });
        }
        ReconcileOrder();
        _host.LandSelectionOnActive();
    }

    internal void ReconcileChips()
    {
        HookGroups();

        var desired = new HashSet<TabGroup>();
        foreach (var row in TabStripProjection.HorizontalRows(_manager))
            if (row is TabStripProjection.HorizontalRow.Chip { Group: { } group })
                desired.Add(group);

        var outerSuppress = _suppressSelectionEvent;
        _suppressSelectionEvent = true;
        try
        {
            foreach (var group in _chipGroups.ToArray())
            {
                if (desired.Contains(group)) continue;
                _chipGroups.Remove(group);
                _swapFadePending = true;
                _host.RetireChip(group);
                _host.RestoreChipRunMembers(group, _swapFadePending);
            }
            foreach (var group in desired)
            {
                if (_chipGroups.Contains(group)) continue;
                _chipGroups.Add(group);
                _host.MintChip(group);
                _host.HideChipRunMembers(group);
            }
        }
        finally
        {
            _suppressSelectionEvent = outerSuppress;
        }
        foreach (var group in desired)
            _host.RefreshChipVisual(group);
    }

    internal void RebuildFromManager()
    {
        ReconcileChips();
        var held = _host.SnapshotHeldRows();
        _host.ClearRowElements();
        foreach (var row in TabStripOrder.HorizontalDesired(_manager))
        {
            switch (row.Kind)
            {
                case StripRowKind.Chip:
                    _host.ReAddChipElement(row.Group!);
                    break;
                case StripRowKind.Item:
                    _host.ReAddTabElement(row.Tab!, _swapFadePending && !held.Contains(row));
                    break;
            }
        }
    }

    internal void ReconcileOrder()
    {
        var repairedRows = 0;
        _suppressSelectionEvent = true;
        try
        {
            var desired = TabStripOrder.HorizontalDesired(_manager);
            repairedRows = TabStripOrder.Repair(
                _host, desired, _host.Trace, _host.TraceEnabled);
        }
        catch (Exception ex) when (ex is InvalidOperationException or KeyNotFoundException)
        {
            _host.LogReconcileFailed(ex);
            _host.Trace($"DIAG reconcile failed items={_host.RowCount} ex={ex.Message}");
            ReconcileRetry.Rebuild(
                "horizontal rebuild",
                () => RunWithSavedSelectionFence(RebuildFromManager),
                () =>
                {
                    _swapFadePending = false;
                    _host.LandSelectionOnActive();
                    _host.Trace("COMMIT reconcile rebuilt from manager");
                },
                m => _host.Trace($"DIAG {m}"),
                next => _host.EnqueueRetry(next));
            return;
        }
        finally
        {
            _suppressSelectionEvent = false;
        }
        _swapFadePending = false;
        if (repairedRows > 0) _host.LandSelectionOnActive();
    }

    internal void RefreshSeam()
    {
        ReconcileChips();
        ReconcileOrder();
        _host.LandSelectionOnActive();
    }

    /// <summary>
    /// Listen to every group the manager holds, collapsed or not, and
    /// drop the ones it no longer does. The hook follows the manager's
    /// groups rather than the chips: a hook minted with the chip is
    /// circular, because an expanded run has no chip, so nothing is
    /// listening when its collapse bit flips and no chip is ever minted
    /// for it (#871). Chip presence is a projection of the collapse bit,
    /// so the listener has to outlive the chip.
    /// </summary>
    internal void HookGroups()
    {
        foreach (var group in _hookedGroups.ToArray())
        {
            if (_manager.Groups.Contains(group)) continue;
            group.PropertyChanged -= OnHookedGroupPropertyChanged;
            _hookedGroups.Remove(group);
        }
        foreach (var group in _manager.Groups)
        {
            if (!_hookedGroups.Add(group)) continue;
            group.PropertyChanged += OnHookedGroupPropertyChanged;
        }
    }

    internal void UnhookAllGroups()
    {
        foreach (var group in _hookedGroups)
            group.PropertyChanged -= OnHookedGroupPropertyChanged;
        _hookedGroups.Clear();
    }

    private void OnHookedGroupPropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (sender is TabGroup group)
            GroupPropertyChanged?.Invoke(group, e);
    }

    internal void OnSelectionChanged()
    {
        if (_suppressSelectionEvent) return;
        if (_stripDragActive)
        {
            _stoodDownSelectionRaises++;
            _host.Trace($"COMMIT selection stood-down " +
                $"count={_stoodDownSelectionRaises} item={_host.DescribeSelectedItem()}");
            return;
        }
        if (!_host.TryGetSelected(out var isChip, out var group)) return;
        if (isChip)
        {
            _suppressSelectionEvent = true;
            try
            {
                _host.RequestExpandGroup(group!);
            }
            finally
            {
                _suppressSelectionEvent = false;
            }
            _host.LandSelectionOnActive();
            return;
        }
        _host.ActivateSelectedTab();
    }
}

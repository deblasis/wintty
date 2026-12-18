using System;
using System.Collections.Generic;

namespace Ghostty.Core.Tabs;

/// <summary>
/// The vertical strip's skew gate in one pure place: the host reads its
/// counts, passes them here, and returns this answer. No comparison lives
/// in the host, so the five terms cannot gain a second spelling there.
/// </summary>
internal static class VerticalStripOrder
{
    /// <summary>The raw counts the vertical strip holds, one per term.</summary>
    internal readonly record struct Counts(
        int PinnedRows,
        int PinCount,
        int BodyItems,
        int PinnedChildren,
        int MenuItems);

    /// <summary>Which of the five skew terms fired, each named for the count
    /// comparison it stands for.</summary>
    internal readonly record struct Terms(
        bool Missing,
        bool PinnedRowsDiffer,
        bool BodyItemsDiffer,
        bool PinnedChildrenDiffer,
        bool MenuItemsDiffer)
    {
        public bool Any
            => Missing
               || PinnedRowsDiffer
               || BodyItemsDiffer
               || PinnedChildrenDiffer
               || MenuItemsDiffer;
    }

    /// <summary>
    /// The gate's full answer: the terms, whether the strip must rebuild,
    /// and the retry action the rebuild goes through. The host passes
    /// <see cref="RetryAction"/> to the retry executor unchanged.
    /// </summary>
    internal readonly record struct Decision(
        Terms Terms,
        bool NeedsRebuild,
        Action? RetryAction);

    /// <summary>
    /// Evaluate the five skew terms: a projected row with no element, the
    /// pinned row set against the pin count, the body row set against the
    /// projection's rendered items (shown, not tabs-minus-pinned), the
    /// pinned panel against the pin count, and the list's own row count
    /// against the desired count. A clean strip names no retry action.
    /// </summary>
    public static Decision Evaluate(
        IReadOnlyList<StripRowRef> desired,
        Func<StripRowRef, bool> hasRow,
        Counts counts,
        Action rebuildAllItems)
    {
        ArgumentNullException.ThrowIfNull(desired);
        ArgumentNullException.ThrowIfNull(hasRow);
        ArgumentNullException.ThrowIfNull(rebuildAllItems);

        var missing = false;
        foreach (var row in desired)
        {
            if (hasRow(row)) continue;
            missing = true;
            break;
        }

        var shownItems = 0;
        foreach (var row in desired)
            if (row.Kind == StripRowKind.Item) shownItems++;

        var terms = new Terms(
            Missing: missing,
            PinnedRowsDiffer: counts.PinnedRows != counts.PinCount,
            BodyItemsDiffer: counts.BodyItems != shownItems,
            PinnedChildrenDiffer: counts.PinnedChildren != counts.PinCount,
            MenuItemsDiffer: counts.MenuItems != desired.Count);

        return terms.Any
            ? new Decision(terms, NeedsRebuild: true, RetryAction: rebuildAllItems)
            : new Decision(terms, NeedsRebuild: false, RetryAction: null);
    }
}

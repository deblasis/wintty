using System.Linq;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Xunit;

namespace Ghostty.Tests.Wiring;

/// <summary>
/// The Ctrl+Tab switcher's chip wiring: the popup reads the strip
/// projection's rows, a collapsed group renders as ONE chip cell carrying
/// the strip chip's four-part anatomy, and a chip activation expands
/// through the same command door the strip's own chip selection uses.
/// The shell cannot load into this test host, so these parse it; the
/// projection's row semantics are tested outright in
/// TabStripProjectionTests, and the cell plan those rows are lowered into
/// in TabSwitcherFieldTests.
/// </summary>
public sealed class TabSwitcherChipWiringTests
{
    private const string PopupSource = "Tabs.TabSwitcherPopup.xaml.cs";
    private const string MainWindowSource = "MainWindow.xaml.cs";
    private const string TabHostSource = "Tabs.TabHost.xaml.cs";

    [Fact]
    public void The_switcher_rows_come_from_the_strips_projection()
    {
        var popup = ShellSource.Load(PopupSource);
        var show = popup.Method("Show");

        // The popup takes the manager and reads the projection at call
        // time, so a cycle step that expanded a group is rendered expanded
        // in step with the strip -- never from a stale row list captured
        // before the step.
        Assert.Equal("TabManager", show.ParameterList.Parameters[0].Type.ToString());
        Assert.True(
            show.Calls("TabStripProjection.HorizontalRows").Count == 1,
            "Show must read the projection once; a second walk is a parallel reading.");

        // And it lowers them through the field plan rather than rendering
        // rows directly: the plan is where "which cells are one group" is
        // decided, and a popup that decided it inline would be a second
        // answer to a question the strips already answer.
        Assert.True(
            show.Calls("TabSwitcherField.Plan").Count == 1,
            "Show must lower the rows through the field plan exactly once.");

        // One builder per cell kind, chosen by whether the cell carries a
        // tab: the chip cell builds no pane preview, because the members it
        // stands for were suppressed by the projection -- a preview here
        // would be a second decision about what a collapsed run shows.
        var slot = popup.Method("BuildSlot");
        Assert.True(slot.Calls("BuildTabTile").Count == 1,
            "the tab branch must build the tile.");
        Assert.True(slot.Calls("BuildGroupChip").Count == 1,
            "the tabless branch must build the chip card.");

        // The preview belongs to the tile builder alone.
        var tile = popup.Method("BuildTabTile");
        Assert.True(tile.Calls("renderer.BuildMiniLayout").Count == 1,
            "the tab tile's preview is the pane layout.");
        var groupChip = popup.Method("BuildGroupChip");
        Assert.Empty(groupChip.Calls("renderer.BuildMiniLayout"));
    }

    [Fact]
    public void A_chip_cell_carries_the_strips_chip_anatomy()
    {
        var build = ShellSource.Load(PopupSource).Method("BuildGroupChip");

        // The strip chip's four parts (TabHost.AddGroupChip): color dot,
        // title, member count, chevron. Two TextBlocks -- title and count;
        // one FontIcon -- the chevron; two Borders -- the dot and the card
        // the anatomy sits on.
        var creations = build.DescendantNodes().OfType<ObjectCreationExpressionSyntax>().ToList();
        Assert.Equal(2, creations.Count(o => o.Type.ToString().Contains("Border")));
        Assert.Equal(2, creations.Count(o => o.Type.ToString().Contains("TextBlock")));
        Assert.Equal(1, creations.Count(o => o.Type.ToString().Contains("FontIcon")));

        // The chevron points right (the strip's collapsed glyph) and its
        // font is pinned, or the glyph can render as nothing. Spelled at
        // the source level so an escape that lost its slash fails here.
        var chevron = creations.Single(o => o.Type.ToString().Contains("FontIcon"));
        Assert.Contains(chevron.DescendantNodes().OfType<LiteralExpressionSyntax>(),
            l => l.ToString() == "\"\\uE76C\"");
        Assert.Contains(build.DescendantNodes().OfType<LiteralExpressionSyntax>(),
            l => l.Token.ValueText == "SymbolThemeFontFamily");

        // The count answers the manager, not the rows: the projection
        // suppressed the members, so only MembersOf can say how many the
        // chip stands for.
        Assert.True(
            build.Calls("manager.MembersOf").Count == 1,
            "the chip's member count comes from the manager.");
        var textSets = build.DescendantNodes().OfType<AssignmentExpressionSyntax>()
            .Where(a => a.Left.ToString() == "Text")
            .Select(a => a.Right.ToString())
            .ToList();
        Assert.Equal(2, textSets.Count);
        Assert.Contains("group.Title", textSets);
        Assert.Contains("manager.MembersOf(group).Count.ToString()", textSets);

        // The card takes the tile's card width so both cell kinds share the
        // wrap grid's column math, tinted like the popup's colored tiles:
        // translucent preset wash over a preset border ring.
        var widths = build.DescendantNodes().OfType<AssignmentExpressionSyntax>()
            .Where(a => a.Left.ToString() == "Width")
            .Select(a => a.Right.ToString())
            .ToList();
        Assert.Contains("CardWidth", widths);
        Assert.Contains("10", widths);
        Assert.Contains(build.DescendantNodes().OfType<InvocationExpressionSyntax>(),
            c => c.CalleeText() == "TabColorPalette.Background");

        // The ring takes the raw preset -- it sits on the popup's card,
        // outside the chip's own wash. The DOT does not: it sits on that
        // wash, which is this same preset, and a Yellow dot on a Yellow chip
        // is 1.3:1 on the light theme. So one raw Border call, and the dot
        // goes through the strips' visibility rule against the composite it
        // is actually painted on.
        Assert.Equal(1, build.Calls("TabColorPalette.Border").Count);
        var lift = build.Call("TabGroupField.TerminalRgbOn");
        Assert.Equal("chipGroundRgb", lift.Arg(0));
        Assert.Equal("group.Color", lift.Arg(1));
        var composite = build.Call("TabColorPalette.EffectiveBackgroundRgb");
        Assert.Equal("group.Color", composite.Arg(0));
        Assert.Equal("selected: false", composite.Arg(1));
        Assert.Equal("groundRgb", composite.Arg(2));
    }

    [Fact]
    public void The_highlight_never_parks_on_a_chip()
    {
        var popup = ShellSource.Load(PopupSource);

        // Chips are cycle stops, never the cycle's target -- a chip
        // activation lands on manager truth -- so there is no cell map a
        // group could be highlighted through. A chip-keyed map here is how
        // a ring ends up parked on a group nobody can activate.
        Assert.DoesNotContain(
            popup.Root.DescendantNodes().OfType<GenericNameSyntax>()
                .Where(g => g.Identifier.ValueText == "Dictionary").ToList(),
            g => g.TypeArgumentList.ToString().Contains("TabGroup"));

        // Highlight walks the tab-keyed map alone.
        var highlight = popup.Method("Highlight");
        Assert.Contains(highlight.DescendantNodes().OfType<IdentifierNameSyntax>(),
            i => i.Identifier.ValueText == "_cellByTab");
        Assert.DoesNotContain(
            highlight.DescendantNodes().OfType<InvocationExpressionSyntax>().ToList(),
            c => c.CalleeText().EndsWith(".Activate"));
    }

    [Fact]
    public void A_chip_activation_expands_through_the_shared_command_and_lands_on_manager_truth()
    {
        var window = ShellSource.Load(MainWindowSource);
        var cycle = window.Method("CycleTab");

        // The cycle walks the projection's rows, not the raw tab list.
        Assert.True(
            cycle.Calls("TabStripProjection.HorizontalRows").Count == 1,
            "the cycle must walk the projection once.");

        // A chip is the expand gesture, through the same command path the
        // strip's own chip selection uses -- and the polarity is expand.
        // collapsed: true here would fold the run the user aimed at.
        var chip = window.Case("CycleTab", "HorizontalRow.Chip");
        var expand = chip.Call("_router.RequestCollapseGroup");
        Assert.Contains("collapsed: false", expand.ArgumentList.ToString());
        Assert.DoesNotContain(
            chip.DescendantNodes().OfType<InvocationExpressionSyntax>().ToList(),
            c => c.CalleeText().EndsWith(".Activate"));

        // A tab row activates through the manager, and it is the only
        // Activate in the method: no second door outside the switch.
        var item = window.Case("CycleTab", "HorizontalRow.Item");
        Assert.True(item.Calls("_tabManager.Activate").Count == 1,
            "the item case activates through the manager.");
        Assert.True(cycle.Calls("_tabManager.Activate").Count == 1,
            "the manager Activate is the method's only one.");

        // The popup is shown the manager's active tab -- never the row the
        // step landed on -- so after a chip's expansion the ring sits on
        // manager truth.
        Assert.Equal("_tabManager.ActiveTab",
            cycle.Call("TabSwitcherPopupUI.Show").Arg(1));

        // The active row's slot is found by matching item rows by identity:
        // chips are slots, never the active row, so the lookup must not
        // answer a chip's slot for the active tab.
        var indexOf = ShellSource.Load(MainWindowSource).Method("CycleRowsIndexOf");
        Assert.Contains(indexOf.DescendantNodes().OfType<InvocationExpressionSyntax>(),
            c => c.CalleeText() == "ReferenceEquals");
        Assert.Contains("HorizontalRow.Item", indexOf.Body!.Statements.ToString());

        // The strip's own chip selection expands through the same command and
        // polarity; that decision is the strip engine's now and is tested in
        // TabStripEngineTests.Selection_of_a_chip_expands_under_fence_and_lands_selection_after.
    }

    /// <summary>
    /// The strip host's chip adapter is the host half of the engine's
    /// selection decision: the strip expands through the router with the
    /// expand polarity, and TryGetSelected classifies a chip by its Tag
    /// while leaving tab selections to the activation path.
    /// </summary>
    [Fact]
    public void The_strip_chip_adapter_expands_with_false_polarity_and_classifies_a_selected_chip()
    {
        var host = ShellSource.Load(TabHostSource);

        var request = host.Method("RequestExpandGroup");
        var expand = request.Call("_router.RequestCollapseGroup");
        Assert.Equal("(group, collapsed: false)", expand.ArgumentList.ToString());

        var tryGet = host.Method("TryGetSelected");
        var statements = tryGet.Body!.Statements;
        Assert.True(
            statements[0] is ExpressionStatementSyntax
            {
                Expression: AssignmentExpressionSyntax
                {
                    Left: IdentifierNameSyntax { Identifier.ValueText: "isChip" },
                    Right: LiteralExpressionSyntax { Token.ValueText: "false" }
                }
            },
            "TryGetSelected must default isChip to false");
        Assert.True(
            statements[1] is ExpressionStatementSyntax
            {
                Expression: AssignmentExpressionSyntax
                {
                    Left: IdentifierNameSyntax { Identifier.ValueText: "group" },
                    Right: LiteralExpressionSyntax { Token.ValueText: "null" }
                }
            },
            "TryGetSelected must default group to null");
        var itemGuard = Assert.IsType<IfStatementSyntax>(statements[2]);
        Assert.Equal("TabViewControl.SelectedItem is not TabViewItem item",
            itemGuard.Condition.ToString());
        var itemGuardReturn = Assert.IsType<ReturnStatementSyntax>(itemGuard.Statement);
        Assert.Equal("false", itemGuardReturn.Expression!.ToString());
        var chipGate = Assert.IsType<IfStatementSyntax>(statements[3]);
        Assert.Equal("item.Tag is TabGroup selectedGroup", chipGate.Condition.ToString());
        var assigned = chipGate.Statement.DescendantNodes()
            .OfType<AssignmentExpressionSyntax>()
            .ToDictionary(a => a.Left.ToString(), a => a.Right.ToString());
        Assert.Equal("true", assigned["isChip"]);
        Assert.Equal("selectedGroup", assigned["group"]);
        var final = Assert.IsType<ReturnStatementSyntax>(statements[4]);
        Assert.Equal("true", final.Expression!.ToString());
    }

    [Fact]
    public void The_chip_carries_the_group_menu_through_the_router()
    {
        var addChip = ShellSource.Load(TabHostSource).Method("AddGroupChip");
        var menu = addChip.Call("TabContextMenuBuilder.BuildGroupMenu");

        Assert.True(
            menu.Ancestors().OfType<AssignmentExpressionSyntax>()
                .Any(a => a.Left.ToString() == "ContextFlyout"),
            "BuildGroupMenu must be attached as the chip's ContextFlyout.");
        var args = menu.ArgumentList.ToString();
        foreach (var route in new[] { "RequestCollapseGroup", "RequestDissolveGroup",
                     "RequestCloseGroup", "RequestRenameGroup", "RequestColorGroup" })
        {
            Assert.True(
                args.Contains(route, StringComparison.Ordinal),
                $"The chip menu's {route} must route through the router.");
        }
    }

    [Fact]
    public void SelectActive_never_hands_the_selection_to_a_chip()
    {
        var selectActive = ShellSource.Load(TabHostSource).Method("SelectActive");
        var bail = selectActive.DescendantNodes().OfType<IfStatementSyntax>()
            .First(i => i.Condition.ToString().Contains("item.Tag is TabGroup", StringComparison.Ordinal));
        Assert.True(
            bail.Statement is ReturnStatementSyntax { Expression: null },
            "SelectActive's chip tripwire must bail outright");
        var write = selectActive.DescendantNodes().OfType<AssignmentExpressionSyntax>()
            .First(a => a.Left.ToString().EndsWith("SelectedItem", StringComparison.Ordinal));
        Assert.True(
            bail.SpanStart < write.SpanStart,
            "the chip tripwire must sit before the selection write");
    }

    [Fact]
    public void The_seam_bridge_hides_rather_than_places_from_a_group()
    {
        var bridge = ShellSource.Load(TabHostSource).Method("UpdateSelectedTabBridge");
        var bail = bridge.DescendantNodes().OfType<IfStatementSyntax>()
            .First(i => i.Condition.ToString().Contains("item.Tag is TabGroup", StringComparison.Ordinal));
        var hide = bail.Statement.DescendantNodes()
            .OfType<InvocationExpressionSyntax>()
            .First(c => c.CalleeText() == "SelectedTabSeamChanged?.Invoke");
        var placement = bridge.DescendantNodes().OfType<InvocationExpressionSyntax>()
            .First(c => c.CalleeText().Contains("TransformToVisual", StringComparison.Ordinal));
        Assert.True(
            hide.Arg(0) == "0" && hide.Arg(1) == "0" && hide.Arg(2) == "null"
                && bail.SpanStart < placement.SpanStart,
            "a chip at the bridge must hide the cover with (0, 0, null), ahead of the placement math.");
    }

    [Fact]
    public void A_close_request_for_a_chip_declines()
    {
        var close = ShellSource.Load(TabHostSource).Method("OnTabCloseRequested");
        var bail = close.DescendantNodes().OfType<IfStatementSyntax>()
            .First(i => i.Condition.ToString().Contains("item.Tag is TabGroup", StringComparison.Ordinal));
        Assert.True(
            bail.Statement is ReturnStatementSyntax { Expression: null },
            "a close request naming a chip must decline outright.");
        var requestClose = close.DescendantNodes()
            .OfType<InvocationExpressionSyntax>()
            .First(c => c.CalleeText().EndsWith("RequestCloseTabAsync", StringComparison.Ordinal));
        Assert.True(
            bail.SpanStart < requestClose.SpanStart,
            "the chip decline must precede the close request.");
    }
}

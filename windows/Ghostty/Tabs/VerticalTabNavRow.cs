using Ghostty.Core.Tabs;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace Ghostty.Tabs;

/// <summary>
/// Expanded-pane row content for a vertical-tab
/// <see cref="NavigationViewItem"/>: title, optional bell and idle moon,
/// close.
/// </summary>
internal sealed partial class VerticalTabNavRow : Grid
{
    // Segoe Fluent / MDL2 "QuietHours" moon. Muted like the horizontal
    // strip's: sleeping is a rest state, not an alert.
    private const string IdleGlyph = "\uE708";
    private const double IdleOpacity = 0.45;
    // Segoe Fluent / MDL2 "Home": drawn ahead of the title on a tab sitting
    // in the user's own directory, where the title reads "Home".
    private const string HomeGlyph = "\uE80F";

    private readonly TextBlock _title;
    private readonly FontIcon _home;
    private readonly FontIcon _bell;
    private readonly FontIcon _idle;
    private readonly FontIcon _status;
    private readonly Button _close;
    private readonly FontIcon _closeGlyph;
    private Border? _coDragAccent;
    private TabModel _tab;

    public VerticalTabNavRow(TabModel tab, SolidColorBrush accentBrush, RoutedEventHandler closeClick)
    {
        _tab = tab;
        ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        _title = new TextBlock
        {
            VerticalAlignment = VerticalAlignment.Center,
            TextTrimming = TextTrimming.CharacterEllipsis,
            Margin = new Thickness(0, 0, 4, 0),
            Text = tab.WordTitle,
        };
        // The home glyph leads the title rather than replacing it: a house
        // with no word beside it is the one Windows draws for Explorer's
        // Home *page*, and a row with no text cannot be scanned like its
        // neighbours.
        _home = new FontIcon
        {
            Glyph = HomeGlyph,
            FontSize = 14,
            HorizontalAlignment = HorizontalAlignment.Left,
            VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(0, 0, 4, 0),
        };
        if (Application.Current.Resources.TryGetValue("SymbolThemeFontFamily", out var symbolFont)
            && symbolFont is FontFamily symbolFamily)
            _home.FontFamily = symbolFamily;
        // The item is already named "Home"; a named child would say it twice.
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetAccessibilityView(
            _home, Microsoft.UI.Xaml.Automation.Peers.AccessibilityView.Raw);
        // A trimmed label is the one case where hovering a plain tab is
        // owed its own text; the trim state is the TextBlock's to report.
        // Only the tooltip re-derives: a full Refresh writes text and
        // visibility, which invalidates layout and re-raises this event.
        _title.IsTextTrimmedChanged += (_, _) => ApplyTooltip(_tab);

        _bell = new FontIcon
        {
            Glyph = "\uEA8F",
            FontSize = 9,
            Foreground = accentBrush,
            VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(0, 0, 4, 0),
            Visibility = tab.BellRinging ? Visibility.Visible : Visibility.Collapsed,
        };

        // Program status (OSC 7501): the state glyph the tab's programs
        // earn, worst across its panes, leading the badges. Collapsed
        // while nothing reports, and stood down when a richer
        // presentation claims the slot.
        _status = new FontIcon
        {
            Glyph = TabProgramStatusChrome.ProgramStatusGlyph(tab.ProgramStatus),
            FontSize = 10,
            Foreground = TabProgramStatusChrome.BrushFor(tab.ProgramStatus),
            VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(0, 0, 4, 0),
            Visibility = StatusGlyphVisible(tab),
        };
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(
            _status, TabProgramStatusChrome.AutomationLabel(tab.ProgramStatus));

        // The idle moon: shown while the tab has been untouched
        // (TabIdleTracker), hidden whenever a bell is up -- the bell owns
        // the badge. Muted, not accent, so a resting row does not read
        // as alerting.
        _idle = new FontIcon
        {
            Glyph = IdleGlyph,
            FontSize = 9,
            Foreground = MutedGlyphBrush(),
            VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(0, 0, 4, 0),
            Visibility = IdleBadgeVisible(tab),
        };

        _close = new Button
        {
            Width = 22,
            Height = 22,
            Padding = new Thickness(0),
            Background = new SolidColorBrush(Microsoft.UI.Colors.Transparent),
            BorderThickness = new Thickness(0),
            VerticalAlignment = VerticalAlignment.Center,
            // A close button that can hold keyboard focus strands the
            // keyboard. Clicking the X of a BACKGROUND tab moved focus onto
            // this button, the close then took the row (and the focused
            // button with it) out of the tree, and nothing reachable was
            // left holding focus -- keybinds only reach the app through a
            // focused TerminalControl, so every chord went nowhere until the
            // user clicked a pane.
            //
            // Two switches, because they are two different things: IsTabStop
            // only takes the button out of the tab ORDER, while a pointer
            // click still moves focus onto it. AllowFocusOnInteraction is the
            // one that closes the repro; IsTabStop keeps it out of Tab order
            // besides, so the row (which the strip's own focus hand-off
            // already owns) is the only stop here.
            IsTabStop = false,
            AllowFocusOnInteraction = false,
            Tag = tab,
            Content = _closeGlyph = new FontIcon
            {
                FontFamily = Application.Current.Resources.TryGetValue(
                    "SymbolThemeFontFamily", out var ff) && ff is FontFamily fam
                    ? fam
                    : null,
                Glyph = "\uE894",
                FontSize = 10,
            },
        };
        ToolTipService.SetToolTip(_close, "Close tab");
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(_close, "Close tab");
        _close.Click += closeClick;

        var textRow = new Grid();
        // House, then title, then badges. The house takes its own auto
        // column so the title still owns the star column and trims against
        // the badges the way it always did -- the word gives way first, the
        // glyph never trims.
        textRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        textRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        textRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        // Both badges share the one auto column -- moon first, bell
        // nearest the edge -- so a row carrying both states (idle with a
        // bell on it, between the sweep hiding the moon and the property
        // landing) does not reflow the title.
        var badges = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            VerticalAlignment = VerticalAlignment.Center,
        };
        badges.Children.Add(_status);
        badges.Children.Add(_idle);
        badges.Children.Add(_bell);
        Grid.SetColumn(_home, 0);
        Grid.SetColumn(_title, 1);
        Grid.SetColumn(badges, 2);
        textRow.Children.Add(_home);
        textRow.Children.Add(_title);
        textRow.Children.Add(badges);

        Grid.SetColumn(textRow, 0);
        Grid.SetColumn(_close, 1);
        Children.Add(textRow);
        Children.Add(_close);
        Refresh(tab);
    }

    /// <summary>The close glyph's button, for the seam's geometry readout.</summary>
    internal FrameworkElement TestSeamCloseButton => _close;

    /// <summary>
    /// The close affordance takes the row's ink - the same calibrated answer
    /// the title carries, full strength when the row is the active one.
    ///
    /// It used to carry nothing: the glyph rode the element theme's button
    /// foreground, which has never heard of the strip, so on a light element
    /// theme with the strip rendered mid-dark the glyph drew dark-on-mid at
    /// 2.02:1 against a 3.0 floor (#936). A null ink means this pass had no
    /// answer, and the last calibrated one stands.
    ///
    /// It takes the ink's pole at full alpha rather than the muted answer as
    /// painted. The X is a hairline glyph: its sub-pixel stroke coverage
    /// multiplies into the muted alpha and the stroke never reaches the
    /// strength the ladder scored, which measured 2.91:1 on nocfg where the
    /// title in the same brush cleared 8.31 (round-3 oracle). The pole is
    /// still the ladder's own answer, so the glyph flips with the ground and
    /// never picks a pole of its own; only the muting is skipped, and the
    /// control floor the affordance answers to is the one that holds.
    /// </summary>
    internal void ApplyInk(Brush? foreground)
    {
        if (foreground is not null)
            _closeGlyph.Foreground = foreground is SolidColorBrush ink
                ? new SolidColorBrush(Windows.UI.Color.FromArgb(
                    0xFF, ink.Color.R, ink.Color.G, ink.Color.B))
                : foreground;
    }

    /// <summary>
    /// Whether the row carries its close button. The compact rail is
    /// icon-only, and MUXC's item template arranges this row's content
    /// past the rail's right edge there, so a close button kept at that
    /// width is laid out outside the pane it belongs to -- invisible
    /// behind the pane's clip, and paying for a button's measure, arrange
    /// and hit-test on every row.
    /// </summary>
    internal bool ShowClose
    {
        get => _close.Visibility == Visibility.Visible;
        set => _close.Visibility = value ? Visibility.Visible : Visibility.Collapsed;
    }

    /// <summary>
    /// The text this row is actually showing. Read by the test seam so a
    /// label assertion sees the rendered TextBlock, not the model property
    /// that was supposed to reach it. A home row reads "Home" here, beside
    /// the glyph.
    /// </summary>
    internal string TestSeamRenderedTitle
        => _title.Visibility == Visibility.Visible ? _title.Text : "";

    /// <summary>
    /// Whether the row is drawing the home glyph ahead of the title.
    /// </summary>
    internal bool TestSeamShowsHomeGlyph => _home.Visibility == Visibility.Visible;

    /// <summary>
    /// The tooltip the row is actually carrying, for the same reason.
    /// </summary>
    internal string? TestSeamRenderedTooltip => ToolTipService.GetToolTip(this) as string;

    /// <summary>
    /// The program status glyph the row is actually drawing, whether it
    /// shows, and the word an assistive client reads beside it.
    /// </summary>
    internal string TestSeamStatusGlyph => _status.Glyph;
    internal bool TestSeamStatusShown => _status.Visibility == Visibility.Visible;
    internal string TestSeamStatusName =>
        Microsoft.UI.Xaml.Automation.AutomationProperties.GetName(_status) ?? "";

    internal void Refresh(TabModel tab)
    {
        _tab = tab;
        // WordTitle, not EffectiveTitle: a home tab reads "Home" here, the
        // same word the window title, the palette and the switcher use.
        _title.Text = tab.WordTitle;
        _home.Visibility = tab.IsHome ? Visibility.Visible : Visibility.Collapsed;
        ApplyTooltip(tab);
        _bell.Visibility = tab.BellRinging ? Visibility.Visible : Visibility.Collapsed;
        _idle.Visibility = IdleBadgeVisible(tab);
        _status.Glyph = TabProgramStatusChrome.ProgramStatusGlyph(tab.ProgramStatus);
        _status.Foreground = TabProgramStatusChrome.BrushFor(tab.ProgramStatus);
        _status.Visibility = StatusGlyphVisible(tab);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(
            _status, TabProgramStatusChrome.AutomationLabel(tab.ProgramStatus));
        // The idle dim rides the title, not the whole row: close stays
        // full-strength so an idle tab still reads as closable.
        _title.Opacity = tab.IsIdle ? IdleOpacity : 1.0;
        _home.Opacity = _title.Opacity;
        _close.Tag = tab;
    }

    /// <summary>
    /// The row's hover text, on the row rather than on the title, so the
    /// whole row -- glyph included -- is the hover target rather than just
    /// the words. A label the row has had to trim is the one case where a
    /// hover that repeats the label still earns its place.
    /// </summary>
    private void ApplyTooltip(TabModel tab)
        => ToolTipService.SetToolTip(
            this, tab.HoverText ?? (_title.IsTextTrimmed ? tab.TooltipText : null));

    /// <summary>
    /// Whether the moon shows right now: idle, and no bell up (the bell
    /// owns the badge, and a ringing tab is never idle anyway -- this
    /// also covers the window where IsIdle has not been recomputed
    /// since the bell landed).
    /// </summary>
    private static Visibility IdleBadgeVisible(TabModel tab)
        => tab.IsIdle && !tab.BellRinging
            ? Visibility.Visible
            : Visibility.Collapsed;

    /// <summary>Whether the program status glyph shows: a state exists,
    /// and no richer presentation has claimed the slot.</summary>
    private static Visibility StatusGlyphVisible(TabModel tab)
        => TabProgramStatusChrome.Visible(tab)
            ? Visibility.Visible
            : Visibility.Collapsed;

    /// <summary>
    /// Muted brush for the moon: secondary text colour, resolved once at
    /// row construction. A theme flip after construction leaves the moon
    /// in the old theme's secondary ink -- the same exposure the bell's
    /// construction-time accent brush already has in these rows, and the
    /// row rebuilds that follow a pin or a group change re-resolve it.
    /// </summary>
    private static Brush MutedGlyphBrush()
    {
        if (Application.Current.Resources.TryGetValue(
                "TextFillColorSecondaryBrush", out var b) && b is Brush brush)
            return brush;
        return new SolidColorBrush(Microsoft.UI.Colors.Gray);
    }

    /// <summary>
    /// The 1px left edge a member row wears while its group's header is
    /// dragging the run: the marker that says this row is cargo, not a
    /// drag source of its own. An overlay Border rather than a column, so
    /// the row's layout does not move by a pixel when the gesture starts;
    /// the accent is presentation, and nothing reads it back.
    /// </summary>
    internal void SetCoDragAccent(bool on, Brush accent)
    {
        if (on == (_coDragAccent is not null)) return;
        if (!on)
        {
            Children.Remove(_coDragAccent);
            _coDragAccent = null;
            return;
        }
        _coDragAccent = new Border
        {
            Width = 1,
            HorizontalAlignment = HorizontalAlignment.Left,
            VerticalAlignment = VerticalAlignment.Stretch,
            Background = accent,
            IsHitTestVisible = false,
        };
        Children.Add(_coDragAccent);
    }
}

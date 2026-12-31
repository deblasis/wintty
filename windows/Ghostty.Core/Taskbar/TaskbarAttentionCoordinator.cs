using System;
using Ghostty.Core.Notifications;
using Ghostty.Core.Tabs;

namespace Ghostty.Core.Taskbar;

/// <summary>
/// The Windows `bell-features = attention` producer: an unfocused bell
/// raises the bell badge through <see cref="TaskbarBadgeArbiter"/>, regaining
/// focus clears it. The badge is raised without a companion toast: the
/// taskbar overlay is the whole signal, and a toast would only repeat
/// what the badge already shows. The badge's title doubles as the
/// overlay's alt text, so it must never be blanked.
/// </summary>
internal sealed class TaskbarAttentionCoordinator
{
    public const string Key = "bell";

    private readonly TaskbarBadgeArbiter _badges;
    private bool _focused;
    private bool _attentionActive;
    private long _episode;

    public TaskbarAttentionCoordinator(TabManager manager, TaskbarBadgeArbiter badges)
    {
        _badges = badges;
        manager.BellRang += (_, features) => { if (features.Attention) OnBell(); };
    }

    public void OnBell()
    {
        if (_focused) return;
        if (_attentionActive) return;
        _attentionActive = true;
        _episode++;
        _badges.RaiseBadgeOnly(new TaskbarBadge(
            Key,
            TaskbarBadgeKind.Bell,
            _episode.ToString(),
            "Bell",
            string.Empty,
            NoticeSeverity.Informational,
            Array.Empty<NoticeAction>()));
    }

    public void SetFocused(bool focused)
    {
        _focused = focused;
        if (focused && _attentionActive)
        {
            _attentionActive = false;
            _badges.Clear(Key);
        }
    }
}
